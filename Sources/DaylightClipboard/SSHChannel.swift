import Foundation

/// One worker and one SSH child for a sharing session. Only the worker
/// touches the pipes. A cancelled transfer still consumes its one reply.
final class SSHChannel: ClipboardChannel, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.daylight.clipboard.ssh", qos: .userInitiated)
    private let stopping = Cancellation()
    private let launch: @Sendable () throws -> (Process, Data)
    private let closed: @Sendable (ClipboardFailure) -> Void
    private let timeout: Duration
    private var child: Child?
    private var sequence = 0

    convenience init(host: String, user: String, closed: @escaping @Sendable (ClipboardFailure) -> Void) throws {
        let command = try SSHCommand(host: host, user: user)
        self.init(closed: closed) {
            let resource = Bundle.main.url(forResource: "daylight_clipboard", withExtension: "py")
            return try (command.process(), SSHCommand.preamble(resource: resource))
        }
    }

    init(timeout: Duration = .seconds(4), closed: @escaping @Sendable (ClipboardFailure) -> Void,
         launch: @escaping @Sendable () throws -> (Process, Data)) {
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
                        var bytes = Data()
                        if op == .hello && self.child == nil {
                            let (process, preamble) = try self.launch()
                            bytes = preamble
                            guard !self.stopping.value else { throw CancellationError() }
                            self.child = try Child(process: process, queue: self.queue) { [weak self = self] in
                                self?.queue.async { [weak self = self] in
                                    guard let self, let child = self.child else { return }
                                    self.finish(child.diagnosis())
                                }
                            }
                        }
                        guard let child = self.child else { throw ClipboardFailure.connection }
                        bytes.append(frame)
                        let reply = try child.exchange(bytes, deadline: deadline,
                                                       cancelled: cancelled, stopping: self.stopping)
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
    private var errorTail = Data()
    private var reason: ClipboardFailure = .connection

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
            errorTail.append(contentsOf: buffer.prefix(count))
            classify(String(decoding: errorTail, as: UTF8.self).lowercased())
            errorTail = Data(errorTail.suffix(64))
        }
    }

    // OpenSSH emits the generic verification failure *after* the changed
    // key warning. Keep the most specific diagnosis across separate reads.
    private func classify(_ message: String) {
        if message.contains("remote host identification has changed") || message.contains("revoked host key")
            || message.contains("has changed and you have requested strict checking") {
            reason = .hostKeyChanged
        } else if reason == .hostKeyChanged {
            return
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

    func diagnosis() -> ClipboardFailure {
        // EOF on stdout or EPIPE on stdin does not imply EOF on stderr.
        // Give SSH a bounded interval to finish its diagnostic on this worker.
        let deadline = DispatchTime.now() + .milliseconds(250)
        repeat {
            drainErrors()
            if diagnostics.isCancelled || reason == .hostKeyChanged { break }
            var descriptor = pollfd(fd: errors.fileDescriptor, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 25) < 0 && errno != EINTR { break }
        } while DispatchTime.now() < deadline
        // Both pipes can close before Foundation delivers the exit status.
        // A shell's command-not-found message may be in another language.
        if reason == .connection, processExited.wait(timeout: deadline) == .success,
           process.terminationReason == .exit,
           process.terminationStatus == 127 { return .python }
        return reason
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
