import XCTest
@testable import DaylightDiscovery

final class AppleSignInTests: XCTestCase {
    private let secret = String(repeating: "0123456789abcdef", count: 4)

    func testChallengeIsTheLowercaseHexSHA256OfTheVerifiersCharacters() throws {
        // FIPS 180-2 test vectors.
        XCTAssertEqual(AppleProof.challenge(for: ""),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(AppleProof.challenge(for: "abc"),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(AppleProof.challenge(for: "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")

        let first = try XCTUnwrap(AppleProof.random())
        let second = try XCTUnwrap(AppleProof.random())
        for proof in [first, second] {
            XCTAssertTrue(AppleHex.isSecret(proof.verifier))
            XCTAssertTrue(AppleHex.isSecret(proof.challenge))
            XCTAssertEqual(proof.challenge, AppleProof.challenge(for: proof.verifier))
            XCTAssertFalse("\(proof)".contains(proof.verifier))
            XCTAssertFalse(String(reflecting: proof).contains(proof.verifier))
        }
        XCTAssertNotEqual(first.verifier, second.verifier)
    }

    func testSecretsAreExactly64LowercaseHexDigits() {
        XCTAssertTrue(AppleHex.isSecret(secret))
        XCTAssertEqual(AppleHex.encode([0x00, 0x0f, 0xa5, 0xff]), "000fa5ff")
        for value in ["", String(secret.dropLast()), secret + "0", secret.uppercased(), "g" + secret.dropFirst(),
                      " " + secret.dropFirst(), String(repeating: "é", count: 32)] {
            XCTAssertFalse(AppleHex.isSecret(value), value)
        }
    }

    func testOriginsAreHTTPSOrAnExplicitUnprivilegedLoopbackPort() throws {
        let accepted = [
            "https://example.org": "https://example.org",
            "https://Example.ORG/": "https://example.org",
            "HTTPS://example.org:443": "https://example.org",
            "https://example.org:8443": "https://example.org:8443",
            "http://127.0.0.1:54123": "http://127.0.0.1:54123"
        ]
        for (value, serialized) in accepted {
            let origin = try XCTUnwrap(AppleOrigin(XCTUnwrap(URL(string: value))), value)
            XCTAssertEqual(origin.serialized, serialized, value)
            XCTAssertEqual(origin.url(path: "/v1/auth/session")?.absoluteString, serialized + "/v1/auth/session")
        }
        for value in [
            "http://example.org:54123", "http://localhost:54123", "http://127.0.0.1", "http://127.0.0.1:80",
            "http://127.0.0.1:54123@example.org", "http://127.0.0.1.example.org:54123", "http://127.0.0.2:54123",
            "HTTP://127.0.0.1:54123", "https://user:pass@example.org", "https://user@example.org",
            "https://example.org:0", "https://example.org/v1", "https://example.org/?q",
            "https://example.org/#fragment", "file:///v1/auth/session", "app.daylight.mac://auth/apple",
            "https://exa%6Dple.org"
        ] {
            guard let url = URL(string: value) else { continue }
            XCTAssertNil(AppleOrigin(url), value)
        }
    }

    func testOpensOnlyApplesPageForAnAnonymousCodePostedToThisCoordinator() throws {
        let origin = try XCTUnwrap(AppleOrigin(XCTUnwrap(URL(string: "https://coordinator.example"))))
        let valid = page(fields())
        XCTAssertEqual(AppleAuthorization.page(valid, for: origin)?.absoluteString, valid)
        // Characters a coordinator may leave unencoded, an explicit empty
        // scope and the default port written out mean the same to Apple.
        let plain = "https://appleid.apple.com/auth/authorize?client_id=app.daylight.signin" +
            "&redirect_uri=https://coordinator.example/v1/auth/apple/callback" +
            "&response_type=code&response_mode=form_post&state=s1&nonce=n1"
        for accepted in [plain, page(fields() + [("scope", "")]),
                         page(fields(redirect: "https://COORDINATOR.example:443/v1/auth/apple/callback"))] {
            XCTAssertNotNil(AppleAuthorization.page(accepted, for: origin), accepted)
        }

        let pages = [
            "", "https://appleid.apple.com/auth/authorize", page(fields()) + "#state=other",
            page(fields() + [("padding", String(repeating: "a", count: AppleAuthorization.maximumLength))])
        ] + [
            "http://appleid.apple.com/auth/authorize", "https://appleid.apple.com.evil.example/auth/authorize",
            "https://evil.example/auth/authorize", "https://APPLEID.apple.com/auth/authorize",
            "https://appleid.apple.com:443/auth/authorize", "https://appleid.apple.com:8443/auth/authorize",
            "https://user@appleid.apple.com/auth/authorize", "https://appleid.apple.com/auth/authorize/",
            "https://appleid.apple.com/auth/token", "https://appleid.apple.com/auth/%61uthorize",
            "app.daylight.mac://appleid.apple.com/auth/authorize"
        ].map { page(fields(), base: $0) }
        for value in pages {
            XCTAssertNil(AppleAuthorization.page(value, for: origin), value)
        }

        let changes: [(String, String?)] = [
            ("response_type", "code id_token"), ("response_type", "token"), ("response_type", nil),
            ("response_mode", "query"), ("response_mode", "fragment"), ("response_mode", nil),
            ("redirect_uri", "https://evil.example/v1/auth/apple/callback"),
            ("redirect_uri", "http://coordinator.example/v1/auth/apple/callback"),
            ("redirect_uri", "https://coordinator.example:8443/v1/auth/apple/callback"),
            ("redirect_uri", "https://coordinator.example.evil.example/v1/auth/apple/callback"),
            ("redirect_uri", "https://coordinator.example/v1/auth/apple/callback?next=https://evil.example"),
            ("redirect_uri", "https://coordinator.example/v1/auth/apple/callback#fragment"),
            ("redirect_uri", "https://coordinator.example/v1/auth/apple/callback/"),
            ("redirect_uri", "https://user@coordinator.example/v1/auth/apple/callback"),
            ("redirect_uri", "app.daylight.mac://auth/apple"), ("redirect_uri", nil),
            ("client_id", ""), ("client_id", nil), ("state", ""), ("state", nil), ("state", "with space"),
            ("nonce", nil), ("nonce", String(repeating: "n", count: 513))
        ]
        for (name, value) in changes {
            var changed = fields().filter { $0.0 != name }
            if let value { changed.append((name, value)) }
            XCTAssertNil(AppleAuthorization.page(page(changed), for: origin), "\(name)=\(value ?? "<absent>")")
        }
        // A scope would share a name or email address. A repeated field could
        // read one way here and another way at Apple.
        for extra in [("scope", "name"), ("scope", "email"), ("scope", "name email"), ("state", "other"),
                      ("redirect_uri", "https://evil.example/v1/auth/apple/callback"), ("response_mode", "query")] {
            XCTAssertNil(AppleAuthorization.page(page(fields() + [extra]), for: origin), "\(extra)")
        }
    }

    func testACoordinatorOnThisMacMayUseAnyHTTPSCallbackHost() throws {
        let loopback = try XCTUnwrap(AppleOrigin(XCTUnwrap(URL(string: "http://127.0.0.1:54123"))))
        let accepted = page(fields(redirect: "https://daylight.test/v1/auth/apple/callback"))
        XCTAssertNotNil(AppleAuthorization.page(accepted, for: loopback))
        for redirect in ["http://127.0.0.1:54123/v1/auth/apple/callback", "https://daylight.test/v1/auth/apple/other",
                         "https://daylight.test/v1/auth/apple/callback?next=1"] {
            XCTAssertNil(AppleAuthorization.page(page(fields(redirect: redirect)), for: loopback), redirect)
        }
    }

    func testCallbacksAreAcceptedOnlyAtTheAppsExactAddress() throws {
        let ticket = secret
        XCTAssertEqual(callback("app.daylight.mac://auth/apple?ticket=\(ticket)"), .ticket(ticket))
        XCTAssertEqual(callback("app.daylight.mac://auth/apple?error=cancelled"), .cancelled)
        XCTAssertEqual(callback("app.daylight.mac://auth/apple?error=failed"), .failed)
        XCTAssertFalse("\(AppleCallback.ticket(ticket))".contains(ticket))
        XCTAssertFalse(String(reflecting: AppleCallback.ticket(ticket)).contains(ticket))

        for value in [
            "app.daylight.mac://auth/apple", "app.daylight.mac://auth/apple?",
            "APP.DAYLIGHT.MAC://auth/apple?ticket=\(ticket)", "app.daylight.macx://auth/apple?ticket=\(ticket)",
            "app.daylight://auth/apple?ticket=\(ticket)", "https://auth/apple?ticket=\(ticket)",
            "app.daylight.mac://AUTH/apple?ticket=\(ticket)", "app.daylight.mac://evil/apple?ticket=\(ticket)",
            "app.daylight.mac://auth.evil/apple?ticket=\(ticket)", "app.daylight.mac://auth:443/apple?ticket=\(ticket)",
            "app.daylight.mac://user@auth/apple?ticket=\(ticket)", "app.daylight.mac://auth/apple/?ticket=\(ticket)",
            "app.daylight.mac://auth/Apple?ticket=\(ticket)", "app.daylight.mac://auth/google?ticket=\(ticket)",
            "app.daylight.mac://auth/%61pple?error=failed", "app.daylight.mac:/auth/apple?ticket=\(ticket)",
            "app.daylight.mac:auth/apple?ticket=\(ticket)", "app.daylight.mac://auth/apple?ticket=\(ticket)#ticket",
            "app.daylight.mac://auth/apple?ticket=\(ticket)&ticket=\(ticket)",
            "app.daylight.mac://auth/apple?ticket=\(ticket)&error=failed",
            "app.daylight.mac://auth/apple?error=cancelled&ticket=\(ticket)",
            "app.daylight.mac://auth/apple?ticket=\(ticket.uppercased())",
            "app.daylight.mac://auth/apple?ticket=\(ticket.dropLast())",
            "app.daylight.mac://auth/apple?ticket=\(ticket)0",
            "app.daylight.mac://auth/apple?ticket=%30\(ticket.dropFirst())",
            "app.daylight.mac://auth/apple?Ticket=\(ticket)", "app.daylight.mac://auth/apple?token=\(ticket)",
            "app.daylight.mac://auth/apple?error=Cancelled",
            "app.daylight.mac://auth/apple?error=user_cancelled_authorize", "app.daylight.mac://auth/apple?error=failed&", "app.daylight.mac://auth/apple?error=failed&error=cancelled",
            "app.daylight.mac://auth/apple?code=abc&state=def"
        ] {
            XCTAssertNil(callback(value), value)
        }
    }

    // MARK: - Helpers

    private func fields(redirect: String = "https://coordinator.example/v1/auth/apple/callback") -> [(String, String)] {
        [("client_id", "app.daylight.signin"), ("redirect_uri", redirect), ("response_type", "code"),
         ("response_mode", "form_post"), ("state", String(repeating: "a1", count: 16)),
         ("nonce", String(repeating: "b2", count: 16))]
    }

    /// Encodes every field as a coordinator would, leaving only unreserved characters.
    private func page(_ fields: [(String, String)],
                      base: String = "https://appleid.apple.com/auth/authorize") -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz" +
                                          "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let query = fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
        }
        return base + "?" + query.joined(separator: "&")
    }

    private func callback(_ value: String) -> AppleCallback? {
        URL(string: value).flatMap(AppleCallback.init)
    }
}
