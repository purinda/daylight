import DaylightHosts
import XCTest
import os
@testable import DaylightPairing

/// Simulate a resolved Bonjour name at the HTTP boundary. Private addresses
/// here are fixture data. No DNS resolution or network connection occurs.
final class DiscoveredHostTests: XCTestCase {
    private struct Fixture: Sendable {
        let id = UUID()
        var marker = true
        var busy = false
        var input: String?
        var launchStatus = 200
        var connectedIP = "192.168.5.7"
        var declaredIP = "192.168.5.7"
        var streamURL = "rtspenc://192.168.5.7:48010"
        var ticketIP = "192.168.5.7"
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let launchID = OSAllocatedUnfairLock(initialState: String?.none)

        func client() throws -> SunshineSessionClient {
            let store = MemoryStore()
            let identity = try ClientCredentials.generate()
            let der = try ClientCredentials.certificateDER(identity.certificate)
            store.save(Pairing(client: identity, serverDER: der), for: id)
            return SunshineSessionClient(store: store) { [self] http, path, query, _ in
                requests.withLock { $0.append(http.endpoint.host + path) }
                let secure = http.trust != nil
                let fields: String
                switch path {
                case "/serverinfo":
                    let ip = secure ? declaredIP : "10.1.2.3"
                    // Even an anonymous lookup claiming to be Daylight cannot
                    // change a Sunshine connection or select a new destination.
                    let version = !secure || marker ? "<DaylightHostVersion>1</DaylightHostVersion>" : ""
                    fields = """
                    <uniqueid>\(id)</uniqueid><HttpsPort>47984</HttpsPort><PairStatus>1</PairStatus>
                    <appversion>7.1.431.-1</appversion><ServerCodecModeSupport>1</ServerCodecModeSupport>
                    <currentgame>\(busy ? 1 : 0)</currentgame><state>SUNSHINE_SERVER_\(busy ? "BUSY" : "FREE")</state>
                    <LocalIP>\(ip)</LocalIP>\(version)
                    """
                case "/applist":
                    fields = "<App><AppTitle>Desktop</AppTitle><ID>1</ID></App>"
                case "/launch", "/resume":
                    let uuid = try XCTUnwrap(query.split(separator: "&").first { $0.hasPrefix("uuid=") })
                    launchID.withLock { $0 = String(uuid.dropFirst(5)) }
                    let flag = path == "/launch" ? "gamesession" : "resume"
                    let inputField = input.map { "<DaylightInput>\($0)</DaylightInput>" } ?? ""
                    fields = "<\(flag)>1</\(flag)><sessionUrl0>\(streamURL)</sessionUrl0>\(inputField)"
                case "/daylight-share":
                    let uuid = try XCTUnwrap(launchID.withLock { $0 })
                    XCTAssertEqual(query, "version=1&launch=\(uuid)&destination=macDownloads")
                    let ticket = Data(repeating: 3, count: 32).base64EncodedString()
                    fields = "<version>1</version><port>49110</port><launch>\(uuid)</launch><binding>\(ticket)</binding>"
                default:
                    XCTFail("Unexpected request")
                    throw SessionError.invalidResponse
                }
                let ip = path == "/daylight-share" ? ticketIP : connectedIP
                let status = path == "/launch" || path == "/resume" ? launchStatus : 200
                return SunshineHTTP.Reply(body: Data("<root status_code=\"\(status)\">\(fields)</root>".utf8),
                                          authenticatedPeer: secure ? DaylightIPv4(ip) : nil)
            }
        }

        func launch(_ client: SunshineSessionClient) async throws -> StreamLaunch {
            let endpoint = try HostEndpoint(host: "studio.local", port: 51234)
            return try await client.launchDesktop(id: id, endpoint: endpoint, width: 1280,
                                                  height: 720, fps: 60, bitrateKbps: 15_000)
        }
    }

    func testLaunchResumeAndSharingStayOnTheVerifiedPeerWithoutResolvingTheNameAgain() async throws {
        for resume in [false, true] {
            let fixture = Fixture(busy: resume)
            let client = try fixture.client()
            let original = await client.pairingStatus(id: fixture.id)
            XCTAssertEqual(original, .paired)
            let launch = try await fixture.launch(client)
            let observed = await client.pairingStatus(id: fixture.id)
            XCTAssertEqual(observed, .daylight)
            let request = try XCTUnwrap(launch.sharingRequest)
            let peer = request.endpoint
            XCTAssertEqual(peer.host, fixture.connectedIP)
            XCTAssertEqual(peer.port, 51234)
            XCTAssertEqual(launch.host, peer.host)
            let ticket = try await client.sharingInvitation(for: request)
            XCTAssertEqual(ticket.address.literal, peer.host)
            let requests = fixture.requests.withLock { $0 }
            XCTAssertEqual(requests.prefix(2), ["studio.local/serverinfo", "studio.local/serverinfo"])
            XCTAssertTrue(requests.dropFirst(2).allSatisfy { $0.hasPrefix(peer.host + "/") })
            XCTAssertTrue(requests.contains(peer.host + (resume ? "/resume" : "/launch")))
            XCTAssertEqual(requests.last, peer.host + "/daylight-share")
        }
    }

    func testUnmarkedSunshineKeepsTheOriginalHostname() async throws {
        let fixture = Fixture(marker: false, input: "0", streamURL: "rtsp://10.1.2.4:48010")
        let launch = try await fixture.launch(fixture.client())
        XCTAssertTrue(launch.inputAllowed)
        XCTAssertNil(launch.sharingRequest)
        XCTAssertEqual(launch.host, "studio.local")
        XCTAssertTrue(fixture.requests.withLock { $0 }.allSatisfy { $0.hasPrefix("studio.local/") })
    }

    func testOnlyVerifiedDaylightCanSignalViewOnlyOnLaunchOrResume() async throws {
        for resume in [false, true] {
            for value in ["0", "1", nil] {
                let fixture = Fixture(busy: resume, input: value)
                let launch = try await fixture.launch(fixture.client())
                XCTAssertEqual(launch.inputAllowed, value != "0")
                XCTAssertNotNil(launch.sharingRequest)
            }
        }
        let malformed = Fixture(input: "unknown")
        do {
            _ = try await malformed.launch(malformed.client())
            XCTFail("An invalid host policy must not enable input")
        } catch let error as StartupFailure {
            XCTAssertEqual(error.cause, .invalidResponse)
        }
    }

    func testDeviceAccessGuidanceRequiresAuthenticatedDaylightRejection() async throws {
        for (resume, status, advice) in [
            (false, 403, "Check Paired Devices and the allowed IP address on Studio."),
            (true, 403, "Check Paired Devices and the allowed IP address on Studio."),
            (false, 409, "Another device is connected. Wait for it to disconnect and try again."),
            (true, 409, "The session changed or another device is connected. Try connecting again when the desktop is available.")
        ] {
            for marker in [false, true] {
                let fixture = Fixture(marker: marker, busy: resume, launchStatus: status)
                do {
                    _ = try await fixture.launch(fixture.client())
                    XCTFail("Rejected launch unexpectedly succeeded")
                } catch let failure as StartupFailure {
                    XCTAssertEqual(failure.step, resume ? .resume : .launch)
                    XCTAssertEqual(failure.cause, .rejected(status))
                    // An obsolete local label and the anonymous lookup must
                    // never make an ordinary Sunshine 403 look like Daylight.
                    let hint = failure.daylightRecovery(on: "Studio", pairing: marker ? .paired : .daylight)
                    XCTAssertEqual(hint, marker ? advice : nil)
                }
            }
        }
        let offline = StartupFailure(step: .lookup, cause: .network(.ECONNREFUSED))
        XCTAssertNil(offline.daylightRecovery(on: "Studio", pairing: .paired))
        XCTAssertEqual(offline.daylightRecovery(on: "Studio", pairing: .daylight),
                       "Start hosting in Daylight on Studio and try again.")
    }

    func testMismatchedMissingAndNonLANAddressesCannotLaunch() async throws {
        for ip in ["192.168.5.9", "127.0.0.1", "192.0.2.90", "::1"] {
            let fixture = Fixture(connectedIP: ip, declaredIP: ip == "192.168.5.9" ? "192.168.5.7" : ip)
            do {
                _ = try await fixture.launch(fixture.client())
                XCTFail("Launched on an unverified route")
            } catch { XCTAssertEqual(error as? SessionError, .invalidResponse) }
            XCTAssertEqual(fixture.requests.withLock { $0.count }, 2)
        }
    }

    func testDaylightCannotRedirectOrDowngradeTheStream() async throws {
        for url in ["rtspenc://192.168.5.10:48010", "rtsp://192.168.5.7:48010"] {
            let fixture = Fixture(streamURL: url)
            do {
                _ = try await fixture.launch(fixture.client())
                XCTFail("Accepted a redirected stream")
            } catch let error as StartupFailure {
                XCTAssertEqual(error.step, .launch)
                XCTAssertEqual(error.cause, .invalidResponse)
            }
        }
    }

    func testTicketFromAnotherSocketAddressIsRejected() async throws {
        let fixture = Fixture(ticketIP: "192.168.5.8")
        let client = try fixture.client()
        let launch = try await fixture.launch(client)
        let request = try XCTUnwrap(launch.sharingRequest)
        do {
            _ = try await client.sharingInvitation(for: request)
            XCTFail("Trusted a ticket from a different address")
        } catch { XCTAssertEqual(error as? SessionError, .invalidResponse) }
    }
}
