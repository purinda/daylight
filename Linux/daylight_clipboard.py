"""One Daylight SSH channel. No startup arguments, filesystem state or paste history."""

import array
import base64
import binascii
import ctypes as C
import json
import os
import re
import select
import socket
import stat
import struct
import subprocess
import sys
import time

LIMIT = 32768
LINE = 65536
WAIT = 1.5
TYPES = ("text/plain;charset=utf-8", "UTF8_STRING", "text/plain;charset=UTF-8", "text/plain")
ENV_KEYS = ("DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR")


class Failure(Exception):
    pass


def check(value):
    if len(value) > LIMIT:
        raise Failure("too_large")
    if not value:
        raise Failure("not_text")
    if b"\0" in value:
        raise Failure("invalid")
    try:
        value.decode("utf-8")
    except UnicodeError:
        raise Failure("invalid") from None
    return value


def decode(data):
    if not isinstance(data, str):
        raise Failure("invalid")
    if len(data) > ((LIMIT + 2) // 3) * 4:
        raise Failure("too_large")
    try:
        value = base64.b64decode(data, validate=True)
    except (ValueError, binascii.Error):
        raise Failure("invalid") from None
    if base64.b64encode(value).decode("ascii") != data:
        raise Failure("invalid")
    return check(value)


def owned(path, kind):
    try:
        info = os.lstat(path)
        return info.st_uid == os.getuid() and kind(info.st_mode)
    except OSError:
        return False


def desktop_environment():
    """Only local display names. Never follow SSH forwarding or guess a seat."""
    uid = os.getuid()
    runtime = "/run/user/%d" % uid
    env = {k: os.environ[k] for k in ENV_KEYS if k in os.environ}
    if env.get("XDG_RUNTIME_DIR", runtime) != runtime:
        raise Failure("session")
    if not re.fullmatch(r":[0-9]+(?:\.[0-9]+)?", env.get("DISPLAY", "")):
        env.pop("DISPLAY", None)
        env.pop("XAUTHORITY", None)

    if owned(runtime, stat.S_ISDIR):
        try:
            # The systemd user manager is available even in many headless SSH
            # logins. Don't inherit SSH forwarding, arbitrary bus or PATH values.
            result = subprocess.run(
                ["/usr/bin/systemctl", "--user", "show-environment"],
                env={"XDG_RUNTIME_DIR": runtime, "LANG": "C"},
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                timeout=0.7, check=False)
            if result.returncode == 0:
                for line in result.stdout.splitlines():
                    key, _, value = line.partition(b"=")
                    name = os.fsdecode(key)
                    if name in ENV_KEYS and value:
                        value = os.fsdecode(value)
                        if name in env and env[name] != value:
                            raise Failure("session")
                        env[name] = value
        except (OSError, subprocess.TimeoutExpired):
            pass

    wayland = None
    if env.get("XDG_RUNTIME_DIR", runtime) != runtime:
        raise Failure("session")
    if owned(runtime, stat.S_ISDIR):
        name = env.get("WAYLAND_DISPLAY")
        if name:
            if name.startswith(runtime + "/"):
                name = name[len(runtime) + 1:]
            if not re.fullmatch(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*", name):
                raise Failure("session")
            path = os.path.join(runtime, name)
            if not owned(path, stat.S_ISSOCK):
                raise Failure("session")
            wayland = path
        else:
            candidates = [os.path.join(runtime, n) for n in os.listdir(runtime)
                          if re.fullmatch(r"wayland-[0-9]+", n)
                          and owned(os.path.join(runtime, n), stat.S_ISSOCK)]
            if len(candidates) > 1:
                raise Failure("session")
            if candidates:
                wayland = candidates[0]

    display = env.get("DISPLAY", "")
    if not re.fullmatch(r":[0-9]+(?:\.[0-9]+)?", display):
        display = None
    auth = env.get("XAUTHORITY", os.path.expanduser("~/.Xauthority"))
    if not os.path.isabs(auth) or not owned(auth, stat.S_ISREG):
        auth = None
    if not display and not wayland and auth:
        # Some minimal X11 sessions don't export DISPLAY through systemd.
        directory = "/tmp/.X11-unix"
        if os.path.isdir(directory):
            names = [n for n in os.listdir(directory) if re.fullmatch(r"X[0-9]+", n)
                     and owned(os.path.join(directory, n), stat.S_ISSOCK)]
            if len(names) == 1:
                display = ":" + names[0][1:]
    return wayland, display, auth


def connect():
    if sys.platform != "linux":
        raise Failure("session")
    wayland, display, auth = desktop_environment()
    error = "session"
    if wayland:
        try:
            return Wayland(wayland)
        except Failure as failure:
            if failure.args[0] != "unavailable":
                raise
            error = failure.args[0]
        except OSError:
            raise Failure("session") from None
    if display:
        if auth:
            os.environ["XAUTHORITY"] = auth
        else:
            os.environ.pop("XAUTHORITY", None)
        return X11(display)
    raise Failure(error)


def remaining(end, code="timeout"):
    delay = end - time.monotonic()
    if delay <= 0:
        raise Failure(code)
    return delay


class Desktop:
    # Incremented on ownership events, including re-copy by the same owner.
    # Never request clipboard contents while idle or when arming.
    generation = 0

    def ours(self):
        return False

    def until(self, predicate, end, code="timeout"):
        while not predicate():
            self.pump(remaining(end, code))


class Protocol:
    def __init__(self, factory):
        self.factory = factory
        self.desktop = None
        self.armed = None

    def close(self):
        self.armed = None
        if self.desktop:
            self.desktop.close()
            self.desktop = None

    def operation(self, request):
        op = request.get("op")
        if op not in ("hello", "arm", "read", "fetch", "write"):
            raise Failure("invalid")
        if set(request) != ({"id", "op", "data"} if op == "write" else {"id", "op"}):
            raise Failure("invalid")
        baseline, self.armed = self.armed, None
        if op == "hello":
            if not self.desktop:
                self.desktop = self.factory()
            return {"backend": self.desktop.name}
        desk = self.desktop
        if not desk:
            raise Failure("unavailable")
        end = time.monotonic() + WAIT
        if op == "write":
            desk.write(decode(request["data"]), end)
            return {}
        if op == "read":
            if baseline is None:
                raise Failure("unchanged")
            desk.until(lambda: desk.generation != baseline, end, "unchanged")
        desk.sync(end)
        if op == "arm":
            self.armed = desk.generation
            return {}
        if op == "read" and desk.ours():
            raise Failure("unchanged")
        before = desk.generation
        data = check(desk.current(end))
        if before != desk.generation:
            raise Failure("unchanged")
        return {"data": base64.b64encode(data).decode("ascii")}

    def reply(self, line):
        identifier = 0
        try:
            if len(line) >= LINE:
                raise Failure("too_large")
            request = json.loads(line.decode("utf-8"))
            if not isinstance(request, dict) or type(request.get("id")) is not int:
                raise Failure("invalid")
            if not 0 <= request["id"] <= 2**64 - 1:
                raise Failure("invalid")
            identifier = request["id"]
            return dict(id=identifier, ok=True, **self.operation(request))
        except Failure as failure:
            code = failure.args[0]
        except (ValueError, TypeError, RecursionError):
            code = "invalid"
        except OSError:
            code = "session"
        except Exception:
            code = "failed"
        self.armed = None
        if code in ("session", "failed"):
            self.close()
        return {"id": identifier, "ok": False, "error": code}


def serve(reader, writer, factory=connect):
    # read() on the original buffered object preserves bytes read ahead by the
    # SSH preamble. Pump selection requests even between protocol messages.
    channel = Protocol(factory)
    os.set_blocking(reader.fileno(), False)
    pending = bytearray()
    discarding = False
    try:
        while True:
            chunk = reader.read(LINE - len(pending))
            if chunk is None:
                if channel.desktop:
                    try:
                        channel.desktop.pump(None, reader.fileno())
                    except (Failure, OSError):
                        channel.close()
                else:
                    select.select([reader], [], [])
                continue
            if not chunk:
                return
            if discarding:
                _, newline, chunk = chunk.partition(b"\n")
                if not newline:
                    continue
                discarding = False
            pending.extend(chunk)
            while b"\n" in pending:
                line, _, pending = pending.partition(b"\n")
                response = channel.reply(line)
                writer.write(json.dumps(response, separators=(",", ":")).encode("ascii") + b"\n")
                writer.flush()
                del response, line
            if len(pending) >= LINE:
                channel.armed = None
                discarding = True
                pending.clear()
                writer.write(b'{"id":0,"ok":false,"error":"too_large"}\n')
                writer.flush()
    finally:
        channel.close()


# ext-data-control-v1 and zwlr-data-control-v1 share these version 1 opcodes.
# Use the local Unix socket directly so native Wayland needs no Python bindings,
# wl-clipboard tools or focus-stealing window. All wire integers are native endian.
def word(*values):
    return struct.pack("=" + "I" * len(values), *values)


def number(data, offset=0):
    return struct.unpack_from("=I", data, offset)[0]


def string(value):
    raw = value.encode("utf-8") + b"\0"
    return word(len(raw)) + raw + bytes(-len(raw) % 4)


def unpack_string(data, offset=0):
    size = number(data, offset)
    start = offset + 4
    if not size or start + size > len(data) or data[start + size - 1] != 0:
        raise Failure("session")
    return data[start:start + size - 1].decode("utf-8", "replace")


class Wayland(Desktop):
    name = "wayland"
    managers = ("ext_data_control_manager_v1", "zwlr_data_control_manager_v1")

    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(0.5)
        self.buffer = bytearray()
        self.fds = []
        self.outputs = {}
        self.globals = {}
        self.offers = {}
        self.sources = {}
        self.selection = None
        self.device = None
        self.marker = None
        self.callback = None
        self.registry = 2
        self.next_id = 3
        self.free = []
        try:
            end = time.monotonic() + WAIT
            self.sock.connect(path)
            self.send(1, 1, word(self.registry))
            self.sync(end)
            seats = [n for n, interface in self.globals.items() if interface == "wl_seat"]
            if len(seats) != 1:
                raise Failure("session")
            manager = next((m for m in self.managers if m in self.globals.values()), None)
            if not manager:
                raise Failure("unavailable")
            self.seat = self.bind("wl_seat")
            self.manager = self.bind(manager)
            self.device = self.allocate()
            self.send(self.manager, 1, word(self.device, self.seat))
            self.sync(end)
            if self.selection is None:  # even an empty selection must be advertised
                raise Failure("unavailable")
        except BaseException:
            self.close()
            raise

    def allocate(self):
        if self.free:
            return self.free.pop()
        self.next_id += 1
        return self.next_id - 1

    def bind(self, interface):
        name = next(n for n, value in self.globals.items() if value == interface)
        obj = self.allocate()
        self.send(self.registry, 0, word(name) + string(interface) + word(1, obj))
        return obj

    def send(self, obj, opcode, body=b"", fd=None):
        packet = word(obj, (8 + len(body)) << 16 | opcode) + body
        rights = [] if fd is None else [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))]
        sent = self.sock.sendmsg([packet], rights)
        if sent < len(packet):
            self.sock.sendall(packet[sent:])

    def sync(self, end):
        self.callback = self.allocate()
        self.send(1, 0, word(self.callback))
        self.until(lambda: self.callback is None, end)

    def pump(self, timeout, extra=None):
        # A consumer may drain its pipe slowly. Don't stall protocol replies,
        # other readers or shutdown on that consumer.
        for fd, (_, deadline) in list(self.outputs.items()):
            delay = deadline - time.monotonic()
            if delay <= 0:
                os.close(fd)
                del self.outputs[fd]
            else:
                timeout = delay if timeout is None else min(timeout, delay)
        inputs = [self.sock] if extra is None else [self.sock, extra]
        ready, writable, _ = select.select(inputs, list(self.outputs), [], timeout)
        for fd in writable:
            data, deadline = self.outputs[fd]
            try:
                data = data[os.write(fd, data):]
            except BlockingIOError:
                continue
            except OSError:
                data = b""
            if data:
                self.outputs[fd] = data, deadline
            else:
                os.close(fd)
                del self.outputs[fd]
        if self.sock in ready:
            self.receive()
        return extra in ready

    def receive(self):
        raw, control, flags, _ = self.sock.recvmsg(LINE, socket.CMSG_SPACE(64 * 4))
        for level, kind, payload in control:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                self.fds.extend(array.array("i", payload))
        if not raw or len(self.fds) > 64 or flags & socket.MSG_CTRUNC:
            raise Failure("session")
        self.buffer.extend(raw)
        while len(self.buffer) >= 8:
            obj, header = struct.unpack_from("=II", self.buffer)
            size = header >> 16
            if size < 8 or size % 4:
                raise Failure("session")
            if len(self.buffer) < size:
                break
            body = self.buffer[8:size]
            del self.buffer[:size]
            self.event(obj, header & 65535, body)

    def discard_offer(self, offer):
        if offer:
            self.offers.pop(offer, None)
            self.send(offer, 1)

    def event(self, obj, opcode, body):
        if obj == 1:
            if opcode != 1:
                raise Failure("session")
            self.free.append(number(body))
        elif obj == self.registry:
            name = number(body)
            if opcode == 0:
                interface = unpack_string(body, 4)
                if interface in self.managers + ("wl_seat",):
                    if self.device and interface == "wl_seat":
                        raise Failure("session")
                    self.globals[name] = interface
            elif name in self.globals:
                raise Failure("session")
        elif obj == self.callback:
            self.callback = None
        elif obj == self.device:
            if opcode == 2:  # finished, e.g. access revoked
                raise Failure("session")
            offer = number(body)
            if opcode == 0:
                self.offers[offer] = set()
            elif opcode == 1:
                self.discard_offer(self.selection)
                self.selection = offer
                self.generation += 1
            elif opcode == 3:  # PRIMARY
                self.discard_offer(offer)
        elif obj in self.offers:
            mime = unpack_string(body)
            if mime in TYPES or mime == self.marker:
                self.offers[obj].add(mime)
        elif obj in self.sources:
            if opcode == 1:  # cancelled
                del self.sources[obj]
                self.send(obj, 1)
            else:
                mime = unpack_string(body)
                fd = self.fds.pop(0)
                if mime in TYPES and len(self.outputs) < 8:
                    os.set_blocking(fd, False)
                    self.outputs[fd] = self.sources[obj], time.monotonic() + WAIT
                else:
                    os.close(fd)

    def write(self, data, end):
        self.sync(end)
        source = self.allocate()
        self.sources[source] = data
        self.marker = "application/x-daylight-" + os.urandom(12).hex()
        self.send(self.manager, 0, word(source))
        for mime in TYPES + (self.marker,):
            self.send(source, 0, string(mime))
        self.send(self.device, 0, word(source))
        self.sync(end)
        # The round trip must reflect our particular offer, even on repeated writes.
        if source not in self.sources or not self.ours():
            raise Failure("failed")

    def ours(self):
        return self.marker in self.offers.get(self.selection, ())

    def current(self, end):
        offer = self.selection
        mime = next((m for m in TYPES if m in self.offers.get(offer, ())), None)
        if not mime:
            raise Failure("not_text")
        incoming, outgoing = os.pipe()
        try:
            try:
                self.send(offer, 0, string(mime), outgoing)
            finally:
                os.close(outgoing)
            result = bytearray()
            while True:
                if self.selection != offer:
                    raise Failure("unchanged")
                if self.pump(remaining(end), incoming):
                    chunk = os.read(incoming, LIMIT + 1 - len(result))
                    if not chunk:
                        break
                    result.extend(chunk)
                    if len(result) > LIMIT:
                        raise Failure("too_large")
            self.sync(end)
            if self.selection != offer:
                raise Failure("unchanged")
            return bytes(result)
        finally:
            os.close(incoming)

    def close(self):
        self.sock.close()
        for fd in self.fds + list(self.outputs):
            os.close(fd)
        self.fds.clear()
        self.outputs.clear()
        self.sources.clear()


# Xlib stores even 32-bit wire atoms as unsigned long in memory.
I, XID, Ptr = C.c_int, C.c_ulong, C.c_void_p
HEADER = [("type", I), ("serial", XID), ("sent", I), ("display", Ptr), ("window", XID)]
SELECTION = [("selection", XID), ("target", XID), ("property", XID), ("time", XID)]


class SelectionRequest(C.Structure):
    _fields_ = HEADER + [("requestor", XID)] + SELECTION


class SelectionNotify(C.Structure):
    _fields_ = HEADER + SELECTION


class PropertyNotify(C.Structure):
    _fields_ = HEADER + [("atom", XID), ("time", XID), ("state", I)]


class OwnerNotify(C.Structure):
    _fields_ = HEADER + [("subtype", I), ("owner", XID), ("selection", XID),
                         ("time", XID), ("selection_time", XID)]


class XEvent(C.Union):
    _fields_ = [("type", I), ("request", SelectionRequest), ("notify", SelectionNotify),
                ("property", PropertyNotify), ("owner", OwnerNotify), ("pad", C.c_long * 24)]


@C.CFUNCTYPE(I, Ptr, Ptr)
def ignore_x_error(display, event):
    # A requestor can destroy its own paste window before XChangeProperty.
    return 0


def x_libraries():
    try:
        x = C.CDLL("libX11.so.6")
        fixes = C.CDLL("libXfixes.so.3")
    except OSError:
        raise Failure("unavailable") from None

    def declare(lib, name, result, *args):
        function = getattr(lib, name)
        function.restype = result
        function.argtypes = args

    declare(x, "XOpenDisplay", Ptr, C.c_char_p)
    declare(x, "XSetErrorHandler", Ptr, Ptr)
    declare(x, "XCloseDisplay", I, Ptr)
    declare(x, "XConnectionNumber", I, Ptr)
    declare(x, "XDefaultRootWindow", XID, Ptr)
    declare(x, "XCreateSimpleWindow", XID, Ptr, XID, I, I, C.c_uint, C.c_uint, C.c_uint, XID, XID)
    declare(x, "XDestroyWindow", I, Ptr, XID)
    declare(x, "XSelectInput", I, Ptr, XID, C.c_long)
    declare(x, "XInternAtom", XID, Ptr, C.c_char_p, I)
    declare(x, "XSync", I, Ptr, I)
    declare(x, "XFlush", I, Ptr)
    declare(x, "XPending", I, Ptr)
    declare(x, "XNextEvent", I, Ptr, Ptr)
    declare(x, "XSendEvent", I, Ptr, XID, I, C.c_long, Ptr)
    declare(x, "XChangeProperty", I, Ptr, XID, XID, XID, I, I, Ptr, I)
    declare(x, "XGetWindowProperty", I, Ptr, XID, XID, C.c_long, C.c_long,
            I, XID, Ptr, Ptr, Ptr, Ptr, Ptr)
    declare(x, "XFree", I, Ptr)
    declare(x, "XConvertSelection", I, Ptr, XID, XID, XID, XID, XID)
    declare(x, "XSetSelectionOwner", I, Ptr, XID, XID, XID)
    declare(x, "XGetSelectionOwner", XID, Ptr, XID)
    declare(fixes, "XFixesQueryExtension", I, Ptr, Ptr, Ptr)
    declare(fixes, "XFixesSelectSelectionInput", None, Ptr, XID, XID, XID)
    return x, fixes


class X11(Desktop):
    name = "x11"
    value = None
    requestor = None
    clock = None

    def __init__(self, display):
        self.x, self.fixes = x_libraries()
        self.d = self.x.XOpenDisplay(display.encode("ascii"))
        if not self.d:
            raise Failure("session")
        try:
            self.x.XSetErrorHandler(ignore_x_error)
            self.fd = self.x.XConnectionNumber(self.d)
            self.window = self.new_window()
            self.clipboard = self.atom("CLIPBOARD")
            self.property = self.atom("_DAYLIGHT_SELECTION")
            self.timestamp = self.atom("TIMESTAMP")
            self.targets = self.atom("TARGETS")
            self.incr = self.atom("INCR")
            self.types = [self.atom(name) for name in dict.fromkeys(("UTF8_STRING",) + TYPES)]
            first, error = I(), I()
            if not self.fixes.XFixesQueryExtension(self.d, C.byref(first), C.byref(error)):
                raise Failure("unavailable")
            self.owner_event = first.value
            self.fixes.XFixesSelectSelectionInput(self.d, self.window, self.clipboard, 7)
            self.sync(time.monotonic() + WAIT)
        except BaseException:
            self.close()
            raise

    def new_window(self):
        root = self.x.XDefaultRootWindow(self.d)
        window = self.x.XCreateSimpleWindow(self.d, root, 0, 0, 1, 1, 0, 0, 0)
        self.x.XSelectInput(self.d, window, 1 << 22)  # PropertyChangeMask
        return window

    def atom(self, name):
        return self.x.XInternAtom(self.d, name.encode("ascii"), 0)

    def owner(self):
        return self.x.XGetSelectionOwner(self.d, self.clipboard)

    def ours(self):
        return self.owner() == self.window

    def sync(self, end):
        self.x.XSync(self.d, 0)
        while self.x.XPending(self.d):
            remaining(end)
            self.event()

    def pump(self, timeout, extra=None):
        if not self.x.XPending(self.d):
            self.x.XFlush(self.d)
            select.select([self.fd] if extra is None else [self.fd, extra], [], [], timeout)
        if self.x.XPending(self.d):
            self.event()

    def event(self):
        e = XEvent()
        self.x.XNextEvent(self.d, C.byref(e))
        if e.type == self.owner_event and e.owner.selection == self.clipboard and not e.owner.sent:
            self.generation += 1
            if e.owner.owner != self.window:
                self.value = None
        elif e.type == 29:  # SelectionClear
            self.value = None
        elif e.type == 30:  # SelectionRequest
            self.provide(e.request)
        elif e.type == 31:  # SelectionNotify
            if e.notify.window == self.requestor and e.notify.selection == self.clipboard:
                self.received = e.notify.property
        elif e.type == 28 and e.property.atom == self.property and e.property.state == 0:
            if e.property.window == self.requestor:
                self.chunk_ready = True
            elif e.property.window == self.window:
                self.clock = e.property.time

    def provide(self, request):
        reply = XEvent()
        reply.notify.type = 31
        reply.notify.display = self.d
        reply.notify.window = request.requestor
        reply.notify.selection = request.selection
        reply.notify.target = request.target
        reply.notify.time = request.time
        payload = None
        target = request.target
        if self.value and request.selection == self.clipboard and request.window == self.window:
            if target == self.targets:
                values = [self.targets, self.timestamp] + self.types
                if self.value.isascii():
                    values.append(31)  # XA_STRING
                payload, kind, bits = (XID * len(values))(*values), 4, 32  # XA_ATOM
            elif target == self.timestamp:
                payload, kind, bits = (XID * 1)(self.clock), 19, 32  # XA_INTEGER
            elif target in self.types or (target == 31 and self.value.isascii()):
                payload, kind, bits = self.value, target, 8
        if payload is not None:
            prop = request.property or target
            self.x.XChangeProperty(self.d, request.requestor, prop, kind, bits, 0, payload, len(payload))
            reply.notify.property = prop
        self.x.XSendEvent(self.d, request.requestor, 0, 0, C.byref(reply))
        self.x.XFlush(self.d)

    def write(self, data, end):
        self.sync(end)
        before = self.generation
        self.clock = None
        self.x.XChangeProperty(self.d, self.window, self.property, 31, 8, 0, b"", 0)
        self.until(lambda: self.clock is not None, end)
        if before != self.generation:
            raise Failure("unchanged")
        self.x.XSetSelectionOwner(self.d, self.clipboard, self.window, self.clock)
        if self.owner() != self.window:
            raise Failure("failed")
        self.value = data
        self.sync(end)
        if self.value is None or self.owner() != self.window:
            raise Failure("failed")

    def read_property(self):
        kind, bits, count, after, data = XID(), I(), XID(), XID(), Ptr()
        status = self.x.XGetWindowProperty(self.d, self.requestor, self.property,
                    0, LIMIT // 4, 1, 0, C.byref(kind), C.byref(bits),
                    C.byref(count), C.byref(after), C.byref(data))
        try:
            if status or not kind.value:
                raise Failure("failed")
            if after.value or count.value > LIMIT:
                raise Failure("too_large")
            if kind.value == self.incr:
                if bits.value != 32 or count.value != 1:
                    raise Failure("invalid")
                if C.cast(data, C.POINTER(XID))[0] > LIMIT:
                    raise Failure("too_large")
                return None
            if bits.value != 8 or kind.value not in self.types + [31]:
                raise Failure("not_text")
            return C.string_at(data, count.value) if count.value else b""
        finally:
            if data:
                self.x.XFree(data)

    def current(self, end):
        owner = self.owner()
        if not owner:
            raise Failure("not_text")
        if owner == self.window:
            return self.value or b""
        before = self.generation
        # A per-transfer requestor isolates delayed replies after a timeout.
        self.requestor = self.new_window()
        try:
            for target in self.types + [31]:
                self.received = None
                self.x.XConvertSelection(self.d, self.clipboard, target, self.property, self.requestor, 0)
                self.until(lambda: self.received is not None, end)
                if not self.received:
                    continue
                if self.received != self.property:
                    raise Failure("invalid")
                result = self.read_property()
                if result is None:  # ICCCM INCR: deletion acknowledges each chunk
                    parts = bytearray()
                    while True:
                        self.chunk_ready = False
                        self.until(lambda: self.chunk_ready, end)
                        chunk = self.read_property()
                        if chunk is None:
                            raise Failure("invalid")
                        if not chunk:
                            break
                        parts.extend(chunk)
                        if len(parts) > LIMIT:
                            raise Failure("too_large")
                    result = bytes(parts)
                self.sync(end)
                if before != self.generation or owner != self.owner():
                    raise Failure("unchanged")
                return result.decode("latin-1").encode("utf-8") if target == 31 else result
            raise Failure("not_text")
        finally:
            self.x.XDestroyWindow(self.d, self.requestor)
            self.requestor = None

    def close(self):
        self.value = None
        self.x.XCloseDisplay(self.d)


if __name__ == "__main__":
    try:
        # Xlib may diagnose a disappearing display on stderr. The channel
        # exposes only predefined protocol errors, even during desktop logout.
        with open(os.devnull, "wb") as sink:
            os.dup2(sink.fileno(), 2)
        serve(sys.stdin.buffer, sys.stdout.buffer)
    except Exception:
        pass
