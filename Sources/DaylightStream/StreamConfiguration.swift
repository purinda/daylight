import CMoonlight
import Foundation

enum StreamError: LocalizedError {
    case invalidConfiguration
    case busy
    case cancelled
    case connection(stage: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "The host or stream settings are incompatible with H.264 streaming."
        case .busy: return "A streaming session is already in progress."
        case .cancelled: return "Streaming was cancelled."
        case .connection(let stage, let code): return "Could not start the stream during \(stage) (error \(code))."
        }
    }
}

func streamConfiguration(
    inputKey: Data, inputIV: Data, width: Int, height: Int, fps: Int, bitrateKbps: Int
) throws -> STREAM_CONFIGURATION {
    guard inputKey.count == 16, inputIV.count == 16,
          (2...4096).contains(width), (2...4096).contains(height),
          width.isMultiple(of: 2), height.isMultiple(of: 2),
          (1...240).contains(fps), (1...500_000).contains(bitrateKbps)
    else { throw StreamError.invalidConfiguration }

    var config = STREAM_CONFIGURATION()
    LiInitializeStreamConfiguration(&config)
    config.width = Int32(width)
    config.height = Int32(height)
    config.fps = Int32(fps)
    config.bitrate = Int32(bitrateKbps)
    config.clientRefreshRateX100 = config.fps * 100
    config.streamingRemotely = STREAM_CFG_AUTO
    config.packetSize = 1024
    config.audioConfiguration = DL_AUDIO_STEREO
    config.supportedVideoFormats = VIDEO_FORMAT_H264
    config.colorSpace = COLORSPACE_REC_709
    config.colorRange = COLOR_RANGE_LIMITED
    config.encryptionFlags = Int32(bitPattern: ENCFLG_ALL)
    withUnsafeMutableBytes(of: &config.remoteInputAesKey) { $0.copyBytes(from: inputKey) }
    withUnsafeMutableBytes(of: &config.remoteInputAesIv) { $0.copyBytes(from: inputIV) }
    return config
}
