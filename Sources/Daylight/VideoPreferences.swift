import DaylightStream
import Foundation

/// The values for one connection. Resolve display pixels and network history
/// once so the request and the transport can't diverge during startup.
struct DesktopMode: Equatable, Sendable {
    static let frameRate = 60
    let width: Int
    let height: Int
    let bitrateKbps: Int
    let automaticPercent: Int?
    var fps: Int { Self.frameRate }

    var dimensions: String { "\(width) × \(height)" }
    var rate: String {
        let mbps = Double(bitrateKbps) / 1000
        return mbps.formatted(.number.precision(.fractionLength(0...3))) + " Mbps"
    }
}

struct VideoSettings: Codable, Equatable {
    static let manualRange = 5...150
    static let defaultSharpening = 25
    var resolution: VideoResolution = .fullHD
    var customWidth = 1920
    var customHeight = 1080
    var manualMbps: Int?
    var preferHEVC = true
    var sharpeningPercent = defaultSharpening

    var valid: Bool {
        (0...100).contains(sharpeningPercent)
            && (manualMbps.map(Self.manualRange.contains) ?? true)
            && VideoResolution.custom.resolved(displayPixels: .zero, customWidth: customWidth,
                                               customHeight: customHeight) != nil
    }
}

@MainActor
struct VideoPreferences {
    private struct Sample: Codable {
        let width: Int
        let height: Int
        let percent: Int
        let date: Date

        func fresh(at now: Date) -> Bool {
            (0..<(14 * 86_400)).contains(now.timeIntervalSince(date)) && (40...125).contains(percent)
        }
    }

    private struct Entry: Codable {
        var settings = VideoSettings()
        var history: [Sample] = []
    }

    private let defaults: UserDefaults?
    private static let key = "videoPreferences"
    private var entries: [String: Entry]

    init(_ defaults: UserDefaults?) {
        self.defaults = defaults
        entries = defaults?.data(forKey: Self.key).flatMap {
            try? PropertyListDecoder().decode([String: Entry].self, from: $0)
        }?.filter { $0.value.settings.valid } ?? [:]
    }

    subscript(_ computer: SavedComputer) -> VideoSettings {
        get { entries[computer.id.uuidString]?.settings ?? VideoSettings() }
        set {
            guard newValue.valid else { return }
            entries[computer.id.uuidString, default: Entry()].settings = newValue
            save()
        }
    }

    func mode(for computer: SavedComputer, displayPixels: CGSize,
              preview: VideoSettings? = nil, now: Date = Date()) -> DesktopMode? {
        let settings = preview ?? self[computer]
        guard settings.valid, let size = settings.resolution.resolved(
            displayPixels: displayPixels, customWidth: settings.customWidth, customHeight: settings.customHeight
        ) else { return nil }
        if let mbps = settings.manualMbps {
            return DesktopMode(width: size.width, height: size.height, bitrateKbps: mbps * 1000, automaticPercent: nil)
        }
        let percent = entries[computer.id.uuidString]?.history.first {
            $0.width == size.width && $0.height == size.height && $0.fresh(at: now)
        }?.percent ?? 100
        let kbps = AutomaticBitrate.recommendedKbps(width: size.width, height: size.height,
                                                   fps: DesktopMode.frameRate, adjustmentPercent: percent)
        return DesktopMode(width: size.width, height: size.height, bitrateKbps: kbps, automaticPercent: percent)
    }

    mutating func record(_ delta: Int, for computer: SavedComputer, mode: DesktopMode, now: Date = Date()) {
        guard let previous = mode.automaticPercent, delta != 0 else { return }
        let proposed = min(125, max(40, previous + min(125, max(-125, delta))))
        // Don't bank increases above the bitrate ceiling. Otherwise a later
        // reduction could leave a very large display at exactly the same rate.
        let rate = AutomaticBitrate.recommendedKbps(width: mode.width, height: mode.height,
                                                   fps: mode.fps, adjustmentPercent: proposed)
        let percent = rate == mode.bitrateKbps ? previous : proposed
        let sample = Sample(width: mode.width, height: mode.height, percent: percent, date: now)
        let key = computer.id.uuidString
        var history = entries[key]?.history ?? []
        history.removeAll { !$0.fresh(at: now) || ($0.width == mode.width && $0.height == mode.height) }
        // Bound the number of remembered custom sizes for each computer.
        entries[key, default: Entry()].history = [sample] + history.prefix(11)
        save()
    }

    mutating func remove(_ computer: SavedComputer) {
        entries.removeValue(forKey: computer.id.uuidString)
        save()
    }

    private func save() {
        if entries.isEmpty {
            defaults?.removeObject(forKey: Self.key)
        } else if let data = try? PropertyListEncoder().encode(entries) {
            defaults?.set(data, forKey: Self.key)
        }
    }
}
