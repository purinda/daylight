import AppKit
import Carbon.HIToolbox
import CMoonlight

enum RemoteEvent: Equatable {
    case key(RemoteKey, down: Bool, modifiers: CChar)
    case move(PointerPosition)
    case button(Int32, down: Bool)
    case vertical(Int16)
    case horizontal(Int16)

    @MainActor
    func send() -> Bool {
        switch self {
        case let .key(key, down, modifiers):
            // The high bit marks a normalized Win32 key in the GameStream protocol.
            return LiSendKeyboardEvent(key.vk | Int16.min, CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP),
                                       modifiers | (key.extended ? CChar(MODIFIER_EXTENDED) : 0)) == 0
        case let .move(p):
            return LiSendMousePositionEvent(p.x, p.y, p.width, p.height) == 0
        case let .button(button, down):
            return LiSendMouseButtonEvent(CChar(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), button) == 0
        case let .vertical(units):
            return LiSendHighResScrollEvent(units) == 0
        case let .horizontal(units):
            return LiSendHighResHScrollEvent(units) == 0
        }
    }
}

@MainActor
final class RemoteInput {
    enum Route { case local, remote, release }

    private enum ClipboardDecision { case idle, deciding, handled }
    private var clipboardDecision = ClipboardDecision.idle
    private var consumedShortcuts: Set<Int> = []
    private var textSession: UInt64?
    private var textCaptured = false
    private(set) var pasteTask: Task<Void, Never>?
    var onClipboardTextInterrupted: (() -> Void)?
    private var pendingKeyUp: RemoteEvent?
    private(set) var releaseTask: Task<Void, Never>?
    private let enqueue: @MainActor (RemoteEvent) -> Bool
    private var bindings: [Int: [RemoteKey]] = [:]
    private var keys: [RemoteKey] = []
    private var buttons: Set<Int32> = []
    private var scrollRemainder = CGPoint.zero
    private var allowMomentum = false

    init(send: @escaping @MainActor (RemoteEvent) -> Bool = { $0.send() }) {
        enqueue = send
    }

    @discardableResult
    private func send(_ event: RemoteEvent) -> Bool { enqueue(event) }

    func beginCapture(session: UInt64 = DLCurrentTextSession()) {
        // Each view belongs to one connection attempt, even across focus changes.
        cancelPaste(notify: false)
        if textSession == nil, session != 0 { textSession = session }
        textCaptured = textSession == session
    }

    func keyboard(_ event: NSEvent, terminal: Bool, macHost: Bool = false,
                  onClipboardShortcut: ((Bool) -> Bool)? = nil) -> Route {
        let code = Int(event.keyCode)
        let flags = event.modifierFlags
        switch event.type {
        case .flagsChanged:
            // Releasing the Command used for ⌘V must let the paste finish.
            if (code != kVK_Command && code != kVK_RightCommand) || flags.contains(.command) {
                cancelPaste()
            }
            guard finishKeyUp() else { return .local }
            if code == kVK_Command || code == kVK_RightCommand {
                // AppKit may suppress key-up while Command is held.
                if !flags.contains(.command) {
                    for (key, chord) in bindings where chord.count > 1 { release(key) }
                }
            } else if code == kVK_CapsLock {
                press(code, [RemoteKey(0x14)])
                release(code)
            } else if let modifier = RemoteKey.modifiers[code] {
                let mask = UInt(modifier.mask)
                let down = flags.contains(modifier.flag) &&
                    (flags.rawValue & mask != 0 || bindings[code] == nil)
                if !down {
                    release(code)
                } else if !flags.contains(.command) {
                    press(code, [modifier.key])
                }
            }
            return .local // Let AppKit update its own modifier state too.
        case .keyUp:
            if consumedShortcuts.remove(code) != nil { return .remote }
            guard bindings[code] != nil else { return .local }
            release(code)
            return .remote
        case .keyDown:
            if event.isARepeat, consumedShortcuts.contains(code) { return .remote }
            cancelPaste()
            if code == kVK_Escape, flags.contains([.control, .option]), !flags.contains(.command) {
                return .release
            }
            // AppKit can omit a Command key equivalent's key-up. A fresh
            // physical down always starts a new gesture.
            if !event.isARepeat, clipboardDecision == .idle { consumedShortcuts.remove(code) }
            guard let chord = RemoteKey.chord(code, flags: flags, terminal: terminal, macHost: macHost) else { return .local }
            guard finishKeyUp() else { return .remote }
            // Sunshine handles repeat. Don't resurrect a key held through a focus change.
            guard !event.isARepeat, bindings[code] == nil else { return .remote }
            if !macHost, (code == kVK_ANSI_C || code == kVK_ANSI_V),
               flags.intersection(.deviceIndependentFlagsMask) == .command {
                guard clipboardDecision == .idle else { return .remote }
                if let onClipboardShortcut, interceptClipboard(code, using: onClipboardShortcut) {
                    return .remote
                }
            }
            press(code, chord)
            return .remote
        default:
            return .local
        }
    }

    private var modifiers: CChar { keys.reduce(0) { $0 | $1.modifier } }

    private func interceptClipboard(_ code: Int, using handler: (Bool) -> Bool) -> Bool {
        clipboardDecision = .deciding
        defer { clipboardDecision = .idle }
        consumedShortcuts.insert(code)
        if handler(code == kVK_ANSI_V) || clipboardDecision == .handled { return true }
        // Do not forward a down if a nested event already released it.
        return consumedShortcuts.remove(code) == nil
    }

    private func deliverClipboard(_ perform: () -> Bool) -> Bool {
        // Even a failed synchronous attempt consumes the gesture. Never also
        // send a native paste chord when a callback returns the queue result.
        let previous = clipboardDecision
        guard previous != .handled else { return false }
        clipboardDecision = .handled
        defer { if previous == .idle { clipboardDecision = .idle } }
        return perform()
    }

    func cancelPaste(notify: Bool = true) {
        guard let task = pasteTask else { return }
        pasteTask = nil
        task.cancel()
        if notify, textCaptured, textSession == DLCurrentTextSession() {
            onClipboardTextInterrupted?()
        }
    }

    func sendClipboardText(_ text: String, focused: @escaping @MainActor () -> Bool = { true }) -> Bool {
        deliverClipboard {
            guard textCaptured, let textSession, pasteTask == nil, pendingKeyUp == nil,
                  keys.isEmpty, bindings.isEmpty, buttons.isEmpty,
                  let strokes = PasteKey.sequence(text), let first = strokes.first,
                  focused(), typeKey(first, session: textSession) else { return false }
            guard strokes.count > 1 else { return true }

            // Moonlight queues at most 150 packets. Pace complete pairs on
            // the input actor and leave no key held across a suspension.
            pasteTask = Task { [weak self] in
                for stroke in strokes.dropFirst() {
                    do { try await Task.sleep(for: .milliseconds(2)) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    guard self.textCaptured, focused(), self.typeKey(stroke, session: textSession) else {
                        self.cancelPaste()
                        return
                    }
                }
                self?.pasteTask = nil
            }
            return true
        }
    }

    private func typeKey(_ stroke: PasteKey, session: UInt64) -> Bool {
        let up = RemoteEvent.key(stroke.key, down: false, modifiers: 0)
        var accepted = false
        _ = DLWithTextSession(session) {
            guard self.send(.key(stroke.key, down: true, modifiers: stroke.modifiers)) else { return }
            accepted = self.send(up)
            if !accepted { self.pendingKeyUp = up }
        }
        // A rejected release stops this paste. Only retry that release, even
        // after blur, and only for the original connection.
        if !finishKeyUp(), releaseTask == nil {
            releaseTask = Task { [weak self] in
                var delay = 2
                repeat {
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                    delay = min(delay * 2, 64)
                } while self?.finishKeyUp() == false
                self?.releaseTask = nil
            }
        }
        return accepted
    }

    private func finishKeyUp() -> Bool {
        guard let up = pendingKeyUp, let textSession else { return true }
        let active = DLWithTextSession(textSession) {
            if self.send(up) { self.pendingKeyUp = nil }
        }
        if !active { pendingKeyUp = nil }
        return pendingKeyUp == nil
    }

    func sendClipboardShortcut(paste: Bool, terminal: Bool) -> Bool {
        deliverClipboard {
            cancelPaste()
            return finishKeyUp() && sendChord(paste: paste, terminal: terminal)
        }
    }

    private func sendChord(paste: Bool, terminal: Bool) -> Bool {
        let code = paste ? kVK_ANSI_V : kVK_ANSI_C
        guard let chord = RemoteKey.chord(code, flags: .command, terminal: terminal),
              bindings[code] == nil else { return false }
        // A delayed acknowledgement may arrive while other keys are down.
        // Reuse a held Ctrl or required Shift, but never change the shortcut.
        let required = chord.reduce(CChar(0)) { $0 | $1.modifier }
        guard keys.allSatisfy({ $0.modifier & required != 0 }) else { return false }
        let pressed = press(code, chord.filter { $0.modifier & modifiers == 0 })
        let released = release(code)
        return pressed && released
    }

    @discardableResult
    private func press(_ code: Int, _ chord: [RemoteKey]) -> Bool {
        guard bindings[code] == nil else { return false }
        bindings[code] = chord
        for key in chord where !keys.contains(key) {
            keys.append(key)
            guard send(.key(key, down: true, modifiers: modifiers)) else {
                keys.removeAll { $0 == key }
                return false
            }
            guard bindings[code] != nil else { return false }
        }
        return true
    }

    @discardableResult
    private func release(_ code: Int) -> Bool {
        // Resolve on key-down only. A translated modifier may still be held
        // by another shortcut or by the corresponding physical key.
        guard let chord = bindings.removeValue(forKey: code) else { return false }
        var success = true
        for key in chord.reversed() where keys.contains(key) {
            guard !bindings.values.contains(where: { $0.contains(key) }) else { continue }
            keys.removeAll { $0 == key }
            let up = RemoteEvent.key(key, down: false, modifiers: modifiers)
            if !send(up) {
                // Retry only a rejected release, never a down. If the queue
                // remains full, retain the key for releaseAll() cleanup.
                success = false
                if !send(up) { keys.append(key) }
            }
        }
        return success
    }

    func pointer(_ event: NSEvent, at point: CGPoint, in viewport: Viewport) {
        switch event.type {
        case .mouseMoved:
            if let position = viewport.position(point) { send(.move(position)) }
        case .scrollWheel:
            guard let position = viewport.position(point) else { return }
            let momentum = !event.momentumPhase.isEmpty
            guard !momentum || allowMomentum else { return }
            send(.move(position))
            scroll(x: event.scrollingDeltaX, y: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas)
            allowMomentum = event.momentumPhase.isDisjoint(with: [.cancelled, .ended])
        default:
            let button: Int32
            switch event.type {
            case .leftMouseDown, .leftMouseDragged, .leftMouseUp: button = BUTTON_LEFT
            case .rightMouseDown, .rightMouseDragged, .rightMouseUp: button = BUTTON_RIGHT
            default:
                switch event.buttonNumber {
                case 2: button = BUTTON_MIDDLE
                case 3: button = BUTTON_X1
                case 4: button = BUTTON_X2
                default: return
                }
            }
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                cancelPaste()
                guard let position = viewport.position(point), buttons.insert(button).inserted else { return }
                send(.move(position))
                send(.button(button, down: true))
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                if buttons.contains(button), let position = viewport.position(point, dragging: true) {
                    send(.move(position))
                }
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                guard buttons.remove(button) != nil else { return }
                if let position = viewport.position(point, dragging: true) { send(.move(position)) }
                send(.button(button, down: false))
            default: break
            }
        }
    }

    func scroll(x: CGFloat, y: CGFloat, precise: Bool) {
        // AppKit already applied the user's scroll direction. Convert a 40-point
        // trackpad movement or one wheel detent to 120 units. Positive H is right.
        let scale: CGFloat = precise ? 3 : 120
        func units(_ delta: CGFloat, _ remainder: inout CGFloat) -> Int16 {
            guard delta.isFinite else { return 0 }
            let sum = min(32767, max(-32768, delta * scale + remainder))
            let result = Int16(sum)
            remainder = sum - CGFloat(result)
            return result
        }
        let vertical = units(y, &scrollRemainder.y)
        let horizontal = units(-x, &scrollRemainder.x)
        if vertical != 0 { send(.vertical(vertical)) }
        if horizontal != 0 { send(.horizontal(horizontal)) }
    }

    func releaseAll() {
        cancelPaste(notify: false)
        _ = finishKeyUp()
        textCaptured = false
        if clipboardDecision == .deciding { clipboardDecision = .handled }
        consumedShortcuts.removeAll()
        for button in buttons { send(.button(button, down: false)) }
        buttons.removeAll()
        bindings.removeAll()
        while let key = keys.popLast() { send(.key(key, down: false, modifiers: modifiers)) }
        scrollRemainder = .zero
        allowMomentum = false
    }
}
