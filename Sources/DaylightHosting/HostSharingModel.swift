import AppKit
import Combine
import DaylightClipboard

struct HostFileTransfer: Identifiable {
    enum State: Equatable {
        case active, saved, sent, declined, cancelled
        case chooseFolder(String)
    }

    let id: FileTransferID
    let name: String
    let size: UInt64
    var folder: URL?
    var state: State = .active
}

/// An approval belongs to one specific preview, even when the sender
/// offers the same file name or clipboard text more than once.
struct HostSharingPrompt: Identifiable {
    enum Request {
        case sendText(count: Int, text: String)
        case receiveText(count: Int, delivery: ClipboardDelivery)
        case sendFile
        case receiveFile(HostFileTransfer)
    }

    let id = UUID()
    let request: Request
}

@MainActor
final class HostSharingModel: ObservableObject {
    enum Notice: Equatable {
        case textSent, textCopied, error(String)
    }

    @Published private(set) var permissions: SharingPermissions = []
    @Published private(set) var prompt: HostSharingPrompt?
    @Published private(set) var incoming: HostFileTransfer?
    @Published private(set) var outgoing: HostFileTransfer?
    @Published private(set) var notice: Notice?
    @Published private(set) var usingClipboard = false

    private let privateBoard: SharingPasteboard?
    private var board: SharingPasteboard { privateBoard ?? SharingPasteboard(.general) }
    private var session: SharingSession?
    private let readers = NSHashTable<SharingSession>.weakObjects()
    private var pending: [HostSharingPrompt] = []
    private var clipboardTask: Task<Void, Never>?
    private var reservation: Task<Void, Never>?

    init(board: SharingPasteboard? = nil) {
        privateBoard = board
    }

    func attach(_ session: SharingSession?) {
        guard self.session !== session else { return }
        detach()
        guard let session else { return }
        self.session = session
        permissions = session.permissions

        // AsyncStream has one consumer. Cancelling a suspended iterator
        // would finish the stream and close the channel on its next event.
        // Drain it until the owner stops the session, without retaining either.
        guard !readers.contains(session) else { return }
        readers.add(session)
        Task { [weak self, weak session, events = session.events] in
            for await event in events {
                guard let self, let session, self.session === session else { continue }
                self.receive(event)
            }
            if let session, self?.session === session { self?.detach() }
        }
    }

    func detach() {
        session = nil
        clipboardTask?.cancel()
        clipboardTask = nil
        reservation?.cancel()
        reservation = nil
        usingClipboard = false
        permissions = []
        pending.removeAll()
        prompt = nil
        incoming = nil
        outgoing = nil
        notice = nil
    }

    private func enqueue(_ request: HostSharingPrompt.Request) {
        let next = HostSharingPrompt(request: request)
        if prompt == nil { prompt = next }
        else { pending.append(next) }
    }

    private func advance() {
        prompt = pending.isEmpty ? nil : pending.removeFirst()
    }

    private func receive(_ event: SharingEvent) {
        switch event {
        case .text(let delivery):
            guard permissions.contains(.receiveText) else { return }
            // Only the latest delivery can be applied. Never replace the
            // contents of a visible sheet underneath an approval click.
            pending.removeAll {
                if case .receiveText = $0.request { return true }
                return false
            }
            enqueue(.receiveText(count: board.changeCount, delivery: delivery))
        case let .offered(id, name, size):
            guard permissions.contains(.receiveFiles) else { return }
            enqueue(.receiveFile(HostFileTransfer(id: id, name: name, size: size)))
        case .sent(let id):
            if outgoing?.id == id { outgoing?.state = .sent }
        case .received(let id):
            if incoming?.id == id { incoming?.state = .saved }
        case .declined(let id):
            if outgoing?.id == id { outgoing?.state = .declined }
        case .cancelled(let id):
            if outgoing?.id == id { outgoing?.state = .cancelled }
            if incoming?.id == id { incoming?.state = .cancelled }
            pending.removeAll {
                if case .receiveFile(let file) = $0.request { return file.id == id }
                return false
            }
            if case .receiveFile(var file) = prompt?.request, file.id == id {
                file.state = .cancelled
                incoming = file
                advance()
            }
        }
    }

    func previewText() {
        guard let session, prompt == nil, !usingClipboard, permissions.contains(.sendText) else { return }
        notice = nil
        usingClipboard = true
        clipboardTask = Task { [weak self, board] in
            do {
                let (count, text) = try await board.read()
                guard !Task.isCancelled, self?.session === session else { return }
                self?.enqueue(.sendText(count: count, text: text))
            } catch {
                guard !Task.isCancelled else { return }
                self?.notice = .error("Copy up to 32 KB of plain text first. Protected text can’t be shared.")
            }
            self?.usingClipboard = false
        }
    }

    func chooseFile() {
        guard prompt == nil, permissions.contains(.sendFiles), outgoing?.state != .active else { return }
        notice = nil
        enqueue(.sendFile)
    }

    func prepareFile(_ url: URL, for request: HostSharingPrompt) async throws -> SharingSession.PreparedFile {
        guard let session, prompt?.id == request.id, case .sendFile = request.request else {
            throw SharingFailure.denied
        }
        return try await session.prepareOffer(url)
    }

    func dismiss(_ request: HostSharingPrompt) {
        guard let session, prompt?.id == request.id else { return }
        if case .receiveFile(let file) = request.request {
            do { try session.decline(file.id) }
            catch { try? session.cancel(file.id) }
            if incoming?.id == file.id { incoming = nil }
        }
        advance()
    }

    func approve(_ request: HostSharingPrompt, file: SharingSession.PreparedFile? = nil, folder: URL? = nil) {
        guard let session, prompt?.id == request.id else { return }
        notice = nil
        switch request.request {
        case let .receiveText(count, delivery):
            do {
                try session.applyClipboard(delivery, to: board, ifUnchanged: count)
                notice = .textCopied
            } catch {
                notice = .error("The clipboard or offer changed. Ask the other device to send the text again.")
            }
        case let .sendText(count, text):
            usingClipboard = true
            clipboardTask = Task { [weak self, board] in
                do {
                    try await session.sendClipboard(from: board, matching: (count, text))
                    guard !Task.isCancelled else { return }
                    self?.notice = .textSent
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.notice = .error("Couldn’t send that text. Check the clipboard and try again.")
                }
                self?.usingClipboard = false
            }
        case .sendFile:
            guard let file else { return }
            do {
                let id = try session.offer(file)
                outgoing = HostFileTransfer(id: id, name: file.name, size: file.size)
            } catch {
                notice = .error("Couldn’t offer the file. Choose it again to retry.")
            }
        case .receiveFile(var transfer):
            guard let folder, folder.isFileURL else { return }
            transfer.folder = folder
            transfer.state = .active
            incoming = transfer
            // Only the local choice supplies the directory. The protocol
            // validates a single leaf and the sink reserves without replacing.
            let target = folder.appending(component: transfer.name, directoryHint: .notDirectory)
            reservation = Task { [weak self, id = transfer.id] in
                do {
                    try await session.accept(id, at: target)
                } catch {
                    guard !Task.isCancelled, self?.incoming?.id == id, self?.incoming?.state == .active else { return }
                    let message = (error as? POSIXError)?.code == .EEXIST ?
                        "A file with this name already exists" : "Can’t save in this folder"
                    self?.incoming?.state = .chooseFolder(message)
                }
            }
        }
        advance()
    }

    func chooseFolder(for id: FileTransferID) {
        guard let incoming, incoming.id == id, case .chooseFolder = incoming.state, prompt == nil else { return }
        enqueue(.receiveFile(incoming))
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
        if let incoming, incoming.id == id, incoming.state != .active {
            if case .chooseFolder = incoming.state { return }
            self.incoming = nil
        }
        if outgoing?.id == id, outgoing?.state != .active { outgoing = nil }
    }
}
