import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

final class DirectWakeTests: XCTestCase {
    private struct Pair {
        let hostDER: Data
        let clientDER: Data
        let host: DirectPeerIdentity
        let client: DirectPeerIdentity

        init() throws {
            let server = try ClientCredentials.generate()
            let device = try ClientCredentials.generate()
            hostDER = try ClientCredentials.certificateDER(server.certificate)
            clientDER = try ClientCredentials.certificateDER(device.certificate)
            host = try DirectPeerIdentity(local: server, peerDER: clientDER, role: .host)
            client = try DirectPeerIdentity(local: device, peerDER: hostDER, role: .client)
        }
    }

    private let hostID = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000.123)

    func testOnlyAFreshRequestSignedByTheClientItNamesIsAccepted() throws {
        let pair = try Pair()
        let other = try Pair()
        // The host checks the named client with both certificates alone.
        let signer = try DirectPeerVerifier(localDER: pair.hostDER, peerDER: pair.clientDER, role: .host)
        let stranger = try DirectPeerVerifier(localDER: other.hostDER, peerDER: other.clientDER, role: .host)
        let wire = try DirectWakeRequest.make(by: pair.client, for: hostID, at: now)
        XCTAssertEqual(wire.count, DirectWakeRequest.size)
        let request = try DirectWakeRequest(wire: wire)
        XCTAssertEqual(request.issuedMilliseconds, 1_800_000_000_123)
        XCTAssertEqual(request.pairID, pair.host.pairID)
        XCTAssertNoThrow(try request.verify(host: hostID, now: now.addingTimeInterval(59), signer: signer))

        XCTAssertThrowsError(try request.verify(host: UUID(), now: now, signer: signer)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .otherHost)
        }
        for skew in [-61.0, 61.0] {
            XCTAssertThrowsError(try request.verify(host: hostID, now: now.addingTimeInterval(skew), signer: signer)) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .expired)
            }
        }
        XCTAssertThrowsError(try request.verify(host: hostID, now: now, signer: stranger)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .unknownPeer)
        }
        // Every signed field is bound. Reserved bytes are refused when parsed.
        for index in [36, 52, 75] {
            var modified = wire
            modified[index] ^= 1
            let tampered = try DirectWakeRequest(wire: modified)
            XCTAssertThrowsError(try tampered.verify(host: tampered.host, now: tampered.issued, signer: signer)) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .untrusted)
            }
        }
        // Naming another device's pair does not borrow its trust.
        var borrowed = wire
        borrowed.replaceSubrange(4..<36, with: other.host.pairID)
        let impostor = try DirectWakeRequest(wire: borrowed)
        XCTAssertThrowsError(try impostor.verify(host: hostID, now: now, signer: stranger)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .untrusted)
        }
        // The host's own key cannot request a rendezvous with itself.
        XCTAssertThrowsError(try DirectWakeRequest.make(by: pair.host, for: hostID, at: now))
    }

    func testAnAnswerNamesItsRequestAndPortUnderTheHostsSignatureAlone() throws {
        let pair = try Pair()
        let request = try DirectWakeRequest(wire: DirectWakeRequest.make(by: pair.client, for: hostID, at: now))
        let answer = try LocalWakeAnswer.make(to: request, port: 0xc0de, by: pair.host)
        // Smaller than the request, so nobody can use the host to flood another address.
        XCTAssertEqual(answer.count, 324)
        XCTAssertLessThan(answer.count, DirectWakeRequest.size)
        XCTAssertEqual(answer.prefix(4), Data("DLA1".utf8))
        let body = Data(answer[4..<68]), signature = Data(answer[68...])
        XCTAssertEqual(body, withUnsafeBytes(of: hostID.uuid) { Data($0) } + request.nonce
                       + Data([0xc0, 0xde]) + Data(count: 30))
        XCTAssertNoThrow(try pair.client.verify(body, signature: signature, for: .answer))
        for purpose in [DirectPeerIdentity.Purpose.invitation, .acceptance, .wake] {
            XCTAssertThrowsError(try pair.client.verify(body, signature: signature, for: purpose))
        }
        XCTAssertThrowsError(try Pair().client.verify(body, signature: signature, for: .answer))
        // Only the host of the request's own pair can answer it, with a real port.
        XCTAssertThrowsError(try LocalWakeAnswer.make(to: request, port: 0xc0de, by: pair.client))
        XCTAssertThrowsError(try LocalWakeAnswer.make(to: request, port: 0xc0de, by: Pair().host))
        XCTAssertThrowsError(try LocalWakeAnswer.make(to: request, port: .any, by: pair.host))
    }

    func testMalformedRequestsAreRejectedBeforeAnySignatureCheck() throws {
        let wire = try DirectWakeRequest.make(by: Pair().client, for: hostID, at: now)
        for bad in [wire.dropLast(), wire + Data([0]), Data("DLW2".utf8) + wire.dropFirst(4)] {
            XCTAssertThrowsError(try DirectWakeRequest(wire: Data(bad))) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .malformed)
            }
        }
        var reserved = wire
        reserved[99] = 1
        XCTAssertThrowsError(try DirectWakeRequest(wire: reserved))
        // Slices keep their original indices.
        XCTAssertNoThrow(try DirectWakeRequest(wire: (Data([9]) + wire).dropFirst()))
    }

    func testEachAuthenticatedNonceIsAcceptedOnceUntilItsWindowCloses() throws {
        let pair = try Pair()
        var replay = DirectWakeReplay()
        let first = try DirectWakeRequest(wire: DirectWakeRequest.make(by: pair.client, for: hostID, at: now))
        try replay.admit(first, now: now)
        XCTAssertThrowsError(try replay.admit(first, now: now.addingTimeInterval(59))) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .replayed)
        }
        // After its window the time check rejects it, so it can be forgotten.
        XCTAssertNoThrow(try replay.admit(first, now: now.addingTimeInterval(61)))

        // Many devices together can fill the cache. It then refuses rather than forgets.
        let template = try DirectWakeRequest.make(by: pair.client, for: hostID, at: now)
        var full = DirectWakeReplay()
        for number in 0..<DirectWakeReplay.capacity {
            try full.admit(variant(template, nonce: number, pair: number / DirectWakeReplay.perPair), now: now)
        }
        let extra = try variant(template, nonce: DirectWakeReplay.capacity, pair: 255)
        XCTAssertThrowsError(try full.admit(extra, now: now)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .overloaded)
        }
        XCTAssertNoThrow(try full.admit(extra, now: now.addingTimeInterval(61)))
    }

    func testOneDeviceCannotCrowdOtherDevicesOutOfTheReplayCache() throws {
        let template = try DirectWakeRequest.make(by: Pair().client, for: hostID, at: now)
        var replay = DirectWakeReplay()
        for number in 0..<DirectWakeReplay.perPair { try replay.admit(variant(template, nonce: number), now: now) }
        let more = try variant(template, nonce: DirectWakeReplay.perPair)
        XCTAssertThrowsError(try replay.admit(more, now: now)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .overloaded)
        }
        // Another device still gets in, and the first gets its places back
        // once its requests could no longer be accepted.
        XCTAssertNoThrow(try replay.admit(variant(template, nonce: 0, pair: 1), now: now))
        XCTAssertNoThrow(try replay.admit(more, now: now.addingTimeInterval(61)))
    }

    func testARequestCannotBeReplayedAtTheLastInstantItIsAccepted() throws {
        let pair = try Pair()
        let request = try DirectWakeRequest(wire: DirectWakeRequest.make(by: pair.client, for: hostID, at: now))
        let edge = request.issued.addingTimeInterval(DirectWakeRequest.window)
        let signer = try DirectPeerVerifier(localDER: pair.hostDER, peerDER: pair.clientDER, role: .host)
        XCTAssertNoThrow(try request.verify(host: hostID, now: edge, signer: signer))
        var replay = DirectWakeReplay()
        try replay.admit(request, now: request.issued)
        XCTAssertThrowsError(try replay.admit(request, now: edge)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .replayed)
        }
    }

    func testTheChecksNeedingNoKeyRefuseOtherHostsAndStaleRequests() throws {
        let request = try DirectWakeRequest(wire: DirectWakeRequest.make(by: Pair().client, for: hostID, at: now))
        XCTAssertNoThrow(try request.precheck(host: hostID,
                                              now: request.issued.addingTimeInterval(DirectWakeRequest.window)))
        XCTAssertThrowsError(try request.precheck(host: UUID(), now: request.issued)) {
            XCTAssertEqual($0 as? DirectWakeRequest.Failure, .otherHost)
        }
        for skew in [-61.0, 61.0] {
            XCTAssertThrowsError(try request.precheck(host: hostID, now: request.issued.addingTimeInterval(skew))) {
                XCTAssertEqual($0 as? DirectWakeRequest.Failure, .expired)
            }
        }
    }

    func testTheReplayCacheAnswersFromThePairAndNonceWithoutAdmitting() throws {
        let template = try DirectWakeRequest.make(by: Pair().client, for: hostID, at: now)
        let request = try variant(template, nonce: 1)
        var replay = DirectWakeReplay()
        XCTAssertFalse(replay.contains(request, now: request.issued))
        try replay.admit(request, now: request.issued)
        XCTAssertTrue(replay.contains(request, now: request.issued.addingTimeInterval(DirectWakeRequest.window)))
        // The same nonce from another pair, or another nonce, is not a replay.
        XCTAssertFalse(replay.contains(try variant(template, nonce: 1, pair: 1), now: request.issued))
        XCTAssertFalse(replay.contains(try variant(template, nonce: 2), now: request.issued))
        // Forgotten once verification could no longer accept the request.
        XCTAssertFalse(replay.contains(request, now: request.issued.addingTimeInterval(DirectWakeRequest.window + 1)))
        // Asking admitted nothing.
        XCTAssertNoThrow(try replay.admit(try variant(template, nonce: 2), now: request.issued))
    }

    /// The cache reads only the pair ID, nonce and time, so vary them in place.
    private func variant(_ template: Data, nonce: Int, pair: Int = 0) throws -> DirectWakeRequest {
        var wire = template
        wire.replaceSubrange(52..<60, with: withUnsafeBytes(of: UInt64(nonce).bigEndian) { Data($0) })
        wire[4] ^= UInt8(pair)
        return try DirectWakeRequest(wire: wire)
    }
}
