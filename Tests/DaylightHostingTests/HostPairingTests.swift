import DaylightPairing
import Foundation
import Security
import XCTest
@testable import DaylightHosting

final class HostPairingTests: XCTestCase {
    private let clientID = "test-client"
    private let block = String(repeating: "ab", count: 16)

    private func request(_ client: ClientCredentials) -> [String: String] {
        let certificate = client.certificate.map { String(format: "%02x", $0) }.joined()
        return ["uniqueid": clientID, "phrase": "getservercert",
                "salt": block, "clientcert": certificate]
    }

    private func assertFailure<T>(_ expected: HostPairing.Failure, _ call: @autoclosure () throws -> T,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try call(), file: file, line: line) { error in
            XCTAssertEqual(error as? HostPairing.Failure, expected, file: file, line: line)
        }
    }

    func testPendingDecisionAndInvalidProofCannotPublishSavedPermissions() throws {
        let storage = MemoryHostIdentityStorage()
        let host = try HostPairing(store: HostIdentityStore(storage: storage))
        let request = request(try .generate())
        let held = try XCTUnwrap(host.waitForPIN(request, queue: .main))
        held.start { XCTAssertTrue($0.contains("<plaincert>")) }
        let id = try XCTUnwrap(host.pending).id
        let invalid = HostAccess(connections: true, sharing: SharingPermissions(rawValue: 0x80))
        assertFailure(.invalid, try host.decide(id, pin: "1234", access: invalid))
        XCTAssertEqual(host.pending?.id, id)
        try host.decide(id, pin: "1234", access: .review)
        XCTAssertTrue(host.accessList.permissions.isEmpty)
        XCTAssertTrue(try HostIdentityStore(storage: storage).accessList().permissions.isEmpty)
        let malformed = ["uniqueid": clientID, "clientchallenge": "invalid"]
        assertFailure(.invalid, try host.handle(malformed, peerDER: nil))
        XCTAssertNil(host.verifying)
        XCTAssertNil(host.lastPairedRequest)
        XCTAssertTrue(host.pairedCertificates.isEmpty)
        XCTAssertEqual(try HostIdentityStore(storage: storage).accessList(), host.accessList)
    }

    func testFailedSaveLeavesBlockedDeviceBlockedAndRevokeRemovesItsAccess() throws {
        let storage = MemoryHostIdentityStorage()
        let manager = HostIdentityStore(storage: storage)
        var initial = try manager.loadOrCreate()
        let certificate = try ClientCredentials.certificateDER(ClientCredentials.generate().certificate)
        initial.trusted = [certificate]
        initial.permissions = [certificate: .review]
        try manager.save(initial)
        let host = try HostPairing(store: HostIdentityStore(storage: storage))
        storage.fail(.replace)
        XCTAssertThrowsError(try host.updateAccess([certificate: .all], expected: initial.accessList))
        XCTAssertEqual(host.accessList, initial.accessList)
        XCTAssertEqual(try manager.accessList(), initial.accessList)
        storage.fail(nil)
        let updated = try host.updateAccess([certificate: .all], expected: initial.accessList)
        XCTAssertEqual(updated.permissions, [certificate: .all])
        XCTAssertThrowsError(try host.updateAccess(initial.permissions, expected: initial.accessList))
        XCTAssertEqual(try manager.accessList(), updated)
        try host.revoke(certificate)
        XCTAssertTrue(host.accessList.permissions.isEmpty)
        XCTAssertTrue(host.accessList.certificates.isEmpty)
        XCTAssertEqual(try manager.accessList(), host.accessList)
    }

    func testOnlyCompleteInitialMessagesCanWaitForAnOperator() throws {
        let host = try HostPairing()
        let query = request(try ClientCredentials.generate())
        for key in ["uniqueid", "salt", "phrase", "clientcert"] {
            var missing = query
            missing.removeValue(forKey: key)
            XCTAssertNil(host.waitForPIN(missing, queue: .main))
        }
        var mixed = query
        mixed["clientchallenge"] = block
        XCTAssertNil(host.waitForPIN(mixed, queue: .main))
        XCTAssertNil(host.pending)

        let pending = try XCTUnwrap(host.waitForPIN(query, queue: .main))
        var replies = [String]()
        pending.start { replies.append($0) }
        let token = try XCTUnwrap(host.pending).id
        XCTAssertNil(host.waitForPIN(query, queue: .main))
        assertFailure(.busy, try host.approve(pin: "1234"))
        host.cancelPending(clientID: "different")
        XCTAssertEqual(host.pending?.id, token)
        host.cancelPending(clientID: clientID)
        XCTAssertNil(host.pending)
        XCTAssertEqual(replies, [#"<root status_code="200"><paired>0</paired></root>"#])
        assertFailure(.denied, try host.decide(token, pin: "1234"))
        let next = try XCTUnwrap(host.waitForPIN(query, queue: .main))
        next.start { _ in XCTFail("A disconnected client received a reply") }
        pending.cancel()
        XCTAssertNotNil(host.pending)
        next.cancel()
        XCTAssertNil(host.pending)
    }

    func testPairingFollowsSourceAcrossRequestsEvenWhenClientIDsMatch() throws {
        let host = try HostPairing()
        let query = request(try ClientCredentials.generate())
        let first = try XCTUnwrap(HostSource("10.2.3.4"))
        let other = try XCTUnwrap(HostSource("10.2.3.5"))
        let pending = try XCTUnwrap(host.waitForPIN(query, queue: .main, source: first))
        pending.start { XCTAssertTrue($0.contains("<plaincert>")) }
        let initial = try XCTUnwrap(host.pending)
        XCTAssertEqual(initial.address, "10.2.3.4")
        host.cancelPending(clientID: clientID, source: other)
        XCTAssertEqual(host.pending, initial)
        try host.decide(initial.id, pin: "1234")
        let challenge = ["uniqueid": clientID, "clientchallenge": block]
        assertFailure(.busy, try host.handle(challenge, peerDER: nil, source: other))
        host.cancelPending(clientID: clientID, source: other)
        XCTAssertTrue(try host.handle(challenge, peerDER: nil, source: first).contains("<challengeresponse>"))
        host.cancelPending(clientID: clientID, source: first)
        let next = try XCTUnwrap(host.waitForPIN(query, queue: .main, source: other))
        next.start { _ in }
        XCTAssertEqual(host.pending?.address, "10.2.3.5")
        next.cancel()
    }

    func testFailedCertificateReplyReleasesOnlyItsOwnAttempt() throws {
        let host = try HostPairing()
        let query = request(try ClientCredentials.generate())
        let pending = try XCTUnwrap(host.waitForPIN(query, queue: .main))
        pending.start { XCTAssertTrue($0.contains("<plaincert>")) }
        try host.decide(XCTUnwrap(host.pending).id, pin: "1234")
        XCTAssertNil(host.pending)
        assertFailure(.busy, try host.approve(pin: "4567"))
        pending.cancel()
        try host.approve(pin: "4567")
        pending.cancel()
        XCTAssertTrue(try host.handle(query, peerDER: nil).contains("<plaincert>"))
        XCTAssertTrue(host.pairedCertificates.isEmpty)
    }

    func testRepeatedDeclinesAreRateLimitedWithNoTrustChanges() throws {
        var now = ContinuousClock.now
        let host = try HostPairing(now: { now })
        let query = request(try ClientCredentials.generate())
        for _ in 0..<5 {
            let hold = try XCTUnwrap(host.waitForPIN(query, queue: .main))
            hold.start { _ in }
            try host.decide(XCTUnwrap(host.pending).id, pin: nil)
        }
        XCTAssertNil(host.waitForPIN(query, queue: .main))
        XCTAssertTrue(host.pairedCertificates.isEmpty)
        now = now.advanced(by: .seconds(60))
        XCTAssertNotNil(host.waitForPIN(query, queue: .main))
    }

    func testApprovalExpiresAndRateLimitSurvivesReset() throws {
        var now = ContinuousClock.now
        let host = try HostPairing(now: { now })
        for pin in ["123", "00000", "1a23", "１２３４", "012\n"] {
            assertFailure(.invalid, try host.approve(pin: pin))
        }
        try host.approve(pin: "0012")
        assertFailure(.busy, try host.approve(pin: "4567"))
        now = now.advanced(by: .seconds(120))
        assertFailure(.expired, try host.handle([:], peerDER: nil))
        for _ in 0..<5 {
            try host.approve(pin: "1234")
            host.reset()
        }
        assertFailure(.rateLimited, try host.approve(pin: "1234"))
        now = now.advanced(by: .seconds(60))
        try host.approve(pin: "1234")
    }

    func testApprovalIsSingleUseAndCannotBeClaimedByAnotherClient() throws {
        let host = try HostPairing()
        let client = try ClientCredentials.generate()
        let first = request(client)
        let der = try ClientCredentials.certificateDER(client.certificate)
        XCTAssertNotEqual(host.id, client.id)
        assertFailure(.denied, try host.handle(first, peerDER: nil))
        try host.approve(pin: "0012")
        let response = try host.handle(first, peerDER: nil)
        XCTAssertTrue(response.contains("<plaincert>"))
        XCTAssertFalse(host.permitsTLS(der))
        host.cancelPending(clientID: "another")
        assertFailure(.busy, try host.handle(["uniqueid": "another", "clientchallenge": block], peerDER: nil))
        assertFailure(.invalid, try host.handle(first, peerDER: nil))
        assertFailure(.denied, try host.handle(first, peerDER: nil))
        try host.approve(pin: "1234")
        _ = try host.handle(first, peerDER: nil)
        host.cancelPending(clientID: clientID)
        assertFailure(.denied, try host.handle(first, peerDER: nil))
        XCTAssertFalse(host.isTrusted(der))
    }

    func testMalformedRequestsNeverAdvanceTheExchange() throws {
        let host = try HostPairing()
        let first = request(try ClientCredentials.generate())
        for invalid in [["salt": String(repeating: "Z", count: 32)],
                        ["clientcert": "ff"], ["clientcert": "abb"],
                        ["clientchallenge": block], ["phrase": "pairchallenge"]] {
            try host.approve(pin: "1234")
            let query = first.merging(invalid) { _, replacement in replacement }
            assertFailure(.invalid, try host.handle(query, peerDER: nil))
            assertFailure(.denied, try host.handle(first, peerDER: nil))
        }
    }

    func testUnverifiedClientCannotAdvanceOverTLSOrCompleteWithAnInvalidProof() throws {
        let host = try HostPairing()
        let client = try ClientCredentials.generate()
        let der = try ClientCredentials.certificateDER(client.certificate)
        let first = request(client)
        try host.approve(pin: "1234")
        assertFailure(.denied, try host.handle(first, peerDER: der))

        var previous: String?
        for _ in 0..<2 {
            try host.approve(pin: "1234")
            _ = try host.handle(first, peerDER: nil)
            let challenge = try host.handle(["uniqueid": clientID, "clientchallenge": block], peerDER: nil)
            XCTAssertNotEqual(challenge, previous)
            previous = challenge
            _ = try host.handle(["uniqueid": clientID, "serverchallengeresp": block + block], peerDER: nil)
            let invalidSignature = String(repeating: "00", count: 256)
            let proof = ["uniqueid": clientID, "clientpairingsecret": block + invalidSignature]
            assertFailure(.denied, try host.handle(proof, peerDER: nil))
            XCTAssertFalse(host.permitsTLS(der))
            assertFailure(.denied, try host.handle(["uniqueid": clientID, "phrase": "pairchallenge"], peerDER: der))
            XCTAssertFalse(host.isTrusted(der))
        }
    }
}
