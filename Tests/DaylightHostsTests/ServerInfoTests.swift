import Foundation
import XCTest
@testable import DaylightHosts

final class ServerInfoTests: XCTestCase {
    func testPublicResponse() throws {
        let data = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <root status_code="200">
          <hostname>  Büro &amp; Lab  </hostname>
          <appversion>7.1.431.0</appversion>
          <uniqueid> f83c753a-524d-43bb-8c3b-cd5fb05bc241 </uniqueid>
          <HttpsPort>47984</HttpsPort><ExternalPort>47989</ExternalPort>
          <PairStatus>0</PairStatus><state>SUNSHINE_SERVER_FREE</state>
        </root>
        """.utf8)
        XCTAssertEqual(try ServerInfo.parse(data),
                       ServerInfo(id: "f83c753a-524d-43bb-8c3b-cd5fb05bc241", name: "Büro & Lab"))
    }

    func testMissingOrBlankName() throws {
        for name in ["", "<hostname/>", "<hostname>  \n </hostname>"] {
            let xml = #"<root status_code="200"><uniqueid>pc-1</uniqueid>\#(name)</root>"#
            XCTAssertEqual(try ServerInfo.parse(Data(xml.utf8)), ServerInfo(id: "pc-1", name: ""))
        }
    }

    func testRequiresSuccessfulRootAndDirectUnambiguousFields() {
        let id = "<uniqueid>pc-1</uniqueid>"
        for xml in [
            "", "not XML", "<root>\(id)</root>", "<root status_code='400'>\(id)</root>",
            "<html status_code='200'>\(id)</html>", "<root status_code='200'>\(id)",
            "<root status_code='200'>\(id)</root>trailing",
            "<root status_code='200'><child>\(id)</child></root>",
            "<root status_code='200'>\(id)\(id)</root>",
            "<root status_code='200'>\(id)<hostname/><hostname/></root>",
            "<root status_code='200'>\(id)<hostname><name>Bad</name></hostname></root>",
            "<root status_code='200'>\(id)<hostname>pc&#x202E;name</hostname></root>",
            "<root status_code='200'>\(id)<hostname>\(String(repeating: "x", count: 257))</hostname></root>",
            "<root status_code='200'><hostname>Missing ID</hostname></root>"
        ] {
            XCTAssertThrowsError(try ServerInfo.parse(Data(xml.utf8)), xml)
        }
    }

    func testRejectsUnusableIDsAndOversizedData() {
        for value in ["", "  \n ", "---", "00000000-0000-0000-0000-000000000000", "abc def",
                      "abc<child/>", "a&#10;b", "pc/1", String(repeating: "x", count: 129)] {
            let xml = "<root status_code='200'><uniqueid>\(value)</uniqueid></root>"
            XCTAssertThrowsError(try ServerInfo.parse(Data(xml.utf8)), value)
        }
        XCTAssertThrowsError(try ServerInfo.parse(Data(repeating: 65, count: 65537))) { error in
            XCTAssertEqual(error as? HostError, .responseTooLarge)
        }
    }

    func testRejectsDocumentTypesAndEntityDeclarations() {
        let alternate = "<?xml version='1.0' encoding='UTF-7'?><root status_code='200'><uniqueid>pc</uniqueid></root>"
        XCTAssertThrowsError(try ServerInfo.parse(Data(alternate.utf8)))
        for declaration in ["<!DOCTYPE root>", "<!DOCTYPE root [<!ENTITY id 'pc'>]>",
                            "<!DOCTYPE root SYSTEM 'urn:blocked'>"] {
            let xml = declaration + "<root status_code='200'><uniqueid>pc</uniqueid></root>"
            XCTAssertThrowsError(try ServerInfo.parse(Data(xml.utf8)))
            XCTAssertThrowsError(try ServerInfo.parse(XCTUnwrap(xml.data(using: .utf16))))
        }
    }
}
