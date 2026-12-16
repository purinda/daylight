import Foundation

/// One worker and one SSH child for a sharing session. Only the worker
/// touches the pipes. A cancelled transfer still consumes its one reply.
final class SSHChannel: ClipboardChannel, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.daylight.clipboard.ssh", qos: .userInitiated)
    private let stopping = Cancellation()
    private struct Setup: Sendable {
        let command: SSHCommand
        let store: SSHHostKeyStore
        let allowFirstUse: Bool
        let script: URL?
        let configure: @Sendable (Process) -> Void

        func process(options: [String], enrolling: Bool) -> Process {
            let process = command.process(knownHosts: options, enrolling: enrolling)
            configure(process)
            return process
        }
    }

    private let setup: Setup?
    private let launch: (@Sendable () throws -> (Process, Data))?
    private var attempt = UUID()
    private let closed: @Sendable (ClipboardFailure) -> Void
    private let timeout: Duration
    private var child: Child?
    private var sequence = 0

    init(host: String, user: String, allowFirstUse: Bool = true, store: SSHHostKeyStore = .application,
         script: URL? = Bundle.main.url(forResource: "daylight_clipboard", withExtension: "py"),
         configure: @escaping @Sendable (Process) -> Void = { _ in },
         closed: @escaping @Sendable (ClipboardFailure) -> Void = { _ in }) throws {
        setup = try Setup(command: SSHCommand(host: host, user: user), store: store, allowFirstUse: allowFirstUse,
                          script: script, configure: configure)
        launch = nil
        timeout = .seconds(4)
        self.closed = closed
    }

    init(timeout: Duration = .seconds(4), closed: @escaping @Sendable (ClipboardFailure) -> Void,
         launch: @escaping @Sendable () throws -> (Process, Data)) {
        setup = nil
        self.timeout = timeout
        self.launch = launch
        self.closed = closed
    }

    func request(_ op: ClipboardOperation, text: String?) async throws -> String? {
        let cancelled = Cancellation()
        let deadline = ContinuousClock.now + (op == .hello ? .seconds(10) : timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        guard !cancelled.value, !self.stopping.value else { throw CancellationError() }
                        let id = self.sequence + 1
                        let frame = try ClipboardProtocol.request(op, id: id, text: text)
                        let reply: Data
                        if op == .hello && self.child == nil {
                            reply = try self.start(frame, deadline: deadline, cancelled: cancelled)
                        } else {
                            guard let child = self.child else { throw ClipboardFailure.connection }
                            reply = try child.exchange(frame, deadline: deadline,
                                                       cancelled: cancelled, stopping: self.stopping)
                        }
                        self.sequence = id
                        let result = try ClipboardProtocol.reply(op, id: id, bytes: reply)
                        continuation.resume(returning: result)
                    } catch is CancellationError {
                        continuation.resume(throwing: CancellationError())
                    } catch {
                        let failure = error as? ClipboardFailure ?? .connection
                        if failure.endsSession { self.finish(failure) }
                        continuation.resume(throwing: failure)
                    }
                }
            }
        } onCancel: {
            cancelled.cancel()
        }
    }

    // Only a fresh hello may enroll, never a failed transfer or login. Both
    // attempts carrying the clipboard helper require strict host verification.
    private func start(_ frame: Data, deadline: ContinuousClock.Instant, cancelled: Cancellation) throws -> Data {
        func interrupted() -> Bool { cancelled.value || stopping.value }
        func connect(until end: ContinuousClock.Instant, requiredPin: String? = nil) throws -> Data {
            let process: Process
            var bytes: Data
            if let setup {
                bytes = try SSHCommand.preamble(resource: setup.script)
                let options = try setup.store.strict(host: setup.command.host, requiredPin: requiredPin,
                                                     interrupted: interrupted)
                process = setup.process(options: options, enrolling: false)
            } else if let launch {
                (process, bytes) = try launch()
            } else { throw ClipboardFailure.connection }
            guard !interrupted() else { throw CancellationError() }
            let token = UUID()
            attempt = token
            let connection = try Child(process: process, queue: queue) { [weak self] in
                self?.queue.async { [weak self] in
                    guard let self, self.attempt == token, let child = self.child else { return }
                    self.finish(child.diagnosis())
                }
            }
            child = connection
            bytes.append(frame)
            return try connection.exchange(bytes, deadline: end, cancelled: cancelled, stopping: stopping)
        }

        do { return try connect(until: deadline) }
        catch ClipboardFailure.trust {
            guard let setup, child?.unknownHost == true else { throw ClipboardFailure.trust }
            // An automatic reconnect must never silently replace missing trust.
            guard setup.allowFirstUse else { throw ClipboardFailure.missingTrust }
            child?.stop()
            child = nil
            let pin = try setup.store.enroll(host: setup.command.host, interrupted: interrupted) { options in
                guard !interrupted() else { throw CancellationError() }
                let process = setup.process(options: options, enrolling: true)
                let probe = try Child(process: process, queue: queue, exited: {})
                defer { probe.stop() }
                do {
                    _ = try probe.exchange(Data(), deadline: .now + .seconds(8),
                                           cancelled: cancelled, stopping: stopping)
                    throw ClipboardFailure.protocolError
                } catch ClipboardFailure.auth, ClipboardFailure.connection {
                    // Authentication is deliberately disabled. EOF is expected.
                    // The store verifies the write before allowing a strict retry.
                }
            }
            guard !interrupted() else { throw CancellationError() }
            return try connect(until: .now + .seconds(10), requiredPin: pin)
        }
    }

    func close() {
        stopping.cancel()
        queue.async { self.finish(nil) }
    }

    private func finish(_ failure: ClipboardFailure?) {
        let notify = !stopping.value
        stopping.cancel()
        child?.stop()
        child = nil
        if notify, let failure { closed(failure) }
    }
}

private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func cancel() { lock.withLock { flag = true } }
}

private final class Child {
    private let process: Process
    private let processExited = DispatchSemaphore(value: 0)
    private let input: FileHandle
    private let output: FileHandle
    private let errors: FileHandle
    private let diagnostics: DispatchSourceRead
    private var diagnostic = SSHDiagnostic()
    var unknownHost: Bool { diagnostic.unknownHost }

    init(process: Process, queue: DispatchQueue, exited: @escaping @Sendable () -> Void) throws {
        self.process = process
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        errors = stderr.fileHandleForReading
        for handle in [input, output, errors] {
            guard fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw ClipboardFailure.connection }
        }
        // Do not change SIGPIPE disposition for the streaming app.
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw ClipboardFailure.connection }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { [processExited] _ in
            processExited.signal()
            exited()
        }
        try process.run()
        diagnostics = DispatchSource.makeReadSource(fileDescriptor: errors.fileDescriptor, queue: queue)
        diagnostics.setEventHandler { [weak self] in self?.drainErrors() }
        diagnostics.setCancelHandler { [errors] in try? errors.close() }
        diagnostics.activate()
    }

    // Drain stderr during exchanges and while idle. Never echo the server's
    // diagnostics. Retain only a short overlap to match split messages.
    private func drainErrors() {
        guard !diagnostics.isCancelled else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<16 {
            let count = read(errors.fileDescriptor, &buffer, buffer.count)
            if count == 0 { diagnostics.cancel() }
            guard count > 0 else { return }
            diagnostic.append(buffer.prefix(count))
        }
    }

    func diagnosis() -> ClipboardFailure {
        // EOF on stdout or EPIPE on stdin does not imply EOF on stderr.
        // Give SSH a bounded interval to finish its diagnostic on this worker.
        let deadline = DispatchTime.now() + .milliseconds(250)
        repeat {
            drainErrors()
            if diagnostics.isCancelled || diagnostic.reason == .hostKeyChanged { break }
            var descriptor = pollfd(fd: errors.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 25) < 0 && errno != EINTR { break }
        } while DispatchTime.now() < deadline
        // Both pipes can close before Foundation delivers the exit status.
        // A shell's command-not-found message may be in another language.
        if diagnostic.reason == .connection, processExited.wait(timeout: deadline) == .success,
           process.terminationReason == .exit,
           process.terminationStatus == 127 { return .python }
        return diagnostic.reason
    }

    // poll bounds both directions, even if SSH stalls before accepting stdin
    // or the remote process writes a partial line and stops responding.
    func exchange(_ data: Data, deadline: ContinuousClock.Instant,
                  cancelled: Cancellation, stopping: Cancellation) throws -> Data {
        var offset = 0
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ContinuousClock.now < deadline {
            guard !stopping.value, offset > 0 || !cancelled.value else { throw CancellationError() }
            var descriptors = [
                pollfd(fd: offset < data.count ? input.fileDescriptor : -1, events: Int16(POLLOUT), revents: 0),
                pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: diagnostics.isCancelled ? -1 : errors.fileDescriptor, events: Int16(POLLIN), revents: 0)
            ]
            let count = poll(&descriptors, 3, 50)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw diagnosis() }
            if descriptors[2].revents != 0 { drainErrors() }
            if descriptors[0].revents != 0 {
                if offset == 0 && cancelled.value { throw CancellationError() }
                let written = data.withUnsafeBytes {
                    write(input.fileDescriptor, $0.baseAddress!.advanced(by: offset), $0.count - offset)
                }
                if written > 0 { offset += written }
                else if errno != EAGAIN && errno != EINTR { throw diagnosis() }
            }
            if descriptors[1].revents != 0 {
                let received = read(output.fileDescriptor, &buffer, buffer.count)
                if received < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                guard received > 0 else { throw diagnosis() }
                guard offset == data.count, reply.count + received <= ClipboardProtocol.lineLimit
                else { throw ClipboardFailure.protocolError }
                reply.append(contentsOf: buffer.prefix(received))
                if let end = reply.firstIndex(of: 10) {
                    guard end + 1 == reply.count else { throw ClipboardFailure.protocolError }
                    guard ContinuousClock.now < deadline else { throw ClipboardFailure.expired }
                    return reply.prefix(end)
                }
                guard reply.count < ClipboardProtocol.lineLimit else { throw ClipboardFailure.protocolError }
            }
        }
        throw ClipboardFailure.expired
    }

    func stop() {
        diagnostics.cancel()
        try? input.close()
        try? output.close()
        process.terminationHandler = nil
        // First let Linux handle EOF and release its selection. Do not wait
        // on the main thread for an unresponsive SSH process to exit.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [process] in
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

// Shared by the strict session and the setup check. Diagnostics can report
// failure only. They can never supply a fingerprint or authorize trust.
struct SSHDiagnostic {
    private var errorTail = Data()
    private(set) var reason: ClipboardFailure = .connection
    private(set) var unknownHost = false

    mutating func append(_ bytes: ArraySlice<UInt8>) {
        errorTail.append(contentsOf: bytes)
        classify(String(decoding: errorTail, as: UTF8.self).lowercased())
        errorTail = Data(errorTail.suffix(64))
    }

    // OpenSSH emits the generic verification failure *after* the changed
    // key warning. Keep the most specific diagnosis across separate reads.
    private mutating func classify(_ message: String) {
        if message.contains("host key is known for") { unknownHost = true }
        if message.contains("remote host identification has changed") || message.contains("revoked host key")
            || message.contains("has changed and you have requested strict checking")
            || message.contains("key found for host ") || message.contains("was revoked and you have requested") {
            reason = .hostKeyChanged
        } else if reason == .hostKeyChanged {
            return
        } else if message.contains("failed to add the host to the list of known hosts") {
            reason = .trust
        } else if message.contains("host key verification failed") || message.contains("host key is known for") {
            reason = .trust
        } else if reason == .trust {
            return
        } else if message.contains("permission denied") || message.contains("too many authentication failures")
                    || message.contains("sign_and_send_pubkey") {
            reason = .auth
        } else if reason != .connection {
            return
        } else if message.contains("connection refused") {
            reason = .connectionRefused
        } else if message.contains("timed out") || message.contains("timeout before authentication") {
            reason = .connectionTimedOut
        } else if message.contains("could not resolve hostname") || message.contains("no route to host")
                    || message.contains("network is unreachable") {
            reason = .unreachable
        } else if message.contains("python3") && (message.contains("not found") || message.contains("unknown command")
                    || message.contains("no such file or directory")) {
            reason = .python
        }
    }
}
