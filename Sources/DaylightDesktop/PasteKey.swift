import CMoonlight

/// Physical keys on a US host layout. Sunshine applies a requested Shift on
/// key-down and releases it in the same operation (send_key_and_modifiers).
/// This avoids holding a synthetic Shift across packets or user input.
struct PasteKey {
    let key: RemoteKey
    let modifiers: CChar

    private static let layout: [UInt8: PasteKey] = {
        // Each row lists consecutive Win32 virtual keys and their shifted forms.
        let rows: [(Int16, String, String)] = [
            (0x41, "abcdefghijklmnopqrstuvwxyz", "ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
            (0x30, "0123456789", ")!@#$%^&*("),
            (0xBA, ";=,-./`", ":+<_>?~"),
            (0xDB, "[\\]'", "{|}\"")
        ]
        var keys: [UInt8: PasteKey] = [:]
        for (start, plain, shifted) in rows {
            for (offset, pair) in zip(plain.utf8, shifted.utf8).enumerated() {
                let key = RemoteKey(start + Int16(offset))
                keys[pair.0] = PasteKey(key: key, modifiers: 0)
                keys[pair.1] = PasteKey(key: key, modifiers: CChar(MODIFIER_SHIFT))
            }
        }
        keys[32] = PasteKey(key: RemoteKey(0x20), modifiers: 0)
        keys[9] = PasteKey(key: RemoteKey(0x09), modifiers: 0)
        keys[10] = PasteKey(key: RemoteKey(0x0D), modifiers: 0)
        keys[13] = keys[10]
        return keys
    }()

    /// Validate the entire gesture before pressing anything. The clipboard
    /// owner confirms line breaks and tabs before passing them to the view.
    static func sequence(_ text: String) -> [PasteKey]? {
        guard !text.isEmpty, text.utf8.count <= 1024 else { return nil }
        var keys: [PasteKey] = []
        var afterCR = false
        for byte in text.utf8 {
            guard let key = layout[byte] else { return nil }
            if !(afterCR && byte == 10) { keys.append(key) }
            afterCR = byte == 13
        }
        return keys
    }
}
