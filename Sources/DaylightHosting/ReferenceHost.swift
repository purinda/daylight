#if DAYLIGHT_REFERENCE_STREAM
#if !DAYLIGHT_HOST_METRICS
#error("A reference stream requires DAYLIGHT_HOST_METRICS.")
#endif
import Foundation

/// One trace per admitted launch, including reconnects. The graphics are
/// shared with the loopback runner. The audio source only supplies zeroes.
struct ReferenceHost: Sendable {
    static let limit: DispatchTimeInterval = .seconds(165)
    private let reference = BenchmarkReference()
    private let preparation = BenchmarkDesktop.Preparation()
    private let output: URL?

    init(output: URL? = nil) { self.output = output }

    static func accepts(_ request: DirectLaunchRequest, hevcAvailable: Bool) -> Bool {
        hevcAvailable && request.hevc && request.width == 1920 && request.height == 1080
            && request.fps == 60 && request.startBitrateKbps == 5_000 && request.maximumBitrateKbps == 5_000
    }

    var desktop: HostDesktop {
        var result = HostDesktop { width, height, fps, _ in
            try BenchmarkDesktop(width: width, height: height, preparation: preparation,
                                 fps: fps, reference: reference)
        }
        result.reference = self
        return result
    }

    struct Start: Sendable {
        let startedMs = Int(Date().timeIntervalSince1970 * 1000)
        let clock = ContinuousClock.now
    }

    // Deliberately no connection addresses, account, device or session IDs,
    // event data, screenshots, audio or packet contents.
    struct Record: Encodable {
        let schema = 1
        let role = "host"
        let workload = "reference-v2"
        let width = 1920, height = 1080, fps = 60, maximumKbps = 5_000
        let codec = "HEVC"
        let path: String
        let startedMs: Int
        let durationMs: Double
        let referenceTicks: [Int]
        let pictures, heldBack, reports, keyframeRequests, sendErrors, bitrateKbps: Int
        let surfaceMS: DirectHostMetrics.Distribution?
        let summary: DirectHostMetrics.Summary?
    }

    func finish(start: Start, local: Bool, counters: DirectMediaSender.Statistics,
                measurements: DirectHostMetrics.Measurements?) throws {
        let elapsed = start.clock.duration(to: .now)
        let record = Record(path: local ? "lan" : "internet", startedMs: start.startedMs,
                            durationMs: elapsed / .milliseconds(1), referenceTicks: reference.ticks,
                            pictures: counters.pictures, heldBack: counters.skippedTicks,
                            reports: counters.reports, keyframeRequests: counters.keyframeRequests,
                            sendErrors: counters.sendErrors, bitrateKbps: counters.bitrateKbps,
                            surfaceMS: preparation.distribution,
                            summary: measurements?.summary(duration: elapsed / .seconds(1)))
        let destination: URL
        if let output {
            // Loopback tests never write to the user's cache.
            destination = output
        } else {
            let folder = URL.cachesDirectory.appending(component: "DaylightBenchmarks", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            destination = folder.appending(component: UUID().uuidString + ".json")
        }
        try JSONEncoder().encode(record).write(to: destination, options: .atomic)
    }
}
#endif
