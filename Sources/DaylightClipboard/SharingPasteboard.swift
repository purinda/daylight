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

    package func write(_ text: String, ifUnchanged expected: Int) throws -> Int {
        try ClipboardProtocol.validate(text)
        guard board.changeCount == expected else { throw ClipboardFailure.changed }
        let cleared = board.clearContents()
        guard board.changeCount == cleared, board.setString(text, forType: .string) else {
            throw ClipboardFailure.pasteboard
        }
        return board.changeCount
    }
}
