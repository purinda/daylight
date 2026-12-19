import AppKit

/// An explicitly selected pasteboard. Tests use unique, isolated boards.
/// Keep the same sensitive-type exclusions as the existing Mac client.
@MainActor
package struct SharingPasteboard {
    private let board: NSPasteboard

    package init(_ board: NSPasteboard) { self.board = board }
    package var changeCount: Int { board.changeCount }

    package func read() throws -> (Int, String) {
        let before = board.changeCount
        try SystemClipboard.checkTypes(board.types ?? [])
        guard board.changeCount == before, let text = board.string(forType: .string),
              board.changeCount == before else { throw ClipboardFailure.changed }
        try ClipboardProtocol.validate(text)
        return (before, text)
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
