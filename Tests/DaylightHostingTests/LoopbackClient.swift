import CoreMedia
import DaylightStream
import Foundation
@testable import DaylightPairing

extension StreamSession {
    /// Use the production controller and the entire negotiated launch.
    /// Keep blocking Moonlight startup off the main actor.
    func startLoopback(_ launch: StreamLaunch, allowHEVC: Bool = false,
                       video: @escaping @Sendable (Data, CMVideoCodecType) -> Bool) async throws {
        try await Task.detached { [self] in
            try start(host: launch.host, appVersion: launch.appVersion, gfeVersion: launch.gfeVersion,
                      codecSupport: launch.codecSupport, sessionURL: launch.sessionURL,
                      inputKey: launch.inputKey, inputIV: launch.inputIV,
                      width: launch.width, height: launch.height,
                      fps: launch.fps, bitrateKbps: launch.bitrateKbps,
                      allowHEVC: allowHEVC, video: video, terminated: { _ in })
        }.value
    }
}
