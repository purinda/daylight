import CoreGraphics
import Foundation
import os

/// The screens the operator saw at Start Hosting. A newly attached or
/// re-attached display needs a new hosting run. Numbers are local to this
/// run, never WindowServer identifiers supplied by a remote client.
final class HostDisplays: Sendable {
    struct Entry: Equatable, Sendable {
        let token: UInt8
        let display: HostDisplayChoice
    }

    private struct State {
        var entries: [Entry]
        var first: Entry
        var active: Entry
    }
    private let state: OSAllocatedUnfairLock<State>

    init(choices: [HostDisplayChoice], first: HostDisplayChoice) {
        var visible = Array(choices.prefix(10))
        if !visible.contains(where: { $0.id == first.id }) {
            if visible.count == 10 { visible.removeLast() }
            visible.append(first)
        }
        let entries = visible.enumerated().map { Entry(token: UInt8($0.offset + 1), display: $0.element) }
        let initial = entries.first { $0.display.id == first.id }!
        state = OSAllocatedUnfairLock(initialState: State(entries: entries, first: initial, active: initial))
    }

    var entries: [Entry] { state.withLock { $0.entries } }
    var active: Entry { state.withLock { $0.active } }
    var first: Entry { state.withLock { $0.first } }

    /// Never fall back to a different screen mid-stream. When an inactive
    /// starting display disappears, the one in use becomes the next default.
    func retain(_ connected: [HostDisplayChoice]) -> Bool {
        let ids = Set(connected.map(\.id))
        return state.withLock {
            $0.entries.removeAll { !ids.contains($0.display.id) }
            guard ids.contains($0.active.display.id) else { return false }
            if !ids.contains($0.first.display.id) { $0.first = $0.active }
            return true
        }
    }

    func activate(_ entry: Entry) -> Bool {
        state.withLock {
            guard $0.entries.contains(entry) else { return false }
            $0.active = entry
            return true
        }
    }

    /// Each new desktop uses the operator's initial display and that
    /// particular device's grants. No grant crosses a connection boundary.
    func desktop(_ open: @escaping @Sendable (CGDirectDisplayID) -> HostDesktop) -> HostDesktop {
        let start = state.withLock { state in
            state.active = state.first
            return state.first
        }
        var desktop = open(start.display.id)
        desktop.displays = HostDisplaySelection(screens: self, open: open)
        return desktop
    }
}

struct HostDisplaySelection: Sendable {
    let screens: HostDisplays
    let open: @Sendable (CGDirectDisplayID) -> HostDesktop
}
