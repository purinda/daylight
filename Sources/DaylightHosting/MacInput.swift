import AppKit
import Carbon.HIToolbox
import CDaylightHost
import CoreGraphics

/// One authenticated stream, one selected display and one private event
/// source. A permission or display change permanently ends this input grant.
final class MacInput: HostInputSink {
    private let source: CGEventSource
    private let display: CGRect
    private let frame: CGSize
    private let content: CGRect
    private let authorized: () -> Bool
    private let bounds: () -> CGRect?
    private let post: (CGEvent) -> Void
    private let gate: HostInputGate?
    private let layout: () -> KeyboardLayout?
    private let clickInterval: TimeInterval
    private var active = true
    private var keys = [CGKeyCode]()
    private var buttons = [Int64]()
    private var point: CGPoint
    private var lastMotion: ContinuousClock.Instant?
    private var cursorSampled = false
    private var inside = false
    private var scrollX: Int32 = 0
    private var scrollY: Int32 = 0
    private var lastClick: (button: Int64, point: CGPoint, time: TimeInterval, count: Int64)?

    convenience init?(displayID: CGDirectDisplayID, width: Int, height: Int, gate: HostInputGate? = nil) {
        let selected = SelectedKeyboardLayout()
        self.init(width: width, height: height, authorized: CGPreflightPostEventAccess,
                  bounds: {
                      guard CGDisplayIsActive(displayID) != 0 else { return nil }
                      return CGDisplayBounds(displayID)
                  }, clickInterval: NSEvent.doubleClickInterval, gate: gate, layout: { selected.current },
                  post: { $0.post(tap: .cghidEventTap) })
    }

    init?(width: Int, height: Int, authorized: @escaping () -> Bool, bounds: @escaping () -> CGRect?,
          clickInterval: TimeInterval = 0.5, gate: HostInputGate? = nil,
          layout: @escaping () -> KeyboardLayout? = { nil }, post: @escaping (CGEvent) -> Void) {
        guard width > 1, height > 1, authorized(), let display = bounds(),
              !display.isInfinite, display.size.width >= 2, display.size.height >= 2,
              [display.minX, display.minY, display.maxX, display.maxY].allSatisfy(\.isFinite),
              let source = CGEventSource(stateID: .privateState) else { return nil }
        self.source = source
        self.display = display
        self.authorized = authorized
        self.bounds = bounds
        self.gate = gate
        self.layout = layout
        self.post = { event in
            event.setIntegerValueField(.eventSourceUserData, value: HostInputGate.marker)
            post(event)
        }
        self.clickInterval = clickInterval
        self.point = CGPoint(x: display.midX, y: display.midY)
        frame = CGSize(width: width, height: height)
        content = HostPointerPlace.content(of: display.size, in: frame)
        guard content.width >= 2, content.height >= 2 else { return nil }
    }

    deinit { releaseAll() }

    var isAuthorized: Bool {
        guard active && authorized() && bounds() == display else { return false }
        // The media clock checks even if the remote user is holding a key.
        if gate?.paused == true { releaseHeld() }
        return true
    }

    /// Only used when drawing the cursor separately. Match the first
    /// relative move to the visible pointer, then follow physical mouse
    /// moves as well. WindowServer applies a posted event asynchronously,
    /// so don't pair an acknowledgement with a stale sample of its origin.
    func reconcileCursor(_ observed: CGPoint?, at now: ContinuousClock.Instant) -> CGPoint? {
        if let lastMotion, observed != point, now - lastMotion < .milliseconds(32), gate?.paused != true {
            return point
        }
        lastMotion = nil
        guard let observed, display.contains(observed) else {
            inside = false
            cursorSampled = false
            return observed
        }
        if !cursorSampled || point != observed {
            cursorSampled = true
            point = observed
            inside = true
        }
        return point
    }

    func handle(_ event: DLInput) {
        guard isAuthorized else { return releaseAll() }
        guard gate?.paused != true else { return }
        switch Int32(event.kind) {
        case DL_INPUT_KEY_DOWN, DL_INPUT_KEY_UP:
            guard let key = Self.keyCode(event.code, extended: event.modifiers & 16 != 0) else { return }
            keyEvent(key, down: event.kind == DL_INPUT_KEY_DOWN, modifiers: event.modifiers)
        case DL_INPUT_ABSOLUTE:
            absolute(event)
        case DL_INPUT_RELATIVE:
            inside = true
            move(to: CGPoint(x: point.x + CGFloat(event.x), y: point.y + CGFloat(event.y)))
        case DL_INPUT_BUTTON_DOWN, DL_INPUT_BUTTON_UP:
            guard let number = Self.mouseButtons[event.code] else { return }
            buttonEvent(number, down: event.kind == DL_INPUT_BUTTON_DOWN)
        case DL_INPUT_VERTICAL:
            scroll(dx: 0, dy: Int32(event.y))
        case DL_INPUT_HORIZONTAL:
            scroll(dx: -Int32(event.x), dy: 0)
        default: break
        }
    }

    /// A phone sends characters, not key positions, so the Mac finds the keys
    /// in its own layout. With a modifier held, each character stands for the
    /// key that types it, as in Command-C.
    func type(_ text: String) {
        guard isAuthorized else { return releaseAll() }
        guard gate?.paused != true else { return }
        let layout = layout()
        let held = heldFlags
        for character in text {
            if held.isEmpty {
                insert(character, key: layout?.key(typing: character))
            } else if let key = layout?.shortcutKey(for: character, command: held.contains(.maskCommand)),
                      !keys.contains(key.code) {
                let shift: UInt8 = key.shift ? 1 : 0
                keyEvent(key.code, down: true, modifiers: shift)
                keyEvent(key.code, down: false, modifiers: shift)
            }
        }
    }

    /// The event carries the character itself, so it arrives even if no key
    /// types it. Where one does, apps that read key codes see the right key.
    private func insert(_ character: Character, key: KeyboardLayout.Key?) {
        let units = Array(String(character).utf16)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key?.code ?? 0, keyDown: down)
            else { return }
            event.flags = key?.shift == true ? .maskShift : []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            post(event)
        }
    }

    func releaseAll() {
        guard active else { return }
        active = false
        releaseHeld()
    }

    private func releaseHeld() {
        inside = false
        lastClick = nil
        scrollX = 0
        scrollY = 0
        // Never ask for access or try to post after macOS has revoked it.
        guard authorized() else {
            keys.removeAll()
            buttons.removeAll()
            return
        }
        while let number = buttons.last { buttonEvent(number, down: false) }
        while let key = keys.last { keyEvent(key, down: false, modifiers: 0) }
    }

    private var heldFlags: CGEventFlags {
        keys.reduce(into: CGEventFlags()) { $0.formUnion(Self.modifiers[Int($1)] ?? []) }
    }

    private func keyEvent(_ key: CGKeyCode, down: Bool, modifiers: UInt8) {
        if down {
            guard !keys.contains(key) else { return }
            keys.append(key)
        } else {
            guard let index = keys.firstIndex(of: key) else { return }
            keys.remove(at: index)
        }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return }
        var flags: CGEventFlags = []
        if modifiers & 1 != 0 { flags.insert(.maskShift) }
        if modifiers & 2 != 0 { flags.insert(.maskControl) }
        if modifiers & 4 != 0 { flags.insert(.maskAlternate) }
        if modifiers & 8 != 0 { flags.insert(.maskCommand) }
        if !down, let own = Self.modifiers[Int(key)] { flags.subtract(own) }
        event.flags = flags.union(heldFlags)
        post(event)
    }

    private func absolute(_ event: DLInput) {
        guard event.max_x > 0, event.max_y > 0,
              (0...event.max_x).contains(event.x), (0...event.max_y).contains(event.y) else {
            inside = false
            return
        }
        // All spaces use a top-left origin. GameStream sends inclusive maxima.
        let x = CGFloat(event.x) * (frame.width - 1) / CGFloat(event.max_x) - content.minX
        let y = CGFloat(event.y) * (frame.height - 1) / CGFloat(event.max_y) - content.minY
        inside = x >= -0.5 && y >= -0.5 && x < content.width - 0.5 && y < content.height - 0.5
        guard inside || !buttons.isEmpty else { return }
        move(to: CGPoint(x: display.minX + x * (display.width - 1) / (content.width - 1),
                         y: display.minY + y * (display.height - 1) / (content.height - 1)))
    }

    private func move(to location: CGPoint) {
        let last = point
        point = CGPoint(x: max(display.minX, min(display.maxX - 1, location.x.rounded())),
                        y: max(display.minY, min(display.maxY - 1, location.y.rounded())))
        let type: CGEventType
        switch buttons.first {
        case 0: type = .leftMouseDragged
        case 1: type = .rightMouseDragged
        case nil: type = .mouseMoved
        default: type = .otherMouseDragged
        }
        guard let event = mouse(type, number: buttons.first ?? 0) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x - last.x))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y - last.y))
        post(event)
        lastMotion = .now
    }

    private func mouse(_ type: CGEventType, number: Int64) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: number == 0 ? .left : number == 1 ? .right : .center) else { return nil }
        // Core Graphics also supports auxiliary buttons beyond its three named values.
        event.setIntegerValueField(.mouseEventButtonNumber, value: number)
        event.flags = heldFlags
        return event
    }

    private func buttonEvent(_ number: Int64, down: Bool) {
        if down {
            guard inside, !buttons.contains(number) else { return }
            buttons.append(number)
            let now = ProcessInfo.processInfo.systemUptime
            var count: Int64 = 1
            if let last = lastClick, last.button == number,
               now - last.time <= clickInterval, abs(last.point.x - point.x) <= 4, abs(last.point.y - point.y) <= 4 {
                count = last.count + 1
            }
            lastClick = (number, point, now, count)
        } else {
            guard let index = buttons.firstIndex(of: number) else { return }
            buttons.remove(at: index)
        }
        let type: CGEventType
        switch number {
        case 0: type = down ? .leftMouseDown : .leftMouseUp
        case 1: type = down ? .rightMouseDown : .rightMouseUp
        default: type = down ? .otherMouseDown : .otherMouseUp
        }
        guard let event = mouse(type, number: number) else { return }
        let clicks = lastClick?.button == number ? lastClick?.count ?? 1 : 1
        event.setIntegerValueField(.mouseEventClickState, value: clicks)
        post(event)
    }

    private func scroll(dx: Int32, dy: Int32) {
        guard inside else { return }
        // The client uses 120 units per wheel tick or 3 per precise point.
        // A partial trackpad point must never turn a wheel tick into a
        // 40-point jump, even when switching axes or devices.
        let line = dx.isMultiple(of: 120) && dy.isMultiple(of: 120)
        let x, y: Int32
        if line {
            x = dx / 120
            y = dy / 120
        } else {
            scrollX += dx
            scrollY += dy
            x = scrollX / 3
            y = scrollY / 3
            scrollX %= 3
            scrollY %= 3
        }
        guard x != 0 || y != 0,
              let event = CGEvent(scrollWheelEvent2Source: source, units: line ? .line : .pixel, wheelCount: 2,
                                  wheel1: y, wheel2: x, wheel3: 0) else { return }
        event.location = point
        event.flags = heldFlags
        post(event)
    }

    private static let mouseButtons: [UInt8: Int64] = [1: 0, 2: 2, 3: 1, 4: 3, 5: 4]

    private static let modifiers: [Int: CGEventFlags] = [
        kVK_Shift: .maskShift, kVK_RightShift: .maskShift,
        kVK_Control: .maskControl, kVK_RightControl: .maskControl,
        kVK_Option: .maskAlternate, kVK_RightOption: .maskAlternate,
        kVK_Command: .maskCommand, kVK_RightCommand: .maskCommand
    ]

    /// Reverse the physical key positions encoded by DaylightDesktop.Keyboard.
    private static func keyCode(_ code: UInt8, extended: Bool) -> CGKeyCode? {
        if extended {
            switch code {
            case 0x0D: return CGKeyCode(kVK_ANSI_KeypadEnter)
            case 0x11: return CGKeyCode(kVK_RightControl)
            case 0x12: return CGKeyCode(kVK_RightOption)
            default: break
            }
        }
        return codes[code].map { CGKeyCode($0) }
    }

    private static let codes: [UInt8: Int] = [
        0x08: kVK_Delete, 0x09: kVK_Tab, 0x0D: kVK_Return,
        0x10: kVK_Shift, 0x11: kVK_Control, 0x12: kVK_Option, 0x14: kVK_CapsLock,
        0x1B: kVK_Escape, 0x20: kVK_Space, 0x21: kVK_PageUp, 0x22: kVK_PageDown,
        0x23: kVK_End, 0x24: kVK_Home, 0x25: kVK_LeftArrow, 0x26: kVK_UpArrow,
        0x27: kVK_RightArrow, 0x28: kVK_DownArrow, 0x2D: kVK_Help, 0x2E: kVK_ForwardDelete,
        0x30: kVK_ANSI_0, 0x31: kVK_ANSI_1, 0x32: kVK_ANSI_2, 0x33: kVK_ANSI_3, 0x34: kVK_ANSI_4,
        0x35: kVK_ANSI_5, 0x36: kVK_ANSI_6, 0x37: kVK_ANSI_7, 0x38: kVK_ANSI_8, 0x39: kVK_ANSI_9,
        0x41: kVK_ANSI_A, 0x42: kVK_ANSI_B, 0x43: kVK_ANSI_C, 0x44: kVK_ANSI_D, 0x45: kVK_ANSI_E,
        0x46: kVK_ANSI_F, 0x47: kVK_ANSI_G, 0x48: kVK_ANSI_H, 0x49: kVK_ANSI_I, 0x4A: kVK_ANSI_J,
        0x4B: kVK_ANSI_K, 0x4C: kVK_ANSI_L, 0x4D: kVK_ANSI_M, 0x4E: kVK_ANSI_N, 0x4F: kVK_ANSI_O,
        0x50: kVK_ANSI_P, 0x51: kVK_ANSI_Q, 0x52: kVK_ANSI_R, 0x53: kVK_ANSI_S, 0x54: kVK_ANSI_T,
        0x55: kVK_ANSI_U, 0x56: kVK_ANSI_V, 0x57: kVK_ANSI_W, 0x58: kVK_ANSI_X, 0x59: kVK_ANSI_Y, 0x5A: kVK_ANSI_Z,
        0x5B: kVK_Command, 0x5C: kVK_RightCommand,
        0x60: kVK_ANSI_Keypad0, 0x61: kVK_ANSI_Keypad1, 0x62: kVK_ANSI_Keypad2, 0x63: kVK_ANSI_Keypad3,
        0x64: kVK_ANSI_Keypad4, 0x65: kVK_ANSI_Keypad5, 0x66: kVK_ANSI_Keypad6, 0x67: kVK_ANSI_Keypad7,
        0x68: kVK_ANSI_Keypad8, 0x69: kVK_ANSI_Keypad9, 0x6A: kVK_ANSI_KeypadMultiply, 0x6B: kVK_ANSI_KeypadPlus,
        0x6D: kVK_ANSI_KeypadMinus, 0x6E: kVK_ANSI_KeypadDecimal, 0x6F: kVK_ANSI_KeypadDivide,
        0x70: kVK_F1, 0x71: kVK_F2, 0x72: kVK_F3, 0x73: kVK_F4, 0x74: kVK_F5,
        0x75: kVK_F6, 0x76: kVK_F7, 0x77: kVK_F8, 0x78: kVK_F9, 0x79: kVK_F10,
        0x7A: kVK_F11, 0x7B: kVK_F12, 0x7C: kVK_F13, 0x7D: kVK_F14, 0x7E: kVK_F15,
        0x7F: kVK_F16, 0x80: kVK_F17, 0x81: kVK_F18, 0x82: kVK_F19, 0x83: kVK_F20,
        0x90: kVK_ANSI_KeypadClear, 0xA0: kVK_Shift, 0xA1: kVK_RightShift,
        0xA2: kVK_Control, 0xA3: kVK_RightControl, 0xA4: kVK_Option, 0xA5: kVK_RightOption,
        0xBA: kVK_ANSI_Semicolon, 0xBB: kVK_ANSI_Equal, 0xBC: kVK_ANSI_Comma, 0xBD: kVK_ANSI_Minus,
        0xBE: kVK_ANSI_Period, 0xBF: kVK_ANSI_Slash, 0xC0: kVK_ANSI_Grave, 0xDB: kVK_ANSI_LeftBracket,
        0xDC: kVK_ANSI_Backslash, 0xDD: kVK_ANSI_RightBracket, 0xDE: kVK_ANSI_Quote, 0xE2: kVK_ISO_Section
    ]
}
