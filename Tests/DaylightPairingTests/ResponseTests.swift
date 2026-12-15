import XCTest
@testable import DaylightPairing

final class ResponseTests: XCTestCase {
    func testRejectsAmbiguousAndMalformedResponses() {
        for xml in [
            "<root status_code=\"200\"><uniqueid>a</uniqueid><uniqueid>b</uniqueid></root>",
            "<root status_code=\"200\"><uniqueid><key>a</key></uniqueid></root>",
            "<root status_code=\"200\" xmlns=\"urn:test\"><uniqueid>a</uniqueid></root>",
            "<root status_code=\"200\"><App><ID>1</ID><ID>2</ID></App></root>",
            "<!DOCTYPE root [<!ENTITY x 'yes'>]><root status_code=\"200\">&x;</root>",
            "<root status_code=\"200\"></root>junk",
            "<root/>", "<root status_code=\"200\">", "<root status_code=\"500\"/>"
        ] {
            XCTAssertThrowsError(try SunshineResponse(Data(xml.utf8)), xml)
        }
    }

    func testValidatesDesktopAndSession() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <root status_code="200">
          <App><ID>1</ID><AppTitle>Steam</AppTitle></App>
          <App><ID>1234567890</ID><AppTitle>Desktop</AppTitle></App>
          <resume>1</resume><sessionUrl0>rtspenc://[::1]:34567</sessionUrl0>
        </root>
        """
        let response = try SunshineResponse(Data(xml.utf8))
        XCTAssertEqual(try response.desktopID(), 1234567890)
        XCTAssertEqual(try response.sessionURL(resumed: true), "rtspenc://[::1]:34567")
        XCTAssertThrowsError(try response.sessionURL(resumed: false))
        let duplicate = xml.replacingOccurrences(of: "Steam", with: "desktop")
        XCTAssertThrowsError(try SunshineResponse(Data(duplicate.utf8)).desktopID())
    }

    func testRejectsIncompleteAndUnboundedHTTP() throws {
        for message in ["302 Found", "200 OK\r\nContent-Length: 42",
                        "200 OK\r\nContent-Length: 10000000", "200 OK\r\nContent-Length: 1\r\nContent-Length: 1"] {
            var response = HTTPResponse()
            XCTAssertThrowsError(try response.receive(Data("HTTP/1.1 \(message)\r\n\r\nx".utf8), end: true))
        }
        var response = HTTPResponse()
        XCTAssertNil(try response.receive(Data("HTTP/1.1 200 OK\r\nCont".utf8), end: false))
        XCTAssertNil(try response.receive(Data("ent-Length: 3\r\n\r\nxy".utf8), end: false))
        XCTAssertEqual(try response.receive(Data("z".utf8), end: false), Data("xyz".utf8))
    }
}
