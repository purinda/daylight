import CryptoKit
import XCTest
@testable import DaylightClipboard

final class SSHHostKeyTests: XCTestCase {
    func testCreateMissingAppFolderAndLeaveExistingPermissionsAlone() async throws {
        for existing in [true, false] {
            let fixture = try HostFixture([.unknown, .add, .ready])
            let parent = fixture.root.appending(path: "Daylight")
            if existing {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: parent.path)
            }
            let store = SSHHostKeyStore(directory: parent.appending(path: "SSH"),
                                        userFiles: [fixture.other.path], systemFiles: [fixture.system.path])
            let channel = try fixture.channel(using: store)
            defer { channel.close() }
            let result = try await channel.request(.hello, text: nil)
            XCTAssertEqual(result, "x11")
            XCTAssertEqual(try fixture.mode(parent), existing ? 0o750 : 0o700)
            XCTAssertEqual(try fixture.mode(store.directory), 0o700)
            XCTAssertEqual(try fixture.mode(store.directory.appending(path: store.name(for: "studio.local"))), 0o600)
        }
    }

    func testEnrollmentRaceDoesNotOverwriteAnotherPin() throws {
        let fixture = try HostFixture([])
        let store = fixture.store
        XCTAssertThrowsError(try store.enroll(host: "studio.local", interrupted: { false }) { _ in
            XCTAssertThrowsError(try store.enroll(host: "studio.local", interrupted: { false }) { _ in
                XCTFail("Concurrent enrollment acquired the lock")
            })
            let name = try XCTUnwrap(try fixture.files.first)
            let staged = try FileHandle(forWritingTo: fixture.directory.appending(path: name))
            try staged.write(contentsOf: Data(fixture.record.utf8))
            try staged.close()
            try fixture.alternative.write(to: fixture.pin, atomically: true, encoding: .utf8)
        })
        XCTAssertEqual(try String(contentsOf: fixture.pin), fixture.alternative)
        XCTAssertEqual(try fixture.files, [fixture.pin.lastPathComponent])
    }

    func testRetryCannotUseMissingOrReplacedPin() throws {
        let fixture = try HostFixture([])
        let store = fixture.store
        let key = try store.enroll(host: "studio.local", interrupted: { false }) { _ in
            let name = try XCTUnwrap(try fixture.files.first)
            let staged = try FileHandle(forWritingTo: fixture.directory.appending(path: name))
            try staged.write(contentsOf: Data(fixture.record.utf8))
            try staged.close()
        }
        let options = try store.strict(host: "studio.local", requiredPin: key, interrupted: { false })
        // A new ordinary entry between the check and SSH cannot expand trust.
        XCTAssertEqual(options, ["-o", "UserKnownHostsFile=\"\(fixture.pin.path)\"",
                                 "-o", "GlobalKnownHostsFile=\"\(fixture.pin.path)\""])
        try Data(fixture.alternative.utf8).write(to: fixture.pin)
        XCTAssertThrowsError(try store.strict(host: "studio.local", requiredPin: key, interrupted: { false }))
        try FileManager.default.removeItem(at: fixture.pin)
        XCTAssertThrowsError(try store.strict(host: "studio.local", requiredPin: key, interrupted: { false }))
    }

    func testHashedHostEntryStopsEnrollment() async throws {
        let fixture = try HostFixture([.unknown])
        // The OpenSSH hashed hostname file format uses HMAC-SHA1.
        let salt = Data(repeating: 3, count: 20)
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data("studio.local".utf8),
                                                         using: SymmetricKey(data: salt))
        let name = "|1|" + salt.base64EncodedString() + "|" + Data(mac).base64EncodedString()
        try fixture.record.replacingOccurrences(of: "studio.local", with: name)
            .write(to: fixture.other, atomically: true, encoding: .utf8)
        try await fixture.expectFailure(.hostKeyChanged)
        XCTAssertEqual(fixture.modes, [false])
    }

    func testKnownHostUsesStrictLoginOnly() async throws {
        let fixture = try HostFixture([.ready])
        try fixture.record.write(to: fixture.other, atomically: true, encoding: .utf8)
        let channel = try fixture.channel()
        defer { channel.close() }
        let result = try await channel.request(.hello, text: nil)
        XCTAssertEqual(result, "x11")
        XCTAssertEqual(fixture.modes, [false])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.path))
        XCTAssertEqual(try String(contentsOf: fixture.other), fixture.record)
    }

    func testAutomaticReconnectDoesNotEnrollAnUnknownKey() async throws {
        let fixture = try HostFixture([.unknown])
        let channel = try fixture.channel(allowFirstUse: false)
        defer { channel.close() }
        do {
            _ = try await channel.request(.hello, text: nil)
            XCTFail("Unexpected automatic enrollment")
        } catch {
            XCTAssertEqual(error as? ClipboardFailure, .missingTrust)
        }
        XCTAssertEqual(fixture.modes, [false])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.path))
    }

    func testNewHostEnrolledOnceStrictRetryAndReconnectWithoutPrompt() async throws {
        let fixture = try HostFixture([.unknown, .add, .ready, .ready])
        try fixture.record.replacingOccurrences(of: "studio.local", with: "other.invalid")
            .write(to: fixture.other, atomically: true, encoding: .utf8)
        for attempt in 0..<2 {
            let channel = try fixture.channel(allowFirstUse: attempt == 0)
            defer { channel.close() }
            let result = try await channel.request(.hello, text: nil)
            XCTAssertEqual(result, "x11")
            // A queued termination from the initial strict child must not
            // close the authenticated replacement.
            try await Task.sleep(for: .milliseconds(20))
            let text = try await channel.request(.fetch, text: nil)
            XCTAssertEqual(text, "fixture")
        }
        XCTAssertEqual(fixture.modes, [false, true, false, false])
        XCTAssertEqual(try String(contentsOf: fixture.pin), fixture.record)
        XCTAssertEqual(try fixture.files, [fixture.pin.lastPathComponent])
        XCTAssertEqual(try fixture.mode(fixture.pin), 0o600)
        XCTAssertEqual(try fixture.mode(fixture.directory), 0o700)
        XCTAssertTrue(try String(contentsOf: fixture.other).hasPrefix("other.invalid"))
    }

    func testNoEnrollmentForGenericVerificationAuthNetworkChangedOrRevoked() async throws {
        for (failure, expected): (HostFixture.Step, ClipboardFailure) in [
            (.generic, .trust), (.auth, .auth), (.offline, .connectionRefused),
            (.changed, .hostKeyChanged), (.revoked, .hostKeyChanged)
        ] {
            let fixture = try HostFixture([failure])
            try await fixture.expectFailure(expected)
            XCTAssertEqual(fixture.modes, [false])
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.path))
        }
    }

    func testNoRetryWhenOpenSSHContinuesAfterWriteFailureOrKeyChange() async throws {
        for (failure, expected): (HostFixture.Step, ClipboardFailure) in [
            (.unwritten, .trust), (.partial, .trust), (.other, .trust),
            (.writeFailure, .trust), (.changed, .hostKeyChanged), (.revoked, .hostKeyChanged)
        ] {
            let fixture = try HostFixture([.unknown, failure])
            try await fixture.expectFailure(expected)
            XCTAssertEqual(fixture.modes, [false, true])
            XCTAssertEqual(try fixture.files, [])
        }
    }

    func testLoginOrChangedKeyOnRetryPreservesPinAndNeverReenrolls() async throws {
        for (failure, expected): (HostFixture.Step, ClipboardFailure) in [
            (.auth, .auth), (.changed, .hostKeyChanged), (.unknown, .trust)
        ] {
            let fixture = try HostFixture([.unknown, .add, failure])
            try await fixture.expectFailure(expected)
            XCTAssertEqual(fixture.modes, [false, true, false])
            XCTAssertEqual(try String(contentsOf: fixture.pin), fixture.record)
        }
    }

    func testConflictingOrdinaryOrRevokedEntryCannotOverridePin() async throws {
        for global in [false, true] {
            for marker in ["", "@revoked "] {
                let fixture = try HostFixture([])
                try fixture.makePin()
                let path = global ? fixture.system : fixture.other
                let record = marker.isEmpty ? fixture.alternative : marker + fixture.record
                try record.write(to: path, atomically: true, encoding: .utf8)
                try await fixture.expectFailure(.hostKeyChanged)
                XCTAssertTrue(fixture.modes.isEmpty)
                XCTAssertEqual(try String(contentsOf: path), record)
                XCTAssertEqual(try String(contentsOf: fixture.pin), fixture.record)
            }
        }
    }

    func testMatchingOrdinaryKeyRemainsUsableAndConflictingWildcardStopsEnrollment() async throws {
        let known = try HostFixture([.ready])
        try known.makePin()
        try known.record.write(to: known.other, atomically: true, encoding: .utf8)
        let channel = try known.channel()
        defer { channel.close() }
        let reply = try await channel.request(.hello, text: nil)
        XCTAssertEqual(reply, "x11")
        let conflict = try HostFixture([.unknown])
        try conflict.alternative.replacingOccurrences(of: "studio.local", with: "*.local")
            .write(to: conflict.other, atomically: true, encoding: .utf8)
        try await conflict.expectFailure(.hostKeyChanged)
        XCTAssertEqual(conflict.modes, [false])
    }

    func testRefuseSymlinksHardlinksWeakPermissionsAndMalformedPin() async throws {
        for problem in ["folder", "symlink", "hardlink", "permission", "badRecord"] {
            let fixture = try HostFixture([])
            try fixture.record.write(to: fixture.other, atomically: true, encoding: .utf8)
            let fm = FileManager.default
            if problem == "folder" {
                try fm.createSymbolicLink(at: fixture.directory, withDestinationURL: fixture.root)
            } else {
                try fixture.makePin()
                switch problem {
                case "symlink", "hardlink":
                    try fm.removeItem(at: fixture.pin)
                    if problem == "symlink" { try fm.createSymbolicLink(at: fixture.pin, withDestinationURL: fixture.other) }
                    else { try fm.linkItem(at: fixture.other, to: fixture.pin) }
                case "permission": try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.pin.path)
                default: try Data("invalid".utf8).write(to: fixture.pin)
                }
            }
            try await fixture.expectFailure(.trust)
            XCTAssertEqual(try String(contentsOf: fixture.other), fixture.record)
            XCTAssertTrue(fixture.modes.isEmpty)
        }
    }

    func testDisconnectDuringEnrollmentDiscardsStagedKey() async throws {
        let fixture = try HostFixture([.unknown, .delay])
        let channel = try fixture.channel()
        let request = Task { try await channel.request(.hello, text: nil) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: fixture.signal.path), .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.signal.path))
        channel.close()
        do {
            _ = try await request.value
            XCTFail("Cancelled enrollment completed")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try fixture.files, [])
        XCTAssertEqual(fixture.modes, [false, true])
    }
}

// Deterministic OpenSSH stand-in. Every channel uses isolated files and
// replaces the executable before launch. Only local ssh-keygen -F runs on
// explicitly named fixtures to exercise OpenSSH's own name matching.
private final class HostFixture: @unchecked Sendable {
    enum Step { case ready, generic, unknown, auth, offline, changed, revoked, add, unwritten, partial, other, writeFailure, delay }
    private let lock = NSLock()
    private var steps: [Step]
    private var attempts: [Bool] = []
    var modes: [Bool] { lock.withLock { attempts } }
    let root = FileManager.default.temporaryDirectory.appending(path: "Daylight test " + UUID().uuidString)
    var directory: URL { root.appending(path: "Private SSH") }
    var other: URL { root.appending(path: "user known_hosts") }
    var system: URL { root.appending(path: "system known_hosts") }
    var signal: URL { root.appending(path: "staged") }
    var store: SSHHostKeyStore {
        SSHHostKeyStore(directory: directory, userFiles: [other.path], systemFiles: [system.path])
    }
    var pin: URL { directory.appending(path: store.name(for: "studio.local")) }
    var files: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: directory.path) } }

    private func entry(_ seed: UInt8) -> String {
        let key = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + Data(repeating: seed, count: 32)
        return "studio.local ssh-ed25519 " + key.base64EncodedString() + "\n"
    }
    var record: String { entry(1) }
    var alternative: String { entry(2) }

    init(_ steps: [Step]) throws {
        self.steps = steps
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("fixture".utf8).write(to: root.appending(path: "helper.py"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func makePin() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try record.write(to: pin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pin.path)
    }

    func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func expectFailure(_ reason: ClipboardFailure) async throws {
        let test = try channel()
        defer { test.close() }
        do {
            _ = try await test.request(.hello, text: nil)
            XCTFail("Expected failure")
        } catch { XCTAssertEqual(error as? ClipboardFailure, reason) }
    }

    func channel(using selection: SSHHostKeyStore? = nil, allowFirstUse: Bool = true) throws -> SSHChannel {
        let selected = selection ?? store
        return try SSHChannel(host: "studio.local", user: "fixture", allowFirstUse: allowFirstUse,
                              store: selected, script: root.appending(path: "helper.py"),
                              configure: { [self] in configure($0, directory: selected.directory) })
    }

    private func configure(_ process: Process, directory: URL) {
        let args = process.arguments ?? []
        let enrollment = args.contains("StrictHostKeyChecking=accept-new")
        let step: Step = lock.withLock {
            attempts.append(enrollment)
            if steps.isEmpty { XCTFail("Unexpected SSH attempt"); return .generic }
            return steps.removeFirst()
        }
        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertTrue(args.contains("UpdateHostKeys=no"))
        XCTAssertEqual(process.environment?["SSH_ASKPASS_REQUIRE"], "never")
        let option = args.first(where: { $0.hasPrefix("UserKnownHostsFile=") }) ?? ""
        let pinned = directory.appending(path: store.name(for: "studio.local"))
        if FileManager.default.fileExists(atPath: pinned.path) {
            XCTAssertTrue(args.contains("GlobalKnownHostsFile=\"\(pinned.path)\""))
            XCTAssertEqual(option, "UserKnownHostsFile=\"\(pinned.path)\"")
        } else {
            XCTAssertTrue(args.contains("GlobalKnownHostsFile=\"\(system.path)\""))
            XCTAssertTrue(option.hasSuffix("\"\(other.path)\""))
        }
        if enrollment {
            XCTAssertTrue(option.hasPrefix("UserKnownHostsFile=\"\(directory.path)/.pending-"))
            XCTAssertEqual(args.last, "true")
            XCTAssertNil(process.environment?["SSH_AUTH_SOCK"])
            for field in ["IdentityAgent=none", "PreferredAuthentications=none", "PubkeyAuthentication=no",
                          "PasswordAuthentication=no", "KbdInteractiveAuthentication=no"] {
                XCTAssertTrue(args.contains(field))
            }
        } else {
            XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
            XCTAssertEqual(args.last, SSHCommand.bootstrap)
        }
        let staged = String(option.dropFirst("UserKnownHostsFile=\"".count).prefix(while: { $0 != "\"" }))
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.environment = ["PATH": "/usr/bin:/bin", "RECORD": record, "STAGE": staged, "SIGNAL": signal.path]
        let script: String
        switch step {
        case .ready:
            script = #"""
            s=sys.stdin.buffer
            s.read(int(s.readline()))
            s.readline()
            print('{"id":1,"ok":true,"backend":"x11"}')
            for line in s:
                print('{"id":2,"ok":true,"data":"Zml4dHVyZQ=="}')
            """#
        case .unknown: script = "sys.exit('No ED25519 host key is known for studio.local and you have requested strict checking.')"
        case .generic: script = "sys.exit('Host key verification failed.')"
        case .auth, .unwritten: script = "sys.exit('Permission denied (publickey).')"
        case .offline: script = "sys.exit('Connection refused')"
        case .changed: script = "sys.exit('REMOTE HOST IDENTIFICATION HAS CHANGED!')"
        case .revoked: script = "sys.exit('REVOKED HOST KEY DETECTED!')"
        case .writeFailure: script = "sys.exit('Failed to add the host to the list of known hosts (fixture).')"
        case .partial, .other, .add, .delay:
            guard enrollment, staged.hasPrefix(directory.path + "/.pending-") else { XCTFail("Unsafe fixture path"); return }
            let suffix = step == .partial ? "[:-1]" : step == .other ? ".replace('studio.local','other.invalid')" : ""
            let delay = step == .delay ? "open(os.environ['SIGNAL'], 'w').close(); time.sleep(10)" : ""
            script = """
            with open(os.environ['STAGE'], 'a') as f: f.write(os.environ['RECORD']\(suffix))
            \(delay)
            sys.exit('Permission denied (publickey).')
            """
        }
        process.arguments = ["-I", "-B", "-u", "-c", "import sys,os,time\n" + script]
    }
}
