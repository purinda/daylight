import AppKit
import ImageIO
import Observation

/// The preference follows a saved computer, but the picture belongs to a
/// single pairing. An address or a matching display name never grants access.
@MainActor @Observable
final class LastScreens {
    private let defaults: UserDefaults?
    private let cache: LastScreenCache?
    private var images: [UUID: NSImage] = [:]
    private var disabled: Set<UUID>
    private var pairings: [UUID: UUID] = [:]
    private var revisions: [UUID: UUID] = [:]
    private static let key = "disabledLastScreens"

    init(defaults: UserDefaults? = nil, cache: LastScreenCache? = nil) {
        self.defaults = defaults
        self.cache = cache
        disabled = Set((defaults?.stringArray(forKey: Self.key) ?? []).compactMap(UUID.init(uuidString:)))
    }

    func image(for id: UUID) -> NSImage? { images[id] }
    func enabled(for id: UUID) -> Bool { !disabled.contains(id) }

    func setEnabled(_ value: Bool, for id: UUID) async {
        guard value != enabled(for: id) else { return }
        if value { disabled.remove(id) } else { disabled.insert(id) }
        persist()
        if !value { await clear(id) }
    }

    func forget(_ id: UUID) async {
        pairings[id] = nil
        disabled.remove(id)
        persist()
        await clear(id)
    }

    private func persist() {
        defaults?.set(disabled.map(\.uuidString).sorted(), forKey: Self.key)
    }

    func clear(_ id: UUID) async {
        revisions[id] = nil
        images[id] = nil
        await cache?.remove(id)
    }

    /// Returns only computers whose sidebar artwork needs a local credentials check.
    func pending(_ ids: [UUID]) async -> [UUID] {
        guard let cache else { return [] }
        let saved = await cache.savedIDs()
        return ids.filter { saved.contains($0) && images[$0] == nil }
    }

    func restore(_ id: UUID, pairing: UUID?) async {
        if pairings[id] != pairing { images[id] = nil }
        pairings[id] = pairing
        guard let cache else { return }
        guard let pairing, enabled(for: id) else {
            await clear(id)
            return
        }
        guard images[id] == nil else { return }
        let revision = UUID()
        revisions[id] = revision
        let image = await cache.load(id, pairing: pairing)
        if revisions[id] == revision { images[id] = image.map(Self.preview) }
    }

    func canCapture(_ id: UUID) -> Bool {
        cache != nil && enabled(for: id) && pairings[id] != nil
    }

    func save(_ jpeg: Data, for id: UUID) async {
        guard let cache, let pairing = pairings[id], enabled(for: id) else { return }
        let revision = UUID()
        revisions[id] = revision
        if let image = await cache.save(jpeg, for: id, pairing: pairing), revisions[id] == revision {
            images[id] = Self.preview(image)
        }
    }

    private static func preview(_ image: CGImage) -> NSImage {
        NSImage(cgImage: image, size: .zero)
    }
}

/// Isolate all thumbnail I/O and decoding from the renderer and main thread.
/// A failed write or a session without a picture preserves the last good frame.
actor LastScreenCache {
    private struct Entry: Codable {
        let pairing: UUID
        let jpeg: Data
    }

    private let folder: URL
    private let limit = 2 * 1024 * 1024

    init(folder: URL = URL.cachesDirectory.appending(path: "Daylight/LastScreens")) {
        self.folder = folder
    }

    private func file(_ id: UUID) -> URL { folder.appending(path: id.uuidString) }

    func savedIDs() -> Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.compactMap(UUID.init(uuidString:)))
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }

    func save(_ jpeg: Data, for id: UUID, pairing: UUID) -> CGImage? {
        guard let image = decode(jpeg) else { return nil }
        do {
            var directory = folder
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try directory.setResourceValues(flags)
            let data = try PropertyListEncoder().encode(Entry(pairing: pairing, jpeg: jpeg))
            guard data.count <= limit else { return nil }
            try data.write(to: file(id), options: .atomic)
            return image
        } catch {
            return nil
        }
    }

    func load(_ id: UUID, pairing: UUID) -> CGImage? {
        let url = file(id)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= limit,
              let data = try? Data(contentsOf: url),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.pairing == pairing, let image = decode(entry.jpeg) else {
            remove(id)
            return nil
        }
        return image
    }

    private func decode(_ jpeg: Data) -> CGImage? {
        guard jpeg.count <= limit, jpeg.starts(with: [0xff, 0xd8]),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...960).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...960).contains(height)
        else { return nil }
        let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete ? image : nil
    }
}
