import Network
import XCTest
@testable import DaylightHosting

final class StunServerTests: XCTestCase {
    /// RFC 5769, section 2.2: a sample answer over IPv4 for 192.0.2.1:32853.
    private let sample = Data([
        0x01, 0x01, 0x00, 0x3C, 0x21, 0x12, 0xA4, 0x42, 0xB7, 0xE7, 0xA7, 0x01, 0xBC, 0x34, 0xD6, 0x86,
        0xFA, 0x87, 0xDF, 0xAE, 0x80, 0x22, 0x00, 0x0B, 0x74, 0x65, 0x73, 0x74, 0x20, 0x76, 0x65, 0x63,
        0x74, 0x6F, 0x72, 0x20, 0x00, 0x20, 0x00, 0x08, 0x00, 0x01, 0xA1, 0x47, 0xE1, 0x12, 0xA6, 0x43,
        0x00, 0x08, 0x00, 0x14, 0x2B, 0x91, 0xF5, 0x99, 0xFD, 0x9E, 0x90, 0xC3, 0x8C, 0x74, 0x89, 0xF9,
        0x2A, 0xF9, 0xBA, 0x53, 0xF0, 0x6B, 0xE7, 0xD7, 0x80, 0x28, 0x00, 0x04, 0xC0, 0x7D, 0x4C, 0x96
    ])
    private var binding: StunBinding { StunBinding(transaction: sample[8..<20]) }

    func testReadsTheStandardsOwnSampleAnswer() throws {
        let mapping = try XCTUnwrap(binding.mapping(in: sample))
        XCTAssertEqual(mapping.address, IPv4Address("192.0.2.1"))
        XCTAssertEqual(mapping.port, 32_853)
        // A slice reads the same.
        XCTAssertEqual(binding.mapping(in: (Data([7]) + sample).dropFirst())?.port, 32_853)
    }

    func testARequestIsAPlainBindingRequestWithItsOwnIdentifier() throws {
        let (first, second) = try (StunBinding().request, StunBinding().request)
        XCTAssertEqual(first.count, 20)
        XCTAssertEqual(first.prefix(8), Data([0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42]))
        XCTAssertNotEqual(first.suffix(12), second.suffix(12))
    }

    func testIgnoresAnythingButAWholeAnswerToThisRequest() throws {
        XCTAssertNil(try StunBinding().mapping(in: sample), "Another request's answer")
        // The message type, length, cookie and identifier must all match.
        for index in [0, 1, 2, 3, 4, 7, 8, 19] {
            var wrong = sample
            wrong[index] ^= 1
            XCTAssertNil(binding.mapping(in: wrong), "Byte \(index)")
        }
        for count in 0..<sample.count { XCTAssertNil(binding.mapping(in: sample.prefix(count)), "\(count) bytes") }
        XCTAssertNil(binding.mapping(in: sample + Data(count: 4)))

        // An answer without a usable address, or whose attribute overruns it.
        var other = sample
        other[41] = 0x02
        XCTAssertNil(binding.mapping(in: other), "Not an IPv4 address")
        var unrelated = sample
        unrelated[37] = 0x21
        XCTAssertNil(binding.mapping(in: unrelated), "No address")
        var overrun = sample
        overrun[38] = 0xFF
        XCTAssertNil(binding.mapping(in: overrun), "An attribute longer than the answer")
    }

    func testAnswersFilledWithNoiseAreReadSafely() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var noise = sample
            for _ in 0..<Int.random(in: 1...12) {
                noise[Int.random(in: 20..<sample.count)] = UInt8.random(in: 0...255, using: &generator)
            }
            _ = binding.mapping(in: noise)
        }
    }

    func testDevelopmentBuildsNameAServerExplicitly() {
        XCTAssertNil(StunServer.configured(in: [:]))
        for value in ["", "127.0.0.1", "127.0.0.1:0", "127.0.0.1:443", "127.0.0.1:65536", "127.0.0.1:3478:",
                      "127.0.0.1:+3478", ":3478", "stun:stun.example.com:3478", "https://example.com:3478",
                      "stun.example.com/x:3478", "[::1]:3478"] {
            XCTAssertNil(StunServer.configured(in: ["DAYLIGHT_STUN": value]), value)
        }
        let server = StunServer.configured(in: ["DAYLIGHT_STUN": "stun.example.com:3478"])
        XCTAssertEqual(server?.name, "stun.example.com")
        XCTAssertEqual(server?.port, 3478)
        XCTAssertEqual(server?.isLoopback, false)
        XCTAssertEqual(StunServer.configured(in: ["DAYLIGHT_STUN": "127.0.0.1:3478"])?.isLoopback, true)
        XCTAssertFalse(StunServer.cloudflare.isLoopback)
    }

    func testANameNeverLeadsBackToThisMacOrItsNetwork() async throws {
        let loopback = try XCTUnwrap(StunServer.configured(in: ["DAYLIGHT_STUN": "127.0.0.1:3478"]))
        let resolved = try await loopback.resolve()
        XCTAssertEqual(resolved, try DirectEndpoint(.loopback, 3478))
        for name in ["localhost", "192.168.1.1", "10.0.0.1", "0.0.0.0"] {
            let server = try XCTUnwrap(StunServer.configured(in: ["DAYLIGHT_STUN": "\(name):3478"]))
            do {
                _ = try await server.resolve()
                XCTFail("Used \(name)")
            } catch { XCTAssertEqual(error as? DirectError, .network, name) }
        }
    }
}
