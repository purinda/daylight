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
