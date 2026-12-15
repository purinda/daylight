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
    func send() {
        switch self {
        case let .key(key, down, modifiers):
            // The high bit marks a normalized Win32 key in the GameStream protocol.
            LiSendKeyboardEvent(key.vk | Int16.min, CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP),
                                modifiers | (key.extended ? CChar(MODIFIER_EXTENDED) : 0))
        case let .move(p):
            LiSendMousePositionEvent(p.x, p.y, p.width, p.height)
        case let .button(button, down):
            LiSendMouseButtonEvent(CChar(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), button)
        case let .vertical(units):
            LiSendHighResScrollEvent(units)
        case let .horizontal(units):
            LiSendHighResHScrollEvent(units)
        }
    }
}

@MainActor
final class RemoteInput {
    enum Route { case local, remote, release }

    private let send: @MainActor (RemoteEvent) -> Void
    private var bindings: [Int: [RemoteKey]] = [:]
    private var keys: [RemoteKey] = []
    private var buttons: Set<Int32> = []
    private var scrollRemainder = CGPoint.zero
    private var allowMomentum = false

    init(send: @escaping @MainActor (RemoteEvent) -> Void = { $0.send() }) {
        self.send = send
    }

    func keyboard(_ event: NSEvent, terminal: Bool) -> Route {
        let code = Int(event.keyCode)
        let flags = event.modifierFlags
        switch event.type {
        case .flagsChanged:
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
            guard bindings[code] != nil else { return .local }
            release(code)
            return .remote
        case .keyDown:
            if code == kVK_Escape, flags.contains([.control, .option]), !flags.contains(.command) {
                return .release
            }
            guard let chord = RemoteKey.chord(code, flags: flags, terminal: terminal) else { return .local }
            // Sunshine handles repeat. Don't resurrect a key held through a focus change.
            if !event.isARepeat { press(code, chord) }
            return .remote
        default:
            return .local
        }
    }

    private var modifiers: CChar { keys.reduce(0) { $0 | $1.modifier } }

    private func press(_ code: Int, _ chord: [RemoteKey]) {
        guard bindings[code] == nil else { return }
        bindings[code] = chord
        for key in chord where !keys.contains(key) {
            keys.append(key)
            send(.key(key, down: true, modifiers: modifiers))
        }
    }

    private func release(_ code: Int) {
        // Resolve on key-down only. A translated modifier may still be held
        // by another shortcut or by the corresponding physical key.
        guard let chord = bindings.removeValue(forKey: code) else { return }
        for key in chord.reversed() where !bindings.values.contains(where: { $0.contains(key) }) {
            keys.removeAll { $0 == key }
            send(.key(key, down: false, modifiers: modifiers))
        }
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
        for button in buttons { send(.button(button, down: false)) }
        buttons.removeAll()
        bindings.removeAll()
        while let key = keys.popLast() { send(.key(key, down: false, modifiers: modifiers)) }
        scrollRemainder = .zero
        allowMomentum = false
    }
}
