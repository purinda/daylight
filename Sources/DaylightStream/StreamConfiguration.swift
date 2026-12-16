import CMoonlight
import Foundation

enum StreamError: LocalizedError {
    case invalidConfiguration
    case busy
    case cancelled
    case connection(stage: Int32, code: Int32)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "The host or stream settings are incompatible with this video mode."
        case .busy: return "A streaming session is already in progress."
        case .cancelled: return "Streaming was cancelled."
        case .connection(let stage, let code):
            let name = stage == STAGE_NONE ? "connection setup" : String(cString: LiGetStageName(stage))
            let action: String
            switch stage {
            case STAGE_NAME_RESOLUTION:
                action = "Check the saved computer name and its network connection."
            case STAGE_RTSP_HANDSHAKE:
                action = "Sunshine accepted Desktop. Check that the RTSP port is reachable, then choose Connect again."
            case STAGE_AUDIO_STREAM_INIT, STAGE_AUDIO_STREAM_START:
                action = "Check audio output on this Mac and Sunshine’s audio settings."
            default:
                action = "Check Sunshine’s stream log and the network, then choose Connect again."
            }
            return "Could not start the stream during \(name) (error \(code)). \(action)"
        }
    }
}

extension StreamSession {
    /// Use only the core's numeric reason. No raw logs or session details.
    public static func terminationMessage(for code: Int32) -> String {
        let detail: String
        switch code {
        case ML_ERROR_GRACEFUL_TERMINATION:
            return "Sunshine ended the session. Choose Connect to open Desktop again."
        case ML_ERROR_NO_VIDEO_TRAFFIC:
            detail = "No video arrived. Check the network and Sunshine’s UDP video port."
        case ML_ERROR_NO_VIDEO_FRAME:
            detail = "No complete video frame arrived. Check the network or try 720p."
        case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
            detail = "Sunshine stopped during startup. Check the Linux display and Sunshine’s video encoder."
        case ML_ERROR_PROTECTED_CONTENT:
            detail = "The host reported protected content. Close it before reconnecting."
        case ML_ERROR_FRAME_CONVERSION:
            detail = "The host couldn’t convert the video. Check the Linux display mode and try another stream size."
        default:
            detail = "Check that Sunshine is running and the network is available, then reconnect."
        }
        return "\(detail) Connection code \(code)."
    }
}

func streamConfiguration(
    inputKey: Data, inputIV: Data, width: Int, height: Int, fps: Int, bitrateKbps: Int,
    allowHEVC: Bool = false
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
    config.supportedVideoFormats = VIDEO_FORMAT_H264 | (allowHEVC ? VIDEO_FORMAT_H265 : 0)
    config.colorSpace = COLORSPACE_REC_709
    config.colorRange = COLOR_RANGE_LIMITED
    config.encryptionFlags = Int32(bitPattern: ENCFLG_ALL)
    withUnsafeMutableBytes(of: &config.remoteInputAesKey) { $0.copyBytes(from: inputKey) }
    withUnsafeMutableBytes(of: &config.remoteInputAesIv) { $0.copyBytes(from: inputIV) }
    return config
}
