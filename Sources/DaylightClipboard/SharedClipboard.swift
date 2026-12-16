import Combine
import Foundation

@MainActor
public final class SharedClipboard: ObservableObject {
    @Published public private(set) var enabled = false
    @Published public private(set) var ready = false
    @Published public private(set) var busy = false
    @Published public private(set) var status = "Sharing off"

    typealias Factory = (String, String, Bool, @escaping @Sendable (ClipboardFailure) -> Void) throws -> any ClipboardChannel
    private let board: any MacClipboard
    private let now: () -> ContinuousClock.Instant
    private let factory: Factory
    private var channel: (any ClipboardChannel)?
    private var pending: Task<Void, Never>?
    private var session = UUID()
    private var generation = 0
    private var confirmation: (count: Int, deadline: ContinuousClock.Instant)?
    private var sendingText = false

    public convenience init() {
        self.init(board: SystemClipboard()) { host, user, allowFirstUse, closed in
            try SSHChannel(host: host, user: user, allowFirstUse: allowFirstUse, closed: closed)
        }
    }

    /// Validate saved accounts with the same rules used for actual connections.
    public static func acceptsAccount(host: String, user: String) -> Bool {
        (try? SSHCommand(host: host, user: user)) != nil
    }

    /// For display in setup help only. The user must compare the host
    /// fingerprint independently before accepting a new key in Terminal.
    public static func setupCommand(host: String, user: String) -> String? {
        // Require the same bare, shell-safe address and account used by SSH.
        guard acceptsAccount(host: host, user: user) else { return nil }
        return "ssh -F /dev/null -o StrictHostKeyChecking=ask -o PreferredAuthentications=publickey -l \(user) -- \(host) true"
    }

    init(board: any MacClipboard, now: @escaping () -> ContinuousClock.Instant = { .now },
         factory: @escaping Factory) {
        self.board = board
        self.now = now
        self.factory = factory
    }

    deinit {
        pending?.cancel()
        channel?.close()
    }

    public func connect(host: String, user: String, allowFirstUse: Bool = true) {
        disconnect()
        enabled = true
        busy = true
        status = "Connecting over SSH…"
        let session = self.session
        do {
            let channel = try factory(host, user, allowFirstUse) { [weak self] failure in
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
                    self.confirmation = nil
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
        confirmation = nil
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
        confirmation = nil
        generation += 1
        guard ready, busy else { return }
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

    /// Call once per fresh, non-repeating ⌘V when typed paste is
    /// enabled. Never call this as a retry of an SSH clipboard operation.
    /// The returned HUD message is independent of the SSH connection status.
    public func pasteViaSunshine(send: @escaping @MainActor (String) -> Bool) -> String {
        // A pending SSH hello is safe. While ready, SSH owns all transfers,
        // including any unacknowledged paste or cancelled request being drained.
        guard !ready else { return "Use the shared clipboard to paste." }
        guard !sendingText else { return "Paste already in progress." }
        sendingText = true
        defer { sendingText = false }

        let previous = confirmation
        confirmation = nil
        let generation = self.generation
        let count = board.changeCount
        do {
            // Reread on every gesture. Only the change count and expiry
            // survive a confirmation prompt, never the clipboard string.
            let text = try board.readNow(ifUnchanged: count)
            try ClipboardProtocol.validate(text)
            // Match the physical US key map in DaylightDesktop. Validate
            // the entire string, including any suffix after a Return or Tab,
            // before asking for confirmation or allowing even one key-down.
            guard text.utf8.count <= 1024 else {
                return "Typed paste is limited to 1,024 bytes. Use SSH for up to 32 KiB."
            }
            var needsConfirmation = false
            for byte in text.utf8 {
                switch byte {
                case 9, 10, 13: needsConfirmation = true
                case 32...126: break
                default: return "Typed paste requires printable US ASCII. Use SSH for other plain text."
                }
            }
            guard board.changeCount == count else { throw ClipboardFailure.changed }
            guard generation == self.generation, !ready else { return "Paste cancelled." }
            let instant = now()
            if needsConfirmation {
                guard let previous, previous.count == count, instant < previous.deadline else {
                    confirmation = (count, instant + .seconds(4))
                    return "Line breaks or tabs can run commands. Press ⌘V again within 4 seconds to send."
                }
            } else if let previous, previous.count != count, instant < previous.deadline {
                // A second press must never approve unrelated replacement text.
                throw ClipboardFailure.changed
            }
            // The desktop maps CRLF to one Return and balances key releases.
            return send(text) ? "Text queued for Linux" : "Couldn’t queue text. Check desktop focus and input."
        } catch ClipboardFailure.too_large {
            return "Select less text. SSH supports up to 32 KiB and typed paste up to 1,024 bytes."
        } catch ClipboardFailure.invalid {
            return "Remove NUL characters before pasting text, even over SSH."
        } catch {
            return (error as? ClipboardFailure ?? .pasteboard).message
        }
    }

    private func transfer(_ op: ClipboardOperation, send: (@MainActor (Bool) -> Bool)?) {
        confirmation = nil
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
                if failure.endsSession { self.fail(failure) }
                else { self.status = failure.message }
            }
        }
    }
}
