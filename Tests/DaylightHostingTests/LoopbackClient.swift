import CMoonlight
import CoreMedia
import DaylightStream
import Foundation
import XCTest
import os
@testable import DaylightPairing

/// Wait for the real client callback before asking the client to stop.
/// Otherwise a silent host shutdown can look like a clean disconnect.
final class LoopbackTermination: Sendable {
    private let codes = OSAllocatedUnfairLock(initialState: [Int32]())
    var received: Bool { codes.withLock { !$0.isEmpty } }

    func record(_ code: Int32) { codes.withLock { $0.append(code) } }

    func expect(_ code: Int32 = ML_ERROR_GRACEFUL_TERMINATION,
                file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !received, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(codes.withLock { $0 }, [code], file: file, line: line)
    }
}

extension StreamSession {
    /// Use the production controller and the entire negotiated launch.
    /// Keep blocking Moonlight startup off the main actor.
    func startLoopback(_ launch: StreamLaunch, allowHEVC: Bool = false,
                       termination: LoopbackTermination? = nil,
                       video: @escaping @Sendable (Data, CMVideoCodecType) -> Bool) async throws {
        try await Task.detached { [self] in
            try start(host: launch.host, appVersion: launch.appVersion, gfeVersion: launch.gfeVersion,
                      codecSupport: launch.codecSupport, sessionURL: launch.sessionURL,
                      inputKey: launch.inputKey, inputIV: launch.inputIV,
                      width: launch.width, height: launch.height,
                      fps: launch.fps, bitrateKbps: launch.bitrateKbps,
                      allowHEVC: allowHEVC, video: video, terminated: { termination?.record($0) })
        }.value
    }
}
