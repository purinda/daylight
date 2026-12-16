import XCTest
@testable import DaylightClipboard

final class SSHChannelTests: XCTestCase {
    @MainActor
    func testSetupCommandUsesOnlyValidatedShellSafeValues() async throws {
        for host in ["studio.local", "192.0.2.1", "2001:db8::1", "fe80::1%en0"] {
            let command = try XCTUnwrap(SharedClipboard.setupCommand(host: host, user: "linux.user-1"))
            XCTAssertEqual(command, "ssh -F /dev/null -o StrictHostKeyChecking=ask -o PreferredAuthentications=publickey -l linux.user-1 -- \(host) true")
        }
        for value in ["", "-oProxyCommand=cmd", "x;cmd", "$(cmd)", "x\ny", "x\0", "x y",
                      "x\ty", "user@host", "x|cmd", "x&cmd", "x'cmd", "x`cmd`", "x>file", "*", "$USER"] {
            XCTAssertNil(SharedClipboard.setupCommand(host: value, user: "linux"))
            XCTAssertNil(SharedClipboard.setupCommand(host: "studio.local", user: value))
        }
        for address in ["192.168.00.1", "127.1", "host:22", "fe80::1%en0;cmd", "a..b"] {
            XCTAssertNil(SharedClipboard.setupCommand(host: address, user: "linux"))
        }
    }

    func testSSHArgumentsAndValidation() throws {
        for host in ["workstation", "a-b.lan", "192.0.2.1", "2001:db8::1", "fe80::1%en0"] {
            let command = try SSHCommand(host: host, user: "linux.user-1")
            let args = command.arguments
            XCTAssertEqual(Array(args.suffix(5)), ["-l", "linux.user-1", "--", host, SSHCommand.bootstrap])
            for option in ["-T", "-a", "-x", "BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no",
                           "CheckHostIP=no", "ClearAllForwardings=yes", "PreferredAuthentications=publickey"] {
                XCTAssertTrue(args.contains(option))
            }
        }
        for host in ["", "-oProxyCommand=bad", "-x", "user@host", "one\ntwo", "host:22", "a..b",
                     "foo|command", "foo;bar", "::z", "::1%cmd", "fe80::1%a;cmd", "127.1", "192.168.00.1",
                     "http://host", "host\0", "user:password@host"] {
            XCTAssertThrowsError(try SSHCommand(host: host, user: "linux"))
        }
        for user in ["", "-x", "one two", "a@b", "x\ny", "x;bad", "x$HOME", "a:b", "a\0", "🤔",
                     String(repeating: "x", count: 33)] {
            XCTAssertThrowsError(try SSHCommand(host: "computer", user: user))
        }
        XCTAssertThrowsError(try SSHCommand.preamble(resource: nil))
    }

    func testRealPipesLargeWriteAndNoisyStderr() async throws {
        let channel = fixture(#"""
        import json, sys
        # Multibyte script data 🌄 tests preamble byte count.
        sys.stderr.write("fixture noise " * 30000)
        sys.stderr.flush()
        value = None
        for line in sys.stdin.buffer:
            req = json.loads(line)
            result = {"id": req["id"], "ok": True}
            if req["op"] == "hello":
                result["backend"] = "wayland"
            elif req["op"] == "write":
                value = req["data"]
            elif req["op"] == "fetch":
                result["data"] = value
            print(json.dumps(result), flush=True)
        """#)
        defer { channel.close() }
        let backend = try await channel.request(.hello, text: nil)
        XCTAssertEqual(backend, "wayland")
        let text = String(repeating: "🌄", count: 8192)
        _ = try await channel.request(.write, text: text)
        let result = try await channel.request(.fetch, text: nil)
        XCTAssertTrue(result?.utf8.elementsEqual(text.utf8) == true)
    }

    func testLinuxHelperProtocolWithMemoryOnlyDesktop() async throws {
        let resource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Linux/daylight_clipboard.py")
        let frame = try SSHCommand.preamble(resource: resource)
        let delimiter = try XCTUnwrap(frame.firstIndex(of: 10))
        let source = frame.dropFirst(delimiter + 1)
        XCTAssertEqual(Int(String(decoding: frame.prefix(delimiter), as: UTF8.self)), source.count)
        // Import definitions only. Supply our own in-memory desktop to the
        // real helper's event loop instead of running desktop discovery.
        let script = """
        __name__ = "fixture"
        \(String(decoding: source, as: UTF8.self))
        class MemoryDesktop:
            name = "x11"
            generation = 0
            def sync(self, end): pass
            def close(self): pass
            def ours(self): return False
            def write(self, value, end):
                self.value = value
                self.generation += 1
            def current(self, end): return self.value
            def until(self, condition, end, error):
                self.generation += 1
                if not condition(): raise Failure(error)
            def pump(self, timeout, extra): select.select([extra], [], [], timeout)
        serve(sys.stdin.buffer, sys.stdout.buffer, MemoryDesktop)
        """
        let channel = fixture(script)
        defer { channel.close() }
        let backend = try await channel.request(.hello, text: nil)
        XCTAssertEqual(backend, "x11")
        let text = "A\r\n🌄e\u{301}\n"
        _ = try await channel.request(.write, text: text)
        _ = try await channel.request(.arm, text: nil)
        let copy = try await channel.request(.read, text: nil)
        XCTAssertTrue(copy?.utf8.elementsEqual(text.utf8) == true)
        do {
            _ = try await channel.request(.read, text: nil)
            XCTFail("A second read needs a new arm")
        } catch { XCTAssertEqual(error as? ClipboardFailure, .unchanged) }
        let fetch = try await channel.request(.fetch, text: nil)
        XCTAssertTrue(fetch?.utf8.elementsEqual(text.utf8) == true)
    }

    func testSSHFailureCategoriesNeverExposeDiagnostics() async {
        for (line, expected): (String, ClipboardFailure) in [
            ("Host key verification failed.", .trust),
            ("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!", .hostKeyChanged),
            ("WARNING: REVOKED HOST KEY DETECTED!", .hostKeyChanged),
            ("Permission denied (publickey).", .auth),
            ("Too many authentication failures", .auth),
            ("Connection refused.", .connectionRefused),
            ("Operation timed out", .connectionTimedOut),
            ("Could not resolve hostname example.invalid", .unreachable),
            ("Network is unreachable", .unreachable),
            ("bash: line 1: python3: command not found", .python),
            ("sh: 1: python3: not found", .python),
            ("Connection reset by peer", .connection)
        ] {
            let channel = fixture("import sys; sys.stderr.write('private fixture message \(line)'); sys.exit(255)")
            do {
                _ = try await channel.request(.hello, text: nil)
                XCTFail("Expected connection failure")
            } catch {
                XCTAssertEqual(error as? ClipboardFailure, expected)
                XCTAssertFalse(expected.message.contains("private fixture"))
            }
            channel.close()
        }
    }

    func testChangedKeyTakesPriorityOverGenericFailureAndPermissionMessages() async {
        let channel = fixture(#"""
        import os, time
        os.write(2, b"WARNING: REMOTE HOST IDENTI")
        time.sleep(0.02)
        os.write(2, b"FICATION HAS CHANGED!\n")
        time.sleep(0.02)
        os.write(2, b"Host key verification failed.\nPermission denied (publickey).\n")
        sys.exit(255)
        """#)
        defer { channel.close() }
        do {
            _ = try await channel.request(.hello, text: nil)
            XCTFail("Expected changed host key")
        } catch {
            XCTAssertEqual(error as? ClipboardFailure, .hostKeyChanged)
        }
    }

    func testTrustFailureSurvivesStdoutClosingBeforeStderr() async {
        let channel = fixture(#"""
        import os, time
        os.close(1)
        time.sleep(0.04)
        os.write(2, b"No ED25519 host key is known for example.invalid and you have requested strict checking.\n")
        os.write(2, b"Host key verification failed.\n")
        sys.exit(255)
        """#)
        defer { channel.close() }
        do {
            _ = try await channel.request(.hello, text: nil)
            XCTFail("Expected strict host verification failure")
        } catch {
            XCTAssertEqual(error as? ClipboardFailure, .trust)
        }
    }

    func testMissingPythonExitCodeSurvivesBothPipesClosingEarly() async {
        // A localized remote shell may emit no recognizable English message.
        let channel = fixture(#"""
        import os, time
        os.close(1)
        os.close(2)
        time.sleep(0.04)
        os._exit(127)
        """#)
        defer { channel.close() }
        do {
            _ = try await channel.request(.hello, text: nil)
            XCTFail("Expected missing Python")
        } catch {
            XCTAssertEqual(error as? ClipboardFailure, .python)
        }
    }

    @MainActor
    func testStrictHostFailureStaysVisibleAfterOneWayPaste() async throws {
        let board = MemoryBoard()
        let link = SharedClipboard(board: board) { _, _, _, closed in
            self.fixture(#"""
            import os
            os.write(2, b"No ED25519 host key is known for example.invalid and you have requested strict checking.\n")
            os.write(2, b"Host key verification failed.\n")
            sys.exit(255)
            """#, closed: closed)
        }
        link.connect(host: "example.invalid", user: "fixture")
        let deadline = ContinuousClock.now + .seconds(3)
        while link.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(link.enabled)
        XCTAssertFalse(link.busy)
        XCTAssertFalse(link.ready)
        XCTAssertEqual(link.status, ClipboardFailure.trust.message)
        XCTAssertTrue(link.status.contains("save the SSH key"))
        XCTAssertFalse(link.status.contains("example.invalid"))
        XCTAssertEqual(board.reads, 0)
        XCTAssertEqual(link.pasteViaSunshine { _ in true }, "Text queued for Linux")
        XCTAssertEqual(link.status, ClipboardFailure.trust.message)
        link.disconnect()
    }

    func testPartialLineDeadlineAndOversizedReply() async throws {
        for (payload, expected): (String, ClipboardFailure) in [
            ("sys.stdout.write('{'); sys.stdout.flush(); time.sleep(3)", .expired),
            ("print('x' * 66000)", .protocolError)
        ] {
            let channel = fixture("""
            import sys,time
            sys.stdin.buffer.readline()
            print('{"id":1,"ok":true,"backend":"x11"}')
            sys.stdin.buffer.readline()
            \(payload)
            """, timeout: .milliseconds(150))
            _ = try await channel.request(.hello, text: nil)
            do {
                _ = try await channel.request(.fetch, text: nil)
                XCTFail("Received an invalid reply")
            } catch { XCTAssertEqual(error as? ClipboardFailure, expected) }
            channel.close()
        }
    }

    func testDisconnectInterruptsWaitingChild() async throws {
        let launched = expectation(description: "Process created")
        let exited = expectation(description: "SSH substitute stopped")
        let channel = fixture("import time; time.sleep(10)", launched: launched, exited: exited)
        let operation = Task { try await channel.request(.hello, text: nil) }
        await fulfillment(of: [launched], timeout: 2)
        try await Task.sleep(for: .milliseconds(100))
        channel.close()
        do {
            _ = try await operation.value
            XCTFail("Disconnected request completed")
        } catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [exited], timeout: 3)
    }

    // A local Python child runs the exact stdin bootstrap without SSH.
    private func fixture(_ script: String, timeout: Duration = .seconds(4),
                         launched: XCTestExpectation? = nil, exited: XCTestExpectation? = nil,
                         closed: @escaping @Sendable (ClipboardFailure) -> Void = { _ in }) -> SSHChannel {
        SSHChannel(timeout: timeout, closed: closed) {
            let process = Process()
            let bootstrap = SSHCommand.bootstrap.dropFirst("python3 -u -c '".count).dropLast()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.arguments = ["-I", "-B", "-u", "-c", String(bootstrap)]
            let bytes = Data("\(script.utf8.count)\n".utf8) + Data(script.utf8)
            if let launched, let exited {
                launched.fulfill()
                DispatchQueue.global().async {
                    let limit = ContinuousClock.now + .seconds(2)
                    while !process.isRunning && ContinuousClock.now < limit { usleep(1000) }
                    if process.isRunning {
                        process.waitUntilExit()
                        exited.fulfill()
                    }
                }
            }
            return (process, bytes)
        }
    }
}
