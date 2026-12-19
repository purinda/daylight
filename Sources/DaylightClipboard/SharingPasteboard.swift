import AppKit

/// An explicitly selected pasteboard. Tests use unique, isolated boards.
/// Keep the same sensitive-type exclusions as the existing Mac client.
@MainActor
package struct SharingPasteboard {
    typealias ReadString = @Sendable (NSPasteboard) throws -> String?
    private let board: NSPasteboard
    private let readString: ReadString

    package init(_ board: NSPasteboard) {
        self.init(board, readString: { $0.string(forType: .string) })
    }

    init(_ board: NSPasteboard, readString: @escaping ReadString) {
        self.board = board
        self.readString = readString
    }

    package var changeCount: Int { board.changeCount }

    // The same Mac can be a client and a host. Attach the origin to the item
    // itself, so every session can distinguish an incoming write from a new
    // local copy of identical text. Include no session or device identifiers.
    private static let remoteType = NSPasteboard.PasteboardType("app.daylight.remote-copy")
    package var isRemoteCopy: Bool { board.types?.contains(Self.remoteType) == true }

    package static func skipReason(_ error: Error) -> String? {
        switch error as? ClipboardFailure {
        case .protected: "Protected text skipped."
        case .too_large: "Text over 32 KiB skipped."
        case .not_text, .invalid: "No shareable text."
        default: nil
        }
    }

    package func read() async throws -> (Int, String) {
        try Task.checkCancellation()
        let before = board.changeCount
        let name = board.name
        // The owner may have promised text that it still needs to produce.
        // Resolve the same named pasteboard on a worker so neither the main
        // actor nor the stream and file queues have to wait for that app.
        let text: String = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [readString] in
                continuation.resume(with: Result {
                    try Self.load(NSPasteboard(name: name), ifUnchanged: before, readString: readString)
                })
            }
        }
        try Task.checkCancellation()
        // A provider can add a protected representation without changing
        // owners. Recheck metadata after returning to the main actor.
        try SystemClipboard.checkTypes(board.types ?? [])
        guard board.changeCount == before else { throw ClipboardFailure.changed }
        return (before, text)
    }

    private nonisolated static func load(_ board: NSPasteboard, ifUnchanged count: Int,
                                        readString: ReadString) throws -> String {
        guard board.changeCount == count else { throw ClipboardFailure.changed }
        try SystemClipboard.checkTypes(board.types ?? [])
        guard board.changeCount == count, let text = try readString(board),
              board.changeCount == count else { throw ClipboardFailure.changed }
        try ClipboardProtocol.validate(text)
        return text
    }

    package func write(_ text: String, ifUnchanged expected: Int, fromRemote: Bool = false) throws -> Int {
        try ClipboardProtocol.validate(text)
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string), !fromRemote || item.setData(Data(), forType: Self.remoteType) else {
            throw ClipboardFailure.pasteboard
        }
        guard board.changeCount == expected else { throw ClipboardFailure.changed }
        let cleared = board.clearContents()
        guard board.changeCount == cleared else { throw ClipboardFailure.changed }
        guard board.writeObjects([item]) else { throw ClipboardFailure.pasteboard }
        return board.changeCount
    }
}
