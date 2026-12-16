import CMoonlight

public enum AutomaticBitrate {
    // The core takes a total video budget in kbps, including error correction.
    private static let targets: [(pixels: Int, kbps: Int)] = [
        (0, 0),
        (1280 * 720, 10_000),
        (1920 * 1080, 20_000),
        (2560 * 1440, 40_000),
        (3840 * 2160, 80_000)
    ]

    /// Interpolate by pixel count at 60 fps, then apply the frame rate and
    /// saved network adjustment. A neutral adjustment is 100 percent.
    public static func recommendedKbps(
        width: Int, height: Int, fps: Int, adjustmentPercent: Int
    ) -> Int {
        let pixels = min(4096, max(2, width)) * min(4096, max(2, height))
        let upper = targets.firstIndex { $0.pixels >= pixels } ?? targets.count - 1
        let lower = targets[upper - 1]
        let higher = targets[upper]
        let fraction = Double(pixels - lower.pixels) / Double(higher.pixels - lower.pixels)
        let base = Double(lower.kbps) + fraction * Double(higher.kbps - lower.kbps)
        let rate = Double(min(240, max(1, fps))) / 60
        let adjustment = Double(min(125, max(40, adjustmentPercent))) / 100
        // Apply reductions to the actual budget even when an unusually large
        // display or high frame rate would put the nominal rate above the cap.
        let nominal = min(100_000, base * rate)
        let kbps = Int((nominal * adjustment / 100).rounded()) * 100
        return min(100_000, max(1_000, kbps))
    }
}

struct StreamTraffic {
    let videoBytes: UInt32
    let failedAudioBlocks: UInt32

    static func read() -> Self {
        var video = RTP_VIDEO_STATS()
        var audio = RTP_AUDIO_STATS()
        LiGetRTPVideoStats(&video)
        LiGetRTPAudioStats(&audio)
        // The pinned core updates video bytes, but not the video FEC loss
        // counters. Audio FEC failures can veto an increase, never cause a cut.
        return Self(videoBytes: video.byteCountReceived, failedAudioBlocks: audio.packetCountFecFailed)
    }
}

/// Owned by one session and updated under its lock. Statistics come from
/// normal video delivery, with no polling timer or extra network requests.
struct BitrateEvidence {
    private let bitrateKbps: Int
    private var poor = false
    private var baseline: (time: UInt64, traffic: StreamTraffic)?
    private var lastFrameUs: UInt64?
    private var frames = 0
    private var poorIntervals = 0
    private var healthyIntervals = 0
    private var confirmedLoss = false
    private(set) var adjustment = 0

    init(bitrateKbps: Int) {
        self.bitrateKbps = bitrateKbps
    }

    // The core starts at OKAY and only reports transitions, based on how
    // many frames it could assemble in three-second intervals.
    mutating func updateStatus(_ status: Int32) {
        guard status == CONN_STATUS_POOR || status == CONN_STATUS_OKAY else { return }
        guard poor != (status == CONN_STATUS_POOR) else { return }
        poor = status == CONN_STATUS_POOR
        resetInterval()
        if poor && adjustment > 0 { adjustment = 0 }
    }

    mutating func submitted(
        accepted: Bool, enqueuedUs: UInt64, nowUs: UInt64, traffic: () -> StreamTraffic
    ) {
        // A client IDR request or backed-up decode queue can also cause the
        // core to discard incomplete frames. Disregard that entire interval.
        guard accepted, enqueuedUs > 0, nowUs >= enqueuedUs, nowUs - enqueuedUs < 100_000 else {
            resetInterval()
            if adjustment > 0 { adjustment = 0 }
            return
        }
        if let lastFrameUs, nowUs < lastFrameUs || nowUs - lastFrameUs > 1_000_000 {
            resetInterval()
        }
        lastFrameUs = nowUs
        guard let baseline else {
            baseline = (nowUs, traffic())
            return
        }
        frames += 1
        let elapsed = nowUs - baseline.time
        guard elapsed >= 3_000_000 else { return }
        let current = traffic()
        self.baseline = (nowUs, current)
        // The core's atomic 32-bit byte counter wraps during long streams.
        let kbps = UInt64(current.videoBytes &- baseline.traffic.videoBytes) * 8_000 / elapsed
        // Require continuing traffic, but don't require a congested 4K link
        // to deliver a large fraction of its requested rate to prove loss.
        let active = frames >= 12 && kbps >= min(2_000, max(500, bitrateKbps / 4))
        let audioLoss = current.failedAudioBlocks != baseline.traffic.failedAudioBlocks
        if audioLoss && adjustment > 0 { adjustment = 0 }
        frames = 0
        if poor && active {
            poorIntervals += 1
            healthyIntervals = 0
            if poorIntervals >= 2 {
                confirmedLoss = true
                adjustment = -20
            }
        } else if !poor && active && kbps >= bitrateKbps / 2 && !audioLoss {
            poorIntervals = 0
            healthyIntervals += 1
            if healthyIntervals >= 10 {
                // A sustained recovery can cancel a cut. Only a subsequent
                // clean session should raise the budget after confirmed loss.
                adjustment = confirmedLoss ? 0 : 5
            }
        } else {
            poorIntervals = 0
            healthyIntervals = 0
        }
    }

    private mutating func resetInterval() {
        baseline = nil
        lastFrameUs = nil
        frames = 0
        poorIntervals = 0
        healthyIntervals = 0
    }
}
