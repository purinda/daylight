import AppKit
import Combine
import DaylightClipboard

struct HostFileTransfer: Identifiable {
    enum State: Equatable {
        case active, saved, sent, declined, cancelled
    }

    let id: FileTransferID
    let name: String
    let size: UInt64
    var download: SharedDownload?
    var state: State = .active
    var destination: SharingDestination?

    var displayName: String { download?.savedName ?? name }

    /// A receipt confirms the save, but older clients don't identify the
    /// folder. Don't infer the device from the certificate label.
    var sentDestinations: [SharingDestination] {
        guard state == .sent, id.direction == .outgoing else { return [] }
        if let destination { return [destination] }
        return [.iPhoneReceived, .iPadReceived, .macDownloads]
    }
}

/// Both roles use the negotiated permissions on one live sharing channel.
/// The model observes the channel even when its controls are hidden.
@MainActor
final class HostSharingModel: ObservableObject {
    enum Notice: Equatable {
        case textSent, textCopied, error(String)
    }

    @Published private(set) var permissions: SharingPermissions = []
    @Published private(set) var incoming: HostFileTransfer?
    @Published private(set) var outgoing: HostFileTransfer?
    @Published private(set) var notice: Notice?
    @Published private var preparing = false
    @Published private var picker: NSOpenPanel?

    private let privateBoard: SharingPasteboard?
    private var board: SharingPasteboard { privateBoard ?? SharingPasteboard(.general) }
    private let downloads: URL
    private var session: SharingSession?
    private let readers = NSHashTable<SharingSession>.weakObjects()
    private var clipboardTask: Task<Void, Never>?
    private var reservation: Task<Void, Never>?
    private var selection: Task<Void, Never>?

    init(board: SharingPasteboard? = nil, downloads: URL = .downloadsDirectory) {
        privateBoard = board
        self.downloads = downloads
    }

    func attach(_ session: SharingSession?) {
        guard self.session !== session else { return }
        detach()
        guard let session else { return }
        self.session = session
        permissions = session.permissions
        if permissions.contains(.sendText) { observeNewCopies(session) }

        // AsyncStream has one consumer. Cancelling a suspended iterator
        // would finish the stream and close the channel on its next event.
        // Drain it until the owner stops the session, without retaining either.
        guard !readers.contains(session) else { return }
        readers.add(session)
        Task { [weak self, weak session, events = session.events] in
            for await event in events {
                guard let self, let session, self.session === session else { continue }
                self.receive(event, from: session)
            }
            if let session, self?.session === session { self?.detach() }
        }
    }

    func detach() {
        clipboardTask?.cancel()
        clipboardTask = nil
        reservation?.cancel()
        reservation = nil
        selection?.cancel()
        selection = nil
        preparing = false
        let presented = picker
        picker = nil
        presented?.cancel(nil)
        if let incoming, incoming.state == .active { try? session?.cancel(incoming.id) }
        if let outgoing, outgoing.state == .active { try? session?.cancel(outgoing.id) }
        session = nil
        permissions = []
        incoming = nil
        outgoing = nil
        notice = nil
    }

    private func observeNewCopies(_ session: SharingSession) {
        // Observe the count at attach. Contents that predate permission
        // must never be sent, even if the first poll runs much later.
        let board = board
        let initial = board.changeCount
        clipboardTask = Task { [weak self, weak session] in
            var observed = initial
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
                guard let session, self?.session === session else { return }
                let count = board.changeCount
                guard count != observed else { continue }
                if board.isRemoteCopy {
                    observed = count
                    continue
                }
                do {
                    try await session.sendClipboard(from: board)
                    guard !Task.isCancelled, self?.session === session else { return }
                    if board.changeCount == count { self?.notice = .textSent }
                } catch SharingFailure.busy {
                    // Backpressure has not consumed this copy. Retry only
                    // while it is still the newest pasteboard change.
                    continue
                } catch {
                    guard !Task.isCancelled, self?.session === session else { return }
                    if board.changeCount == count, let message = SharingPasteboard.skipReason(error) {
                        self?.notice = .error(message)
                    }
                }
                observed = count
            }
        }
    }

    private func receive(_ event: SharingEvent, from session: SharingSession) {
        switch event {
        case .text(let delivery):
            guard permissions.contains(.receiveText) else { return }
            let board = board
            do {
                try session.applyClipboard(delivery, to: board, ifUnchanged: board.changeCount)
                notice = .textCopied
            } catch {
                // Newer deliveries supersede older ones on the wire.
                // Never retry a stale write against a fresh local copy.
                if !session.permissions.isEmpty { notice = .error("Clipboard update skipped.") }
            }
        case let .offered(id, name, size):
            guard permissions.contains(.receiveFiles) else { return }
            receiveFile(id: id, name: name, size: size, from: session)
        case .sent(let id):
            guard var file = outgoing, file.id == id else { return }
            file.destination = session.destination
            file.state = .sent
            outgoing = file
        case .received(let id):
            if incoming?.id == id { incoming?.state = .saved }
        case .declined(let id):
            if outgoing?.id == id { outgoing?.state = .declined }
        case .cancelled(let id):
            if outgoing?.id == id { outgoing?.state = .cancelled }
            if incoming?.id == id { incoming?.state = .cancelled }
        }
    }

    private func receiveFile(id: FileTransferID, name: String, size: UInt64, from session: SharingSession) {
        let download = SharedDownload(downloads: downloads, name: name)
        incoming = HostFileTransfer(id: id, name: name, size: size, download: download)
        notice = nil
        reservation = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await session.accept(id) { try SharedFileDestination(download: download, size: $0) }
            } catch {
                guard !Task.isCancelled, self?.session === session,
                      self?.incoming?.id == id, self?.incoming?.state == .active else { return }
                // Only report a decline if the sender was still offering.
                // Cancellation may have already won on the wire.
                do { try session.decline(id) }
                catch { try? session.cancel(id); return }
                self?.incoming?.state = .declined
                self?.notice = .error("Couldn’t save to Downloads/Daylight. Check folder access and available space.")
            }
        }
    }

    var canSendFile: Bool {
        permissions.contains(.sendFiles) && outgoing?.state != .active && !preparing && picker == nil
    }

    func chooseFile(presenting window: NSWindow? = nil) {
        guard canSendFile, let window = window ?? NSApp?.keyWindow, window.attachedSheet == nil else { return }
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = false
        chooser.canChooseFiles = true
        chooser.allowsMultipleSelection = false
        chooser.resolvesAliases = false
        chooser.prompt = "Send"
        picker = chooser
        chooser.beginSheetModal(for: window) { [weak self, weak chooser] response in
            guard let self, let chooser, self.picker === chooser else { return }
            self.picker = nil
            guard response == .OK, let url = chooser.url else { return }
            self.sendFile(url)
        }
    }

    /// The local file picker supplies the only outgoing path.
    func sendFile(_ url: URL) {
        guard canSendFile, let session else { return }
        notice = nil
        preparing = true
        selection = Task { [weak self] in
            defer {
                if !Task.isCancelled, self?.session === session { self?.preparing = false }
            }
            do {
                try Task.checkCancellation()
                let selected = try await session.prepareOffer(url)
                guard !Task.isCancelled, self?.session === session else { return }
                let id = try session.offer(selected)
                self?.outgoing = HostFileTransfer(id: id, name: selected.name, size: selected.size)
            } catch {
                guard !Task.isCancelled, self?.session === session else { return }
                let tooLarge = error as? SharedFileError == .tooLarge
                self?.notice = .error(tooLarge ? "Choose a file of 8 GB or less." :
                    "Couldn’t send this file. Choose a readable file and try again.")
            }
        }
    }

    func progress(for file: HostFileTransfer) -> Double {
        let bytes = session?.transferredBytes(for: file.id) ?? 0
        return Double(bytes) / Double(max(1, file.size))
    }

    func cancel(_ id: FileTransferID) {
        guard let session, incoming?.id == id || outgoing?.id == id else { return }
        // Completion or cancellation may have won the race. Only a terminal
        // event can report success or confirm a staged file was removed.
        try? session.cancel(id)
    }

    func dismissTransfer(_ id: FileTransferID) {
        if let incoming, incoming.id == id, incoming.state != .active { self.incoming = nil }
        if let outgoing, outgoing.id == id, outgoing.state != .active { self.outgoing = nil }
    }
}
