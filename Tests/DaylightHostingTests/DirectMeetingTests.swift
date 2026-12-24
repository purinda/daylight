import Network
import os
import XCTest
@testable import DaylightHosting
@testable import DaylightPairing

/// Two paired devices finding each other's public address and opening a path.
final class DirectMeetingTests: XCTestCase {
    private let host = UUID()

    private struct Pair {
        let host: DirectPeerIdentity
        let client: DirectPeerIdentity

        init() throws {
            let server = try ClientCredentials.generate()
            let device = try ClientCredentials.generate()
            host = try DirectPeerIdentity(local: server, peerDER: ClientCredentials.certificateDER(device.certificate),
                                          role: .host)
            client = try DirectPeerIdentity(local: device, peerDER: ClientCredentials.certificateDER(server.certificate),
                                            role: .client)
        }
    }

    private func meeting(_ identity: DirectPeerIdentity, _ stun: StunServer, for timeout: Duration = .seconds(5),
                         from address: IPv4Address = .loopback) -> DirectMeeting {
        DirectMeeting(identity: identity, fingerprint: Data(repeating: identity.role.rawValue, count: 32), stun: stun,
                      localAddress: address, deadline: .now + timeout)
    }

    /// Both ends of one meeting, each with how it ended.
    private func meet(_ pair: Pair, _ stun: StunServer, for timeout: Duration = .seconds(5))
    async -> (host: Result<DirectMeeting.Match, Error>, client: Result<DirectMeeting.Match, Error>) {
        let (invitations, invite) = AsyncStream.makeStream(of: Data.self)
        let (acceptances, accept) = AsyncStream.makeStream(of: Data.self)
        let (incoming, outgoing) = (meeting(pair.host, stun, for: timeout), meeting(pair.client, stun, for: timeout))
        async let accepted = Self.ending {
            for await wire in invitations {
                return try await incoming.accept(DirectInvitation(wire: wire)) { accept.yield($0) }
            }
            throw CancellationError()
        }
        async let connected = Self.ending { [host] in
            defer { invite.finish() }
            return try await outgoing.invite(host) {
                invite.yield($0)
                for await acceptance in acceptances { return acceptance }
                throw CancellationError()
            }
        }
        return await (accepted, connected)
    }

    private static func ending<Value>(_ work: () async throws -> Value) async -> Result<Value, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    private func assert<Value>(_ result: Result<Value, Error>, endedWith expected: DirectError,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(let error) = result else { return XCTFail("Met", file: file, line: line) }
        XCTAssertEqual(error as? DirectError, expected, "\(error)", file: file, line: line)
    }

    func testDevicesBehindTheirOwnRoutersMeetAtTheirPublicAddresses() async throws {
        let internet = try LoopbackInternet()
        let met = try await meet(Pair(), internet.stun)
        let (host, client) = try (met.host.get(), met.client.get())
        XCTAssertEqual(internet.devices, 2)
        // The first packet always finds the other router closed.
        XCTAssertGreaterThanOrEqual(internet.refused, 1)
        // Each has the other's public address, not the one it sends from.
        XCTAssertNotEqual(host.peer.endpoint, client.local)
        XCTAssertNotEqual(client.peer.endpoint, host.local)
        XCTAssertNotEqual(host.peer, client.peer)
        // And the certificate the other will present.
        XCTAssertEqual(host.fingerprint, Data(repeating: 2, count: 32))
        XCTAssertEqual(client.fingerprint, Data(repeating: 1, count: 32))
    }

    func testRoutersThatLetNothingInEndBothAttemptsAtTheirDeadline() async throws {
        let internet = try LoopbackInternet(.blocking)
        let met = try await meet(Pair(), internet.stun, for: .milliseconds(600))
        assert(met.host, endedWith: .timedOut)
        assert(met.client, endedWith: .timedOut)
        XCTAssertEqual(internet.devices, 2, "Both devices should have learned their addresses")
    }

    func testWithoutAStunAnswerNothingIsSentToTheHost() async throws {
        let silent = try LoopbackSocket()
        defer { silent.stop() }
        let stun = try StunServer.loopback(silent.port)
        let invited = OSAllocatedUnfairLock(initialState: 0)
        let client = try Pair().client
        let ending = await Self.ending {
            try await meeting(client, stun, for: .milliseconds(300)).invite(host) { _ in
                invited.withLock { $0 += 1 }
                return Data()
            }
        }
        assert(ending, endedWith: .timedOut)
        XCTAssertEqual(invited.withLock { $0 }, 0)
    }

    func testWaitingForAStunAnswerCanBeCancelled() async throws {
        let silent = try LoopbackSocket()
        defer { silent.stop() }
        let stun = try StunServer.loopback(silent.port)
        let waiting = meeting(try Pair().client, stun, for: .seconds(15))
        let pending = Task { [host] in try await waiting.invite(host) { _ in Data() } }
        try await Task.sleep(for: .milliseconds(50))
        let cancelled = ContinuousClock.now
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("A cancelled attempt met")
        } catch is CancellationError {}
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(1))
    }

    func testOnlyAReplySignedByThePairedHostForThisInvitationIsFollowed() async throws {
        let internet = try LoopbackInternet()
        let (pair, other) = try (Pair(), Pair())
        let elsewhere = try DirectEndpoint(.loopback, 40_000)
        let fingerprint = Data(repeating: 1, count: 32)
        let earlier = try DirectInvitation(by: pair.client, to: host, at: elsewhere, fingerprint: Data(repeating: 9, count: 32))
        let replies: [(String, DirectError, @Sendable (DirectInvitation) throws -> Data)] = [
            ("nothing", .invalidResponse, { _ in Data() }),
            ("an earlier invitation's reply", .untrustedPeer, { _ in
                try DirectAcceptance(of: earlier, by: pair.host, at: elsewhere, fingerprint: fingerprint).wire
            }),
            ("another host's reply", .untrustedPeer, { invitation in
                let theirs = try DirectInvitation(by: other.client, to: invitation.host, at: invitation.endpoint,
                                                  fingerprint: invitation.fingerprint)
                return try DirectAcceptance(of: theirs, by: other.host, at: elsewhere, fingerprint: fingerprint).wire
            }),
            ("a changed address", .untrustedPeer, { invitation in
                var wire = try DirectAcceptance(of: invitation, by: pair.host, at: elsewhere,
                                                fingerprint: fingerprint).wire
                wire[33] ^= 1
                return wire
            }),
            ("this device's own address", .invalidAddress, { invitation in
                try DirectAcceptance(of: invitation, by: pair.host, at: invitation.endpoint,
                                     fingerprint: fingerprint).wire
            }),
            ("an address off this internet", .invalidAddress, { invitation in
                try DirectAcceptance(of: invitation, by: pair.host, at: DirectEndpoint(XCTUnwrap(IPv4Address("8.8.8.8")), 40_000),
                                     fingerprint: fingerprint).wire
            })
        ]
        for (name, expected, reply) in replies {
            let ending = await Self.ending {
                try await meeting(pair.client, internet.stun).invite(host) { try reply(DirectInvitation(wire: $0)) }
            }
            guard case .failure(let error) = ending else {
                XCTFail("Followed \(name)")
                continue
            }
            XCTAssertEqual(error as? DirectError, expected, name)
        }
    }

    func testAHostRepliesOnlyToADeviceItCouldMeet() async throws {
        let internet = try LoopbackInternet()
        let pair = try Pair()
        let replied = OSAllocatedUnfairLock(initialState: 0)
        let away = try DirectInvitation(by: pair.client, to: host,
                                        at: DirectEndpoint(XCTUnwrap(IPv4Address("8.8.8.8")), 40_000),
                                        fingerprint: Data(repeating: 2, count: 32))
        let ending = await Self.ending {
            try await meeting(pair.host, internet.stun).accept(away) { _ in replied.withLock { $0 += 1 } }
        }
        assert(ending, endedWith: .invalidAddress)
        XCTAssertEqual(replied.withLock { $0 }, 0)
    }

    func testALoopbackServerNeverServesAnotherNetwork() async throws {
        let internet = try LoopbackInternet()
        let client = try Pair().client
        let ending = await Self.ending {
            try await meeting(client, internet.stun, from: .any).invite(host) { _ in Data() }
        }
        assert(ending, endedWith: .invalidAddress)
        XCTAssertEqual(internet.devices, 0)
    }
}
