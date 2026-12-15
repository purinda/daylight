"""Offline tests. No DISPLAY, live compositor, actual clipboard or ssh required."""
import base64
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import unittest
from unittest.mock import Mock, patch

import daylight_clipboard as c


BOOTSTRAP = 'import sys; s=sys.stdin.buffer; n=int(s.readline(16)); exec(compile(s.read(n),"<daylight_clipboard>","exec"))'
SCRIPT = Path(c.__file__).read_bytes()
TEXT = "𝄞 Καλημέρα 日\r\nCafe\u0301\n\n".encode()


def invoke(script, lines):
    frame = str(len(script)).encode() + b"\n" + script + lines
    result = subprocess.run([sys.executable, "-u", "-c", BOOTSTRAP], input=frame,
                            env={"XDG_RUNTIME_DIR": "/daylight-no-desktop"},
                            capture_output=True, check=True, timeout=4)
    assert result.stderr == b""
    assert result.stdout.endswith(b"\n")
    return [json.loads(line) for line in result.stdout.splitlines()]


class FakeDesktop(c.Desktop):
    name = "x11"
    value = TEXT
    generation = 0
    reads = 0
    writes = 0
    closed = False

    def sync(self, end):
        pass

    def current(self, end):
        self.reads += 1
        return self.value

    def write(self, value, end):
        self.writes += 1
        self.value = value
        self.generation += 1

    def pump(self, timeout, extra=None):
        if extra is None:
            raise c.Failure("unchanged")
        c.select.select([extra], [], [], timeout)

    def close(self):
        self.closed = True


class ProtocolTests(unittest.TestCase):
    def setUp(self):
        self.backend = FakeDesktop()
        self.session = c.Protocol(lambda: self.backend)
        self.addCleanup(self.session.close)
        self.assertEqual(self.ask("hello"), {"id": 1, "ok": True, "backend": "x11"})

    def ask(self, op, **args):
        return self.session.reply(json.dumps(dict(id=1, op=op, **args)).encode())

    def test_unmodified_script_over_stdin(self):
        replies = invoke(SCRIPT, b'{"id":1,"op":"hello"}\n{"id":2,"op":"fetch"}\n')
        self.assertEqual(replies, [{"id": 1, "ok": False, "error": "session"},
                                   {"id": 2, "ok": False, "error": "unavailable"}])

    def test_interactive_replies_before_eof(self):
        with subprocess.Popen([sys.executable, "-u", "-c", BOOTSTRAP],
                              env={"XDG_RUNTIME_DIR": "/daylight-no-desktop"},
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            try:
                child.stdin.write(str(len(SCRIPT)).encode() + b"\n" + SCRIPT)
                for number, op in enumerate(("hello", "arm"), 1):
                    child.stdin.write(json.dumps(dict(id=number, op=op)).encode() + b"\n")
                    child.stdin.flush()
                    self.assertTrue(select.select([child.stdout], [], [], 2)[0])
                    self.assertEqual(json.loads(child.stdout.readline())["id"], number)
                child.stdin.close()
                self.assertEqual(child.wait(timeout=2), 0)
                self.assertEqual(child.stdout.read(), b"")
                self.assertEqual(child.stderr.read(), b"")
            finally:
                if child.poll() is None:
                    child.kill()

    def test_pipelined_bootstrap_and_bounded_recovery(self):
        # Exercise the actual event loop on a pipe with only the backend replaced.
        import inspect
        fake = inspect.getsource(FakeDesktop).replace("c.", "").replace("value = TEXT", 'value = b"x"')
        script = SCRIPT.replace(b'if __name__ == "__main__":', fake.encode() + b'\nif __name__ == "__main__":')
        script = script.replace(b"serve(sys.stdin.buffer, sys.stdout.buffer)",
                                b"serve(sys.stdin.buffer, sys.stdout.buffer, FakeDesktop)")
        payload = base64.b64encode(b"x" * c.LIMIT)
        commands = (b'{"id":1,"op":"hello"}\n' + b"a" * 100000 + b"\n"
                    + b'{"id":2,"op":"write","data":"' + payload + b'"}\n'
                    + b'{"id":3,"op":"fetch"}\n')
        self.assertEqual(invoke(script, commands), [
            {"id": 1, "ok": True, "backend": "x11"},
            {"id": 0, "ok": False, "error": "too_large"},
            {"id": 2, "ok": True}, {"id": 3, "ok": True, "data": payload.decode()}])

    def test_arm_observes_generations_even_for_identical_fast_recopy(self):
        self.assertEqual(self.ask("arm"), {"id": 1, "ok": True})
        self.assertEqual(self.backend.reads, 0)
        self.backend.generation += 1
        self.assertEqual(base64.b64decode(self.ask("read")["data"]), TEXT)
        self.assertEqual(self.ask("read")["error"], "unchanged")
        self.ask("arm")
        self.assertEqual(self.ask("read")["error"], "unchanged")
        self.assertEqual(self.backend.reads, 1)
        self.assertEqual(base64.b64decode(self.ask("fetch")["data"]), TEXT)

    def test_validation_and_disarming(self):
        for value, code in ((b"", "not_text"), (b"a\0", "invalid"), (b"\xff", "invalid"),
                            (b"x" * (c.LIMIT + 1), "too_large")):
            self.assertEqual(self.ask("write", data=base64.b64encode(value).decode())["error"], code)
            self.backend.value = value
            self.assertEqual(self.ask("fetch")["error"], code)
        for value in ("Zg==\n", "Zh==", "-__-", "文", None, 42):
            self.assertEqual(self.ask("write", data=value)["error"], "invalid")
        self.assertEqual(self.backend.writes, 0)
        self.ask("arm")
        self.ask("write", data=base64.b64encode(TEXT).decode())
        self.assertEqual(self.backend.value, TEXT)
        self.assertEqual(self.ask("read")["error"], "unchanged")

    def test_no_reflected_content(self):
        for raw in (b"private", b'{"id":true,"op":"hello"}', b'[]', b"\xff",
                    b'{"id":5,"op":"write","unexpected":"private"}'):
            reply = self.session.reply(raw)
            self.assertEqual(reply["error"], "invalid")
            self.assertNotIn("private", repr(reply))
        self.backend.current = Mock(side_effect=RuntimeError("private"))
        self.assertEqual(self.ask("fetch"), {"id": 1, "ok": False, "error": "failed"})
        self.assertTrue(self.backend.closed)

    def test_no_implicit_retry_or_write_after_timeout(self):
        self.backend.write = Mock(side_effect=c.Failure("timeout"))
        reply = self.ask("write", data=base64.b64encode(TEXT).decode())
        self.assertEqual(reply["error"], "timeout")
        self.backend.write.assert_called_once()

    def test_superseded_or_echoed_selection_is_never_returned(self):
        def changed_during_transfer(end):
            self.backend.generation += 1
            return TEXT

        self.backend.current = changed_during_transfer
        self.assertEqual(self.ask("fetch")["error"], "unchanged")
        self.ask("arm")
        self.backend.generation += 1
        self.backend.ours = lambda: True
        self.backend.current = Mock()
        self.assertEqual(self.ask("read")["error"], "unchanged")
        self.backend.current.assert_not_called()


class EnvironmentTests(unittest.TestCase):
    def discover(self, values, names=(), **env):
        response = subprocess.CompletedProcess([], 0, values)
        with patch.dict(os.environ, env, clear=True), patch.object(c, "owned", return_value=True), \
                patch.object(c.os, "listdir", return_value=names), patch.object(c.os, "getuid", return_value=1001), \
                patch.object(c.os.path, "isdir", return_value=True), \
                patch.object(c.subprocess, "run", return_value=response) as run:
            result = c.desktop_environment()
            self.assertEqual(run.call_args.args[0], ["/usr/bin/systemctl", "--user", "show-environment"])
            self.assertNotIn("SECRET", run.call_args.kwargs["env"])
            return result

    def test_noninteractive_and_forwarding(self):
        values = b"UNKNOWN=private\nWAYLAND_DISPLAY=wayland-1\nDISPLAY=:2\nXAUTHORITY=/run/user/1001/xauth\n"
        self.assertEqual(self.discover(values, DISPLAY="localhost:10.0", SECRET="private"),
                         ("/run/user/1001/wayland-1", ":2", "/run/user/1001/xauth"))

    def test_ambiguous_or_nonlocal_fails_closed(self):
        with self.assertRaisesRegex(c.Failure, "session"):
            self.discover(b"", ["wayland-0", "wayland-1"])
        with self.assertRaisesRegex(c.Failure, "session"):
            self.discover(b"DISPLAY=:2", DISPLAY=":3")
        with self.assertRaisesRegex(c.Failure, "session"):
            self.discover(b"WAYLAND_DISPLAY=/tmp/not-ours")
        self.assertIsNone(self.discover(b"DISPLAY=remote:1")[1])

    def test_xwayland_fallback_only_when_protocol_missing(self):
        with patch.object(c.sys, "platform", "linux"), \
                patch.object(c, "desktop_environment", return_value=("/fake", ":2", None)), \
                patch.dict(os.environ, {}, clear=True), patch.object(c, "X11") as x11, \
                patch.object(c, "Wayland", side_effect=c.Failure("unavailable")) as wl:
            self.assertIs(c.connect(), x11.return_value)
            wl.side_effect = c.Failure("session")
            with self.assertRaisesRegex(c.Failure, "session"):
                c.connect()
            x11.assert_called_once_with(":2")
