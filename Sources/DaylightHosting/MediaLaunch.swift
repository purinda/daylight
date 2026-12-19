import CDaylightHost
import Foundation

/// A fresh set of transport credentials per authenticated launch or resume.
struct MediaLaunch: Sendable {
    let width: Int
    let height: Int
    let fps: Int
    let key: Data
    let iv: Data
}

extension MediaLaunch {
    init?(_ result: DLStreamLaunch) {
        guard result.fps > 0 else { return nil }
        self.init(width: Int(result.width), height: Int(result.height), fps: Int(result.fps),
                  key: withUnsafeBytes(of: result.key) { Data($0) },
                  iv: withUnsafeBytes(of: result.iv) { Data($0) })
    }
}
