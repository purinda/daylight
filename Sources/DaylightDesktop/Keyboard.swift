import AppKit
import Carbon.HIToolbox
import CMoonlight

/// Hardware positions on the Mac to Moonlight's US-layout Win32 virtual keys.
/// Apply the user's layout once on the host. Only supported Command chords
/// travel to a Mac, so system shortcuts still belong to the client.
struct RemoteKey: Equatable {
    let vk: Int16
    let extended: Bool

    init(_ vk: Int16, extended: Bool = false) {
        self.vk = vk
        self.extended = extended
    }

    var modifier: CChar {
        switch vk {
        case 0x5B: return CChar(MODIFIER_META)
        case 0xA0, 0xA1: return CChar(MODIFIER_SHIFT)
        case 0xA2, 0xA3: return CChar(MODIFIER_CTRL)
        case 0xA4, 0xA5: return CChar(MODIFIER_ALT)
        default: return 0
        }
    }

    static let shift = RemoteKey(0xA0)
    static let control = RemoteKey(0xA2)
    static let command = RemoteKey(0x5B, extended: true)

    private static let codes: [Int: Int16] = [
        kVK_ANSI_A: 0x41, kVK_ANSI_B: 0x42, kVK_ANSI_C: 0x43, kVK_ANSI_D: 0x44,
        kVK_ANSI_E: 0x45, kVK_ANSI_F: 0x46, kVK_ANSI_G: 0x47, kVK_ANSI_H: 0x48,
        kVK_ANSI_I: 0x49, kVK_ANSI_J: 0x4A, kVK_ANSI_K: 0x4B, kVK_ANSI_L: 0x4C,
        kVK_ANSI_M: 0x4D, kVK_ANSI_N: 0x4E, kVK_ANSI_O: 0x4F, kVK_ANSI_P: 0x50,
        kVK_ANSI_Q: 0x51, kVK_ANSI_R: 0x52, kVK_ANSI_S: 0x53, kVK_ANSI_T: 0x54,
        kVK_ANSI_U: 0x55, kVK_ANSI_V: 0x56, kVK_ANSI_W: 0x57, kVK_ANSI_X: 0x58,
        kVK_ANSI_Y: 0x59, kVK_ANSI_Z: 0x5A,
        kVK_ANSI_0: 0x30, kVK_ANSI_1: 0x31, kVK_ANSI_2: 0x32, kVK_ANSI_3: 0x33,
        kVK_ANSI_4: 0x34, kVK_ANSI_5: 0x35, kVK_ANSI_6: 0x36, kVK_ANSI_7: 0x37,
        kVK_ANSI_8: 0x38, kVK_ANSI_9: 0x39,
        kVK_ANSI_Semicolon: 0xBA, kVK_ANSI_Equal: 0xBB, kVK_ANSI_Comma: 0xBC,
        kVK_ANSI_Minus: 0xBD, kVK_ANSI_Period: 0xBE, kVK_ANSI_Slash: 0xBF,
        kVK_ANSI_Grave: 0xC0, kVK_ANSI_LeftBracket: 0xDB, kVK_ANSI_Backslash: 0xDC,
        kVK_ANSI_RightBracket: 0xDD, kVK_ANSI_Quote: 0xDE, kVK_ISO_Section: 0xE2,
        kVK_Delete: 0x08, kVK_Tab: 0x09, kVK_Return: 0x0D, kVK_Escape: 0x1B, kVK_Space: 0x20,
        kVK_PageUp: 0x21, kVK_PageDown: 0x22, kVK_End: 0x23, kVK_Home: 0x24,
        kVK_LeftArrow: 0x25, kVK_UpArrow: 0x26, kVK_RightArrow: 0x27, kVK_DownArrow: 0x28,
        kVK_Help: 0x2D, kVK_ForwardDelete: 0x2E,
        kVK_ANSI_Keypad0: 0x60, kVK_ANSI_Keypad1: 0x61, kVK_ANSI_Keypad2: 0x62,
        kVK_ANSI_Keypad3: 0x63, kVK_ANSI_Keypad4: 0x64, kVK_ANSI_Keypad5: 0x65,
        kVK_ANSI_Keypad6: 0x66, kVK_ANSI_Keypad7: 0x67, kVK_ANSI_Keypad8: 0x68,
        kVK_ANSI_Keypad9: 0x69, kVK_ANSI_KeypadMultiply: 0x6A, kVK_ANSI_KeypadPlus: 0x6B,
        kVK_ANSI_KeypadMinus: 0x6D, kVK_ANSI_KeypadDecimal: 0x6E, kVK_ANSI_KeypadDivide: 0x6F,
        kVK_ANSI_KeypadEnter: 0x0D, kVK_ANSI_KeypadClear: 0x90, kVK_ANSI_KeypadEquals: 0xBB,
        kVK_F1: 0x70, kVK_F2: 0x71, kVK_F3: 0x72, kVK_F4: 0x73, kVK_F5: 0x74,
        kVK_F6: 0x75, kVK_F7: 0x76, kVK_F8: 0x77, kVK_F9: 0x78, kVK_F10: 0x79,
        kVK_F11: 0x7A, kVK_F12: 0x7B, kVK_F13: 0x7C, kVK_F14: 0x7D, kVK_F15: 0x7E,
        kVK_F16: 0x7F, kVK_F17: 0x80, kVK_F18: 0x81, kVK_F19: 0x82, kVK_F20: 0x83
    ]

    static func chord(_ code: Int, flags: NSEvent.ModifierFlags, terminal: Bool, macHost: Bool = false) -> [RemoteKey]? {
        guard let vk = codes[code] else { return nil }
        // Spaces and Mission Control. Leave the system gesture alone even
        // when AppKit delivers the corresponding arrow event to the app.
        if (0x25...0x28).contains(vk),
           flags.intersection([.control, .option, .command, .shift]) == .control { return nil }
        let extended = (0x21...0x2E).contains(vk) || code == kVK_ANSI_KeypadEnter || vk == 0x6F
        let key = RemoteKey(vk, extended: extended)
        guard flags.contains(.command) else { return [key] }
        guard flags.isDisjoint(with: [.control, .option]) else { return nil }

        if terminal && !macHost {
            guard code == kVK_ANSI_C || code == kVK_ANSI_V else { return nil }
            return [.control, .shift, key]
        }
        let editor = [kVK_ANSI_C, kVK_ANSI_X, kVK_ANSI_V, kVK_ANSI_A, kVK_ANSI_Z,
                      kVK_ANSI_S, kVK_ANSI_F]
        guard editor.contains(code) else { return nil }
        let shortcut: RemoteKey = macHost ? .command : .control
        return flags.contains(.shift) ? [shortcut, .shift, key] : [shortcut, key]
    }

    static let modifiers: [Int: (key: RemoteKey, flag: NSEvent.ModifierFlags, mask: Int32)] = [
        kVK_Shift: (.shift, .shift, NX_DEVICELSHIFTKEYMASK),
        kVK_RightShift: (RemoteKey(0xA1), .shift, NX_DEVICERSHIFTKEYMASK),
        kVK_Control: (.control, .control, NX_DEVICELCTLKEYMASK),
        kVK_RightControl: (RemoteKey(0xA3, extended: true), .control, NX_DEVICERCTLKEYMASK),
        kVK_Option: (RemoteKey(0xA4), .option, NX_DEVICELALTKEYMASK),
        kVK_RightOption: (RemoteKey(0xA5, extended: true), .option, NX_DEVICERALTKEYMASK)
    ]
}
