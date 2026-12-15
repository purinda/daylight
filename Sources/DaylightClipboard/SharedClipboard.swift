import Combine
import Foundation

@MainActor
public final class SharedClipboard: ObservableObject {
    @Published public private(set) var enabled = false
    @Published public private(set) var ready = false
    @Published public private(set) var busy = false
    @Published public private(set) var status = "Sharing off"

    typealias Factory = (String, String, @escaping @Sendable (ClipboardFailure) -> Void) throws -> any ClipboardChannel
    private let board: any MacClipboard
    private let factory: Factory
    private var channel: (any ClipboardChannel)?
    private var pending: Task<Void, Never>?
    private var session = UUID()
    private var generation = 0

    public convenience init() {
        self.init(board: SystemClipboard()) { host, user, closed in
            try SSHChannel(host: host, user: user, closed: closed)
        }
    }

    init(board: any MacClipboard, factory: @escaping Factory) {
        self.board = board
        self.factory = factory
    }

    deinit {
        pending?.cancel()
        channel?.close()
    }

    public func connect(host: String, user: String) {
        disconnect()
        enabled = true
        busy = true
        status = "Connecting over SSH…"
        let session = self.session
        do {
            let channel = try factory(host, user) { [weak self] failure in
                Task { @MainActor in
                    guard let self, self.session == session else { return }
                    self.fail(failure)
                }
            }
            self.channel = channel
            pending = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    let backend = try await channel.request(.hello, text: nil)
                    guard let self, self.session == session else { return }
                    guard backend == "wayland" || backend == "x11" else { throw ClipboardFailure.protocolError }
                    self.ready = true
                    self.busy = false
                    self.pending = nil
                    self.status = backend == "x11" ? "Ready · X11" : "Ready · Wayland"
                } catch {
                    guard let self, self.session == session else { return }
                    self.fail(error)
                }
            }
        } catch {
            fail(error)
        }
    }

    public func disconnect() {
        stop()
        enabled = false
        status = "Sharing off"
    }

    private func stop() {
        session = UUID()
        generation += 1
        pending?.cancel()
        pending = nil
        channel?.close()
        channel = nil
        ready = false
        busy = false
    }

    private func fail(_ error: Error) {
        stop()
        status = (error as? ClipboardFailure ?? .connection).message
    }

    /// Drop all effects of the in-flight transfer. The transport still drains
    /// an already-sent request to keep the next reply correctly framed.
    public func cancelPending() {
        guard ready, busy else { return }
        generation += 1
        pending?.cancel()
        pending = nil
        busy = false
        status = "Transfer cancelled"
    }

    @discardableResult
    public func handleShortcut(paste: Bool, send: @escaping @MainActor (Bool) -> Bool) -> Bool {
        guard enabled else { return false }
        transfer(paste ? .write : .arm, send: send)
        return true
    }

    public func fetch() {
        transfer(.fetch, send: nil)
    }

    private func transfer(_ op: ClipboardOperation, send: (@MainActor (Bool) -> Bool)?) {
        guard ready, let channel else { return } // Keep the setup error or connection status visible.
        guard !busy else {
            status = "Transfer in progress. Try again shortly."
            return
        }
        busy = true
        generation += 1
        let generation = self.generation
        let count = board.changeCount
        let board = self.board
        // Include time spent waiting for a Mac pasteboard owner, the SSH
        // worker or a main-actor turn, in addition to each pipe deadline.
        let deadline = ContinuousClock.now + .seconds(5)
        status = op == .write ? "Sending to Linux…" : "Getting Linux text…"
        pending = Task { [weak self] in
            defer {
                if self?.generation == generation {
                    self?.pending = nil
                    self?.busy = false
                }
            }
            do {
                try Task.checkCancellation()
                guard board.changeCount == count else { throw ClipboardFailure.changed }
                let text = op == .write ? try await board.read(ifUnchanged: count) : nil
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw ClipboardFailure.timeout }
                guard board.changeCount == count else { throw ClipboardFailure.changed }
                var reply = try await channel.request(op, text: text)
                guard self?.generation == generation else { return }
                guard ContinuousClock.now < deadline else { throw ClipboardFailure.timeout }
                guard board.changeCount == count else { throw ClipboardFailure.changed }
                if let send {
                    let paste = op == .write
                    guard send(paste) else {
                        self?.status = "Focus the Linux desktop and try again."
                        return
                    }
                    guard self?.generation == generation else { return }
                    if paste {
                        self?.status = "Paste shortcut sent"
                        return
                    }
                    reply = try await channel.request(.read, text: nil)
                }
                guard let self, self.generation == generation else { return }
                guard ContinuousClock.now < deadline else { throw ClipboardFailure.timeout }
                guard let reply else { throw ClipboardFailure.protocolError }
                try board.replace(with: reply, ifUnchanged: count)
                self.status = "Copied to Mac"
            } catch {
                guard let self, self.generation == generation else { return }
                let failure = error as? ClipboardFailure ?? .connection
                switch failure {
                case .protocolError, .connection, .expired, .session, .unavailable, .failed, .trust, .auth:
                    self.fail(failure)
                default: self.status = failure.message
                }
            }
        }
    }
}
