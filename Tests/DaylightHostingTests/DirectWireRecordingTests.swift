import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// Bytes recorded once from this host, in Fixtures/direct-v1.json, with keys
/// made for the recording and then discarded. Daylight's other clients test
/// against the same file, so a change that no longer reads it breaks them.
final class DirectWireRecordingTests: XCTestCase {
    private struct Recording: Decodable {
        let hostCertificate, deviceCertificate, request, answer, launched: Data
    }

    private func recording() throws -> Recording {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "direct-v1", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Recording.self, from: Data(contentsOf: url))
    }

    func testAPairedDevicesRequestAndTheHostsAnswerStillVerify() throws {
        let recorded = try recording()
        let host = try XCTUnwrap(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        let request = try DirectWakeRequest(wire: recorded.request)
        XCTAssertEqual(request.issuedMilliseconds, 1_800_000_000_123)
        let atHost = try DirectPeerVerifier(localDER: recorded.hostCertificate, peerDER: recorded.deviceCertificate,
                                            role: .host)
        try request.verify(host: host, now: Date(timeIntervalSince1970: 1_800_000_030), signer: atHost)

        let answer = recorded.answer
        XCTAssertEqual(answer.count, LocalWakeAnswer.size)
        XCTAssertEqual(answer.prefix(4), LocalWakeAnswer.magic)
        let body = Data(answer[4..<68])
        let port = withUnsafeBytes(of: UInt16(50_000).bigEndian) { Data($0) }
        XCTAssertEqual(body, withUnsafeBytes(of: host.uuid) { Data($0) } + request.nonce + port + Data(count: 30))
        let atDevice = try DirectPeerVerifier(localDER: recorded.deviceCertificate, peerDER: recorded.hostCertificate,
                                              role: .client)
        try atDevice.verify(body, signature: Data(answer[68...]), for: .answer)
        XCTAssertThrowsError(try atDevice.verify(body, signature: Data(answer[68...]), for: .acceptance))
    }

    func testTheHostStillDescribesADesktopWithTheSameBytes() throws {
        let media = try XCTUnwrap(DirectMediaConfiguration(
            width: 2560, height: 1440, fps: 60, codec: .hevc, startBitrateKbps: 40_000, maximumBitrateKbps: 60_000,
            audio: true))
        let reply = DirectLaunchReply(media: media, inputAllowed: true, sharing: [.sendText, .receiveFiles])
        let recorded = try recording().launched
        XCTAssertEqual(DirectControlFrame.encode(.launched(reply)), recorded)
        let (kind, length) = try DirectControlFrame.header(recorded.prefix(DirectControlFrame.headerSize))
        XCTAssertEqual(length, recorded.count - DirectControlFrame.headerSize)
        XCTAssertEqual(try DirectControlFrame.decode(kind, recorded.dropFirst(DirectControlFrame.headerSize)),
                       .launched(reply))
    }
}
