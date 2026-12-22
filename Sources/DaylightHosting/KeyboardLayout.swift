import Carbon.HIToolbox
import Foundation
import os

/// Which keys type which characters on one keyboard layout.
struct KeyboardLayout: Sendable {
    struct Key: Equatable, Sendable {
        let code: CGKeyCode
        let shift: Bool
    }

    private let plain: [Character: Key]
    /// Some layouts change while Command is held. Russian types Latin letters.
    private let command: [Character: Key]

    init(data: Data, keyboardType: UInt32) {
        plain = Self.keys(data, keyboardType, modifiers: 0)
        command = Self.keys(data, keyboardType, modifiers: UInt32(cmdKey >> 8))
    }

    /// Nil if no single key types the character, alone or with Shift.
    func key(typing character: Character) -> Key? { plain[character] }

    /// A letter means its key whatever its case, since a phone's keyboard
    /// capitalizes by itself. Shift for a shortcut is held like any modifier.
    func shortcutKey(for character: Character, command held: Bool) -> Key? {
        let lowercase = String(character).lowercased()
        let wanted = lowercase.count == 1 ? Character(lowercase) : character
        return (held ? command[wanted] : nil) ?? plain[wanted]
    }

    private static let keypad = CGKeyCode(kVK_ANSI_KeypadDecimal)...CGKeyCode(kVK_ANSI_Keypad9)

    private static func keys(_ data: Data, _ keyboardType: UInt32, modifiers: UInt32) -> [Character: Key] {
        data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return [:] }
            var keys = [Character: Key]()
            // Prefer a key without Shift. The keypad types nothing of its own,
            // and shortcuts and apps can treat its digits differently.
            for shift in [false, true] {
                for code in CGKeyCode(0)..<128 where !keypad.contains(code) {
                    var dead: UInt32 = 0
                    var count = 0
                    var units = [UniChar](repeating: 0, count: 8)
                    let state = modifiers | (shift ? UInt32(shiftKey >> 8) : 0)
                    // A dead key types nothing yet, so it leaves no characters.
                    guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), state, keyboardType, 0,
                                         &dead, units.count, &count, &units) == noErr, count > 0 else { continue }
                    let text = String(decoding: units.prefix(count), as: UTF16.self)
                    guard text.count == 1, let character = text.first, keys[character] == nil,
                          !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
                    else { continue }
                    keys[character] = Key(code: code, shift: shift)
                }
            }
            return keys
        }
    }
}

/// Follows the layout the Mac's user selects. macOS answers only on the main
/// thread, while input arrives on the media queue.
final class SelectedKeyboardLayout: Sendable {
    private let layout = OSAllocatedUnfairLock<KeyboardLayout?>(initialState: nil)
    private let observer: OSAllocatedUnfairLock<NSObjectProtocol?>

    /// Nil only until the main thread has first answered.
    var current: KeyboardLayout? { layout.withLock { $0 } }

    init() {
        let layout = layout
        let changed = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        let token = DistributedNotificationCenter.default().addObserver(forName: changed, object: nil, queue: .main) { _ in
            Self.read(into: layout)
        }
        observer = OSAllocatedUnfairLock(uncheckedState: token)
        DispatchQueue.main.async { Self.read(into: layout) }
    }

    deinit {
        observer.withLockUnchecked { if let token = $0 { DistributedNotificationCenter.default().removeObserver(token) } }
    }

    private static func read(into layout: OSAllocatedUnfairLock<KeyboardLayout?>) {
        // An input method such as Pinyin has no layout of its own.
        let sources = [TISCopyCurrentKeyboardLayoutInputSource, TISCopyCurrentASCIICapableKeyboardLayoutInputSource]
        let selected = sources.lazy.compactMap { $0()?.takeRetainedValue() }.compactMap(KeyboardLayout.init(source:)).first
        layout.withLock { $0 = selected ?? $0 }
    }
}

extension KeyboardLayout {
    /// Call on the main thread, as Text Input Sources requires.
    init?(source: TISInputSource) {
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        self.init(data: data, keyboardType: UInt32(LMGetKbdType()))
    }
}
