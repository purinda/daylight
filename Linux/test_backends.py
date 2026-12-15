"""Synthetic desktop clients. Only private socket pairs and anonymous pipes."""
import array
import base64
import ctypes as C
import json
import os
import select
import socket
import struct
import time
import unittest
from unittest.mock import Mock, patch

import daylight_clipboard as c


def u32(*values):
    return struct.pack("=" + "I" * len(values), *values)


def mime(name):
    body = name.encode() + b"\0"
    return u32(len(body)) + body + bytes(-len(body) % 4)


class Compositor:
    """A tiny peer for the subset of Wayland used by the helper."""

    def __init__(self, manager):
        self.client, self.server = socket.socketpair()
        self.manager = manager
        self.select = select.select
        self.handlers = {1: self.display}
        self.offers = {}
        self.source = None
        self.next_offer = 0xff000000
        self.transfers = 0
        self.ignore_write = False

    def close(self):
        self.client.close()
        self.server.close()

    def send(self, obj, opcode, args=b"", fd=None):
        data = u32(obj, (len(args) + 8) * 65536 + opcode) + args
        rights = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))] if fd else []
        self.server.sendmsg([data], rights)

    def step(self, read, write, error, timeout):
        # Decode each request separately so SCM_RIGHTS stays with its message.
        while self.select([self.server], [], [], 0)[0]:
            header, rights, _, _ = self.server.recvmsg(8, socket.CMSG_SPACE(4))
            if not header:
                break
            obj, size = struct.unpack("=II", header)
            length = (size >> 16) - 8
            body = self.server.recv(length) if length else b""
            fd = array.array("i", rights[0][2])[0] if rights else None
            self.handlers[obj](obj, size & 65535, body, fd)
        return self.select(read, write, error, timeout)

    def display(self, obj, opcode, body, fd):
        new = c.number(body)
        if opcode == 1:
            self.handlers[new] = self.registry
            self.send(new, 0, u32(11) + mime("wl_seat") + u32(9))
            self.send(new, 0, u32(12) + mime(self.manager) + u32(1))
        else:
            self.send(new, 0, u32(42))
            self.send(1, 1, u32(new))

    def registry(self, obj, opcode, body, fd):
        name, new = c.number(body), c.number(body[-4:])
        if name == 12:
            self.handlers[new] = self.control

    def control(self, obj, opcode, body, fd):
        new = c.number(body)
        if opcode == 1:
            self.device = new
            self.handlers[new] = self.set_selection
            self.copy(b"previous")
        else:
            self.advertised = []
            self.handlers[new] = self.advertise

    def advertise(self, obj, opcode, body, fd):
        if opcode == 0:
            self.advertised.append(c.unpack_string(body))

    def set_selection(self, obj, opcode, body, fd):
        assert opcode == 0
        if not self.ignore_write:
            self.source = c.number(body)
            self.copy(None, self.advertised)

    def copy(self, data, types=("text/plain;charset=utf-8",), primary=False):
        offer = self.next_offer
        self.next_offer += 1
        self.offers[offer] = data
        self.handlers[offer] = self.offer
        self.send(self.device, 0, u32(offer))
        for item in types:
            self.send(offer, 0, mime(item))
        self.send(self.device, 3 if primary else 1, u32(offer))

    def offer(self, obj, opcode, body, fd):
        if opcode == 1:
            del self.offers[obj]
            return
        self.transfers += 1
        try:
            if self.offers[obj] is None:
                self.send(self.source, 0, body, fd)
            else:
                os.write(fd, self.offers[obj])
        finally:
            os.close(fd)


class WaylandTests(unittest.TestCase):
    def start(self, manager="ext_data_control_manager_v1"):
        self.peer = Compositor(manager)
        self.addCleanup(self.peer.close)
        client = Mock(wraps=self.peer.client)
        client.connect = Mock()
        select_patch = patch.object(c.select, "select", self.peer.step)
        select_patch.start()
        self.addCleanup(select_patch.stop)
        with patch.object(c.socket, "socket", return_value=client):
            self.backend = c.Wayland("/fake")
        self.protocol = c.Protocol(lambda: self.backend)
        self.addCleanup(self.protocol.close)
        self.assertEqual(self.ask("hello")["backend"], "wayland")

    def ask(self, op, **values):
        return self.protocol.reply(json.dumps(dict(id=7, op=op, **values)).encode())

    def test_fresh_copy_only_and_ignore_primary(self):
        self.start()
        self.ask("arm")
        self.peer.copy(b"secret", primary=True)
        with patch.object(c, "WAIT", 0.03):
            self.assertEqual(self.ask("read")["error"], "unchanged")
        self.assertEqual(self.peer.transfers, 0)
        self.ask("arm")
        self.peer.copy(b"previous")
        self.assertEqual(base64.b64decode(self.ask("read")["data"]), b"previous")
        self.ask("arm")
        self.peer.copy(b"a")
        self.peer.copy(b"b")
        self.assertEqual(base64.b64decode(self.ask("read")["data"]), b"b")
        self.peer.copy(b"ignored", ["image/png"])
        self.assertEqual(self.ask("fetch")["error"], "not_text")
        self.assertEqual(self.peer.transfers, 2)

    def test_wlr_write_survives_ack_and_serves_large_payload(self):
        self.start("zwlr_data_control_manager_v1")
        payload = ("🦊\nμ " * 4096).encode()
        self.assertEqual(len(payload), c.LIMIT)
        response = self.ask("write", data=base64.b64encode(payload).decode())
        self.assertEqual(response, {"id": 7, "ok": True})
        self.assertEqual(self.peer.transfers, 0)
        self.assertEqual(base64.b64decode(self.ask("fetch")["data"]), payload)
        self.peer.send(self.peer.source, 1)
        self.peer.copy(b"new")
        self.assertEqual(base64.b64decode(self.ask("fetch")["data"]), b"new")
        self.assertEqual(self.backend.sources, {})

    def test_no_ack_for_ignored_write(self):
        self.start()
        self.peer.ignore_write = True
        self.assertEqual(self.ask("write", data="YQ==")["error"], "failed")

    def test_restricted_compositor(self):
        with self.assertRaisesRegex(c.Failure, "unavailable"):
            self.start("wl_data_device_manager")


class XServer:
    """Xlib-shaped fixture for ownership, property transfer and paste requests."""
    def __init__(self):
        self.events = []
        self.owner = 22
        self.next_window = 50
        self.atoms = {}
        self.value = b"initial text"
        self.sent = None
        self.reply = None

    def XOpenDisplay(self, name): return 1
    def XSetErrorHandler(self, callback): pass
    def XConnectionNumber(self, display): return -1
    def XDefaultRootWindow(self, display): return 1
    def XSelectInput(self, *args): pass
    def XSync(self, *args): pass
    def XCloseDisplay(self, *args): pass
    def XFlush(self, *args): pass
    def XFree(self, *args): pass
    def XDestroyWindow(self, *args): pass
    def XFixesSelectSelectionInput(self, *args): pass
    def XPending(self, display): return len(self.events)
    def XGetSelectionOwner(self, *args): return self.owner

    def XCreateSimpleWindow(self, *args):
        self.next_window += 1
        return self.next_window

    def XFixesQueryExtension(self, display, event, error):
        event._obj.value = 80
        return 1

    def XInternAtom(self, display, name, flag):
        return self.atoms.setdefault(name, len(self.atoms) + 100)

    def XNextEvent(self, display, event):
        C.memmove(event, C.byref(self.events.pop(0)), C.sizeof(c.XEvent))

    def XChangeProperty(self, display, window, prop, kind, bits, mode, data, size):
        if window == 99:
            self.sent = C.string_at(data, size) if bits == 8 else list(data)
        else:
            event = c.XEvent(type=28)
            event.property.window = window
            event.property.atom = prop
            event.property.time = 234
            self.events.append(event)

    def XSetSelectionOwner(self, display, selection, owner, timestamp):
        self.owner = owner
        event = c.XEvent(type=80)
        event.owner.owner = owner
        event.owner.selection = selection
        self.events.append(event)

    def XConvertSelection(self, display, selection, target, prop, window, timestamp):
        event = c.XEvent(type=31)
        event.notify.window = window
        event.notify.selection = selection
        event.notify.property = prop
        self.events.append(event)

    def XGetWindowProperty(self, display, window, prop, offset, limit, delete,
                           kind, actual, bits, size, remaining, data):
        self.storage = C.create_string_buffer(self.value)
        data._obj.value = C.addressof(self.storage)
        actual._obj.value = self.atoms[b"UTF8_STRING"]
        size._obj.value = len(self.value)
        bits._obj.value = 8
        return 0

    def XSendEvent(self, display, window, propagate, mask, event):
        self.reply = event._obj.notify.property


class X11Tests(unittest.TestCase):
    def setUp(self):
        self.server = XServer()
        with patch.object(c, "x_libraries", return_value=(self.server, self.server)):
            self.desk = c.X11(":0")
        self.addCleanup(self.desk.close)

    def test_ownership_then_serve_utf8_and_targets(self):
        content = "Καλημέρα\r\n".encode()
        self.desk.write(content, time.monotonic() + 1)
        self.assertTrue(self.desk.ours())
        event = c.XEvent(type=30)
        request = event.request
        request.window = self.desk.window
        request.selection = self.desk.clipboard
        request.requestor = 99
        request.target = self.desk.targets
        self.desk.provide(request)
        self.assertIn(self.desk.types[0], self.server.sent)
        request.target = self.desk.types[0]
        self.desk.provide(request)
        self.assertEqual(self.server.sent, content)
        self.assertEqual(self.server.reply, request.target)
        request.selection = 1  # PRIMARY
        self.desk.provide(request)
        self.assertEqual(self.server.reply, 0)

    def test_fast_recopy_by_same_window(self):
        channel = c.Protocol(lambda: self.desk)
        channel.operation({"id": 1, "op": "hello"})
        channel.operation({"id": 2, "op": "arm"})
        self.server.XSetSelectionOwner(1, self.desk.clipboard, 22, 0)
        result = channel.operation({"id": 3, "op": "read"})
        self.assertEqual(base64.b64decode(result["data"]), self.server.value)

    def test_incremental_chunks_and_limit(self):
        def transfer(parts):
            chunks = iter([None] + parts + [b""])

            def chunk():
                value = next(chunks)
                if value != b"":
                    event = c.XEvent(type=28)
                    event.property.window = self.desk.requestor
                    event.property.atom = self.desk.property
                    self.server.events.append(event)
                return value

            with patch.object(self.desk, "read_property", side_effect=chunk):
                return self.desk.current(time.monotonic() + 1)

        self.assertEqual(transfer([b"first\r", b"\nsecond"]), b"first\r\nsecond")
        with self.assertRaisesRegex(c.Failure, "too_large"):
            transfer([b"a" * c.LIMIT, b"x"])
        self.assertIsNone(self.desk.requestor)
