import DaylightHosts
import CryptoKit
import Foundation

/// The pinned Moonlight client opens a fresh TCP connection for each step.
/// The sequence and session token belong to one launch across those connections.
final class RTSPHandshake {
    private enum Step: UInt32 {
        case options = 1, describe, audio, video, control, announce, play, closed
    }

    private let key: SymmetricKey
    private let launch: MediaLaunch
    private let endpoints: StreamEndpoints
    private let port: UInt16
    private let local: DaylightIPv4
    private let hevc: HEVCOffer?
    private let play: (RTSPMediaParameters) -> Void
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var step = Step.options
    private var target: String?
    private var media: RTSPMediaParameters?

    var finished: Bool { step == .closed }
    var nextSequence: UInt32 { step.rawValue }

    init?(launch: MediaLaunch, endpoints: StreamEndpoints, port: UInt16, local: DaylightIPv4 = .loopback,
          hevc: HEVCOffer? = nil, play: @escaping (RTSPMediaParameters) -> Void) {
        guard launch.key.count == 16, endpoints.valid, port != 0 else { return nil }
        self.key = SymmetricKey(data: launch.key)
        self.launch = launch
        self.endpoints = endpoints
        self.port = port
        self.local = local
        self.hevc = hevc
        self.play = play
    }

    func respond(to frame: Data) throws -> Data {
        guard !finished else { throw RTSPFailure.sequence }
        let sequence = step.rawValue
        let plaintext = try RTSPRecord.open(frame, key: key, sequence: sequence)
        // Authenticated messages consume their sequence even on protocol error.
        // Never seal two replies under the same launch key and sequence.
        let current = step
        step = .closed
        let request = try Request(plaintext, sequence: sequence)
        guard request.headers["session"] == (sequence >= Step.video.rawValue ? token : nil),
              current == .announce || request.body.isEmpty else { throw RTSPFailure.request }

        var headers = ["RTSP/1.0 200 OK", "CSeq: \(sequence)"]
        var body = ""
        let next: Step
        switch current {
        case .options:
            // The client sets a placeholder target at lower audio bitrates.
            // Even that request arrives inside an authenticated RTSP record.
            guard request.method == "OPTIONS",
                  ["rtspenc://\(local.literal):\(port)", "rtsp://0.0.0.0:\(port)"].contains(request.target)
            else { throw RTSPFailure.request }
            target = request.target
            headers.append("Public: OPTIONS, DESCRIBE, SETUP, ANNOUNCE, PLAY")
            next = .describe
        case .describe:
            guard request.method == "DESCRIBE", request.target == target,
                  request.headers["accept"] == "application/sdp" else { throw RTSPFailure.request }
            var lines = [
                "v=0", "o=Daylight 0 1 IN IP4 \(local.literal)", "s=Desktop", "t=0 0",
                "a=x-ss-general.featureFlags:0",
                "a=x-ss-general.encryptionSupported:7", "a=x-ss-general.encryptionRequested:7",
                "m=video \(endpoints.video) RTP/AVP 96", "a=rtpmap:96 H264/90000"
            ]
            // GameStream uses the VPS prefix as the HEVC capability marker
            // for the same video payload. ANNOUNCE selects exactly one codec.
            if let hevc { lines.append("a=fmtp:96 sprop-parameter-sets=\(hevc.parameter)") }
            lines += [
                "m=audio \(endpoints.audio) RTP/AVP 97", "a=rtpmap:97 opus/48000/2", ""
            ]
            body = lines.joined(separator: "\r\n")
            headers.append("Content-Type: application/sdp")
            next = .audio
        case .audio:
            try request.checkSetup("audio/0/0")
            headers.append("Transport: unicast;server_port=\(endpoints.audio)")
            headers.append("X-SS-Ping-Payload: \(endpoints.audioPing)")
            next = .video
        case .video:
            try request.checkSetup("video/0/0")
            headers.append("Transport: unicast;server_port=\(endpoints.video)")
            headers.append("X-SS-Ping-Payload: \(endpoints.videoPing)")
            next = .control
        case .control:
            try request.checkSetup("control/13/0")
            headers.append("Transport: unicast;server_port=\(endpoints.control)")
            headers.append("X-SS-Connect-Data: \(endpoints.connectData)")
            next = .announce
        case .announce:
            guard request.method == "ANNOUNCE", request.target == "streamid=control/13/0",
                  request.headers["content-type"] == "application/sdp" else { throw RTSPFailure.request }
            media = try RTSPMediaParameters(request.body, launch: launch, videoPort: endpoints.video,
                                            offeredHEVC: hevc != nil)
            next = .play
        case .play:
            guard request.method == "PLAY", request.target == "/", media != nil else {
                throw RTSPFailure.request
            }
            next = .closed
        case .closed: throw RTSPFailure.sequence
        }

        if sequence >= Step.audio.rawValue { headers.append("Session: \(token)") }
        headers.append("Content-Length: \(body.utf8.count)")
        let reply = headers.joined(separator: "\r\n") + "\r\n\r\n" + body
        let sealed = try RTSPRecord.seal(Data(reply.utf8), key: key, sequence: sequence)
        step = next
        if current == .play, let media { play(media) }
        return sealed
    }
}

private struct Request {
    let method, target: String
    let headers: [String: String]
    let body: Data

    init(_ data: Data, sequence: UInt32) throws {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)), end.lowerBound <= 8192,
              let text = String(data: data[..<end.lowerBound], encoding: .ascii) else { throw RTSPFailure.request }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines[0].components(separatedBy: " ")
        guard lines.count <= 33, request.count == 3, request[2] == "RTSP/1.0",
              lines.allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } })
        else { throw RTSPFailure.request }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw RTSPFailure.request }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
                  !value.isEmpty, headers.updateValue(value, forKey: name) == nil else { throw RTSPFailure.request }
        }
        body = data[end.upperBound...]
        guard headers["cseq"] == String(sequence), headers["transfer-encoding"] == nil,
              headers["content-encoding"] == nil, (headers["content-length"] ?? "0") == String(body.count)
        else { throw RTSPFailure.request }
        self.headers = headers
        method = request[0]
        target = request[1]
    }

    func checkSetup(_ stream: String) throws {
        guard method == "SETUP", target == "streamid=\(stream)",
              headers["transport"]?.hasPrefix("unicast;") == true else { throw RTSPFailure.request }
    }
}

struct RTSPMediaParameters: Sendable {
    let packetSize, audioDuration, bitrate: Int
    let codec: HostVideoCodec

    fileprivate init(_ body: Data, launch: MediaLaunch, videoPort: UInt16, offeredHEVC: Bool) throws {
        guard let text = String(data: body, encoding: .ascii) else { throw RTSPFailure.request }
        let lines = text.components(separatedBy: "\r\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard (7...128).contains(lines.count), lines.first == "v=0",
              lines[1].hasPrefix("o="), lines[2].hasPrefix("s="),
              lines.suffix(3) == ["t=0 0", "m=video \(videoPort)", ""],
              lines.allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } })
        else { throw RTSPFailure.request }
        var attributes: [String: String] = [:]
        for line in lines.dropFirst(3).dropLast(3) {
            guard line.hasPrefix("a="), let colon = line.firstIndex(of: ":") else { throw RTSPFailure.request }
            let key = String(line[..<colon].dropFirst(2))
            let value = String(line[line.index(after: colon)...])
            guard !key.isEmpty, !value.isEmpty, attributes.updateValue(value, forKey: key) == nil else {
                throw RTSPFailure.request
            }
        }

        switch (attributes["x-nv-vqos[0].bitStreamFormat"], attributes["x-nv-clientSupportHevc"]) {
        case ("0", nil), ("0", "0"): codec = .h264
        case ("1", "1") where offeredHEVC: codec = .hevc
        default: throw RTSPFailure.unsupported
        }
        // Constrain ANNOUNCE to the authorised mode and encrypted SDR profile.
        // Packet size already excludes the video encryption header.
        guard attributes["x-ss-general.encryptionEnabled"] == "7",
              attributes["x-nv-general.useReliableUdp"] == "13",
              let flags = UInt32(attributes["x-nv-general.featureFlags"] ?? ""), flags & 0xa0 == 0xa0,
              attributes["x-nv-video[0].clientViewportWd"] == String(launch.width),
              attributes["x-nv-video[0].clientViewportHt"] == String(launch.height),
              attributes["x-nv-video[0].maxFPS"] == String(launch.fps),
              attributes["x-nv-vqos[0].fec.enable"] == "1",
              attributes["x-nv-vqos[0].fec.minRequiredFecPackets"] == "2",
              attributes["x-nv-video[0].dynamicRangeMode"] == "0",
              attributes["x-ss-video[0].chromaSamplingType"] == "0",
              attributes["x-nv-audio.surround.numChannels"] == "2",
              let packet = Int(attributes["x-nv-video[0].packetSize"] ?? ""),
              (512...1408).contains(packet), packet.isMultiple(of: 16),
              let duration = Int(attributes["x-nv-aqos.packetDuration"] ?? ""), [5, 10].contains(duration),
              let rate = Int(attributes["x-ml-video.configuredBitrateKbps"] ?? ""), (1...500_000).contains(rate)
        else { throw RTSPFailure.unsupported }
        packetSize = packet
        audioDuration = duration
        // x-ml carries the original user budget, including recovery traffic.
        bitrate = max(1, rate * 80 / 100)
    }
}
