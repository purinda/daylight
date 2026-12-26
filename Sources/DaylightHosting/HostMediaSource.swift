import CDaylightHost
import CoreGraphics
import Foundation
import CoreVideo

/// Keep the media clocks responsive when other windows cover the host.
/// One owner per playing session, independent of the selected display.
/// Leave the Mac's normal display and system sleep policies intact.
final class HostStreamActivity {
    static let options: ProcessInfo.ActivityOptions = .userInitiatedAllowingIdleSystemSleep
    private let token = ProcessInfo.processInfo.beginActivity(
        options: HostStreamActivity.options, reason: "Streaming this Mac to a connected device")

    deinit { ProcessInfo.processInfo.endActivity(token) }
}

/// Start only for an authenticated controller. The media clock pulls the
/// newest surface and an exact number of interleaved 48 kHz stereo samples.
protocol HostMediaSource: AnyObject, Sendable {
    func start() async throws
    /// This check runs on the media queue and must never prepare a frame.
    var hasVideo: Bool { get }
    /// Only the video worker reads a surface. Audio, status checks and stop
    /// can run concurrently. An outstanding read may finish after stop.
    func latestVideo() -> CVPixelBuffer?
    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>)
    func stop()
}

/// The host supplies the desktop and any displays this launch may select.
/// Legacy sessions and hosts without a selection always use the initial one.
struct HostDesktop: Sendable {
    typealias Open = @Sendable (_ width: Int, _ height: Int, _ fps: Int,
                                _ failed: @escaping @Sendable () -> Void) throws -> HostMediaSource

    /// Where the Mac's pointer is in a picture of this size.
    typealias Pointer = @Sendable (_ width: Int, _ height: Int) -> HostPointerPlace

    let input: HostInputFactory?
    /// Nil for a desktop that can't say.
    let pointer: Pointer?
    let cursor: HostCursorSource?
    var open: Open
    var beginStreamingActivity: @Sendable () -> HostStreamActivity = { HostStreamActivity() }
    var displays: HostDisplaySelection?
    #if DAYLIGHT_REFERENCE_STREAM
    var reference: ReferenceHost?
    #endif

    // The datagram boundary sees sealed packets only. Exercising loss here
    // leaves encoding, sequencing, parity and the client's decoder intact.
    var pollControl: @Sendable (OpaquePointer, UnsafeMutableBufferPointer<UInt8>) -> Int32 = { sockets, buffer in
        dl_media_poll(sockets, buffer.baseAddress, buffer.count)
    }

    var sendVideo: @Sendable (OpaquePointer, Data, UInt32) -> Bool = { sockets, bytes, _ in
        bytes.withUnsafeBytes {
            dl_media_send(sockets, true, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
        }
    }

    var sendAudio: @Sendable (OpaquePointer, Data) -> Void = { sockets, bytes in
        _ = bytes.withUnsafeBytes {
            dl_media_send(sockets, false, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
        }
    }

    init(input: HostInputFactory? = nil, pointer: Pointer? = nil, cursor: HostCursorSource? = nil,
         open: @escaping Open) {
        self.input = input
        self.pointer = pointer
        self.cursor = cursor
        self.open = open
    }

    static func display(_ id: CGDirectDisplayID, systemAudio: Bool = false,
                        remoteInput: Bool = false, gate: HostInputGate? = nil) -> HostDesktop {
        let input: HostInputFactory?
        if remoteInput {
            input = { width, height in MacInput(displayID: id, width: width, height: height, gate: gate) }
        } else { input = nil }
        func capture(showsCursor: Bool) -> Open {
            { width, height, fps, failed in
                DisplayCapture(displayID: id, width: width, height: height, fps: fps,
                               systemAudio: systemAudio, showsCursor: showsCursor, failed: failed)
            }
        }
        let cursor = HostCursorSource.display(id, open: capture(showsCursor: false))
        return HostDesktop(input: input, pointer: {
            HostPointerPlace.current(on: id, width: $0, height: $1)
        }, cursor: cursor, open: capture(showsCursor: true))
    }

    static let synthetic = HostDesktop { width, height, _, _ in
        try Pattern(width: width, height: height)
    }

    /// A single immutable frame, usable without capture privileges.
    private final class Pattern: HostMediaSource, @unchecked Sendable {
        let pixels: CVPixelBuffer
        init(width: Int, height: Int) throws {
            pixels = try HostVideoEncoder.testPattern(width: width, height: height)
        }
        func start() async throws {}
        var hasVideo: Bool { true }
        func latestVideo() -> CVPixelBuffer? { pixels }
        func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { buffer.update(repeating: 0) }
        func stop() {}
    }
}
