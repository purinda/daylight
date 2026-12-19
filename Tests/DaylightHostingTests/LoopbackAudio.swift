import CMoonlight
import CoreMedia
import XCTest
import os
@testable import DaylightHosting
@testable import DaylightStream

/// Replace only the audio device on the real client connection. The core
/// allows one stream and its decode callback has no context argument.
enum LoopbackAudio {
    private struct State {
        // The decoder and samples are always accessed under the same lock.
        var decoder: OpaquePointer?
        var packetFrames = 0
        var pending = 0
        var blocks = 0
        var latest = [Int16](repeating: 0, count: 960)
    }

    private static let state = OSAllocatedUnfairLock(uncheckedState: State())
    static var isActive: Bool { state.withLock { $0.decoder != nil } }

    static func stream() -> StreamSession {
        var driver = StreamDriver()
        driver.start = { server, config, listener, video, _, context, flags, _, _ in
            var audio = AUDIO_RENDERER_CALLBACKS()
            LiInitializeAudioCallbacks(&audio)
            audio.`init` = { _, config, _, _ in
                LoopbackAudio.state.withLockUnchecked { current in
                    guard current.decoder == nil, let config, let decoder = DLPlaybackCreate(config) else { return -1 }
                    current.decoder = decoder
                    current.packetFrames = Int(config.pointee.samplesPerFrame)
                    return 0
                }
            }
            audio.start = {}
            audio.stop = {}
            audio.cleanup = {
                LoopbackAudio.state.withLock {
                    DLPlaybackDestroy($0.decoder)
                    $0 = State()
                }
            }
            audio.decodeAndPlaySample = { data, length in
                LoopbackAudio.state.withLockUnchecked { current in
                    guard let decoder = current.decoder else { return }
                    let bytes = data.map { UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self) }
                    DLPlaybackDecode(decoder, bytes, length)
                    current.pending += current.packetFrames
                    guard current.pending >= 480 else { return }
                    current.pending = 0
                    if DLPlaybackRead(decoder, &current.latest, 480) == 480 { current.blocks += 1 }
                }
            }
            return LiStartConnection(server, config, listener, video, &audio, context, flags, nil, 0)
        }
        return StreamSession(driver: driver)
    }

    static func checkStereo(_ capture: DisplayCapture) async throws {
        guard isActive else { return XCTFail("The memory-only audio decoder did not start") }
        // A 60 ms batch fills the capture adapter. Swap the two channels
        // between sample layouts so stale playback cannot pass the next check.
        let left = (0..<2880).map { 0.5 * sin(2 * Float.pi * Float($0) / 48) }
        let right = (0..<2880).map { 0.5 * sin(2 * Float.pi * Float($0) / 24) }
        for planar in [true, false] {
            let sample = try CaptureSamples.pcm(planar ? left : right, right: planar ? right : left, planar: planar)
            try await checkBlocks(feeding: { capture.receive(sample, type: .audio) }) { samples in
                for channel in 0...1 {
                    let low = (channel == 0) == planar
                    let wanted = StereoSignal.magnitude(samples, channel: channel, frequency: low ? 1000 : 2000)
                    let other = StereoSignal.magnitude(samples, channel: channel, frequency: low ? 2000 : 1000)
                    if wanted <= 5000 || wanted <= 5 * other { return false }
                }
                return true
            }
        }
        // Stopping the producer must drain to silence instead of repeating
        // a previous packet. Never open an Audio Unit or touch system sound.
        try await checkBlocks(feeding: {}) { $0.allSatisfy { abs(Int($0)) < 32 } }
    }

    private static func checkBlocks(feeding: () -> Void, matches: ([Int16]) -> Bool,
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        var nextFeed = ContinuousClock.now
        var last = state.withLock { $0.blocks }
        var consecutive = 0
        while ContinuousClock.now < deadline {
            if ContinuousClock.now >= nextFeed {
                feeding()
                nextFeed = .now + .milliseconds(30)
            }
            let (number, samples) = state.withLock { ($0.blocks, $0.latest) }
            if number != last {
                consecutive = matches(samples) ? consecutive + 1 : 0
                if consecutive == 5 { return }
                last = number
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Expected five matching stereo blocks, observed \(last) decoded blocks", file: file, line: line)
    }
}
