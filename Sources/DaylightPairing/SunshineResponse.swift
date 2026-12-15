import Foundation

/// The Sunshine control protocol consists of scalar fields and repeated App records.
struct SunshineResponse {
    let fields: [String: String]
    let apps: [[String: String]]

    init(_ data: Data) throws {
        // Reject DTDs before parsing to exclude entity expansion, including
        // documents which try to override the expected UTF-8 encoding.
        guard !data.contains(0), let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE") else { throw SessionError.invalidResponse }
        let declaration = xml.prefix { $0 != ">" }
        if declaration.contains("<?xml"), declaration.contains("encoding"),
           declaration.range(of: #"encoding\s*=\s*['"]utf-?8['"]"#,
                             options: [.regularExpression, .caseInsensitive]) == nil {
            throw SessionError.invalidResponse
        }
        let parser = XMLParser(data: data)
        let reader = Reader()
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), parser.parserError == nil, reader.complete, let status = reader.status else {
            throw SessionError.invalidResponse
        }
        switch status {
        case "200": break
        case "401": throw SessionError.unauthorized
        case "408": throw SessionError.pinExpired
        case "409": throw SessionError.pairingBusy
        default:
            guard let code = Int(status), (100...599).contains(code) else { throw SessionError.invalidResponse }
            throw SessionError.rejected(code)
        }
        fields = reader.fields
        apps = reader.apps
    }

    func checkHost(_ id: UUID, authenticated: Bool) throws -> Int {
        guard let value = fields["uniqueid"], let uuid = UUID(uuidString: value),
              let port = UInt16(fields["HttpsPort"] ?? ""), port != 0 else { throw SessionError.invalidResponse }
        guard uuid == id else { throw SessionError.changedHost }
        if authenticated, fields["PairStatus"] != "1" { throw SessionError.unauthorized }
        return Int(port)
    }

    func appVersion() throws -> String {
        guard let version = fields["appversion"], version.utf8.count <= 64 else { throw SessionError.invalidResponse }
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4, let major = Int32(components[0]), major >= 7,
              components.allSatisfy({ Int32($0) != nil }) else { throw SessionError.invalidResponse }
        return version
    }

    func desktopID() throws -> Int32 {
        var result: Int32?
        var ids = Set<Int32>()
        for app in apps {
            guard let name = app["AppTitle"], let id = Int32(app["ID"] ?? ""), id > 0,
                  ids.insert(id).inserted else { throw SessionError.invalidResponse }
            if name.caseInsensitiveCompare("Desktop") == .orderedSame {
                guard result == nil else { throw SessionError.noDesktop }
                result = id
            }
        }
        guard let result else { throw SessionError.noDesktop }
        return result
    }

    func sessionURL(resumed: Bool) throws -> String? {
        guard fields[resumed ? "resume" : "gamesession"] == "1" else { throw SessionError.launchFailed }
        guard let url = fields["sessionUrl0"] else { return nil }
        guard url.utf8.count <= 255, url.utf8.allSatisfy({ (33...126).contains($0) }),
              let parts = URLComponents(string: url), ["rtsp", "rtspenc"].contains(parts.scheme),
              let host = parts.host, !host.isEmpty, let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, parts.path.isEmpty,
              parts.query == nil, parts.fragment == nil else { throw SessionError.invalidResponse }
        return url
    }
}

private final class Reader: NSObject, XMLParserDelegate {
    var status: String?
    var complete = false
    var fields = [String: String]()
    var apps = [[String: String]]()
    private var inApp = false
    private var text: String?

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard (namespaceURI ?? "").isEmpty, !complete, text == nil else { return parser.abortParsing() }
        if status == nil {
            guard name == "root", let code = attributes["status_code"] else { return parser.abortParsing() }
            status = code
        } else if name == "App" && !inApp {
            apps.append([:])
            inApp = true
        } else {
            text = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if text != nil {
            text?.append(string)
        } else if !string.allSatisfy(\.isWhitespace) {
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let string = String(data: data, encoding: .utf8) else { return parser.abortParsing() }
        self.parser(parser, foundCharacters: string)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if let text {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let old = inApp ? apps[apps.count - 1].updateValue(value, forKey: name)
                            : fields.updateValue(value, forKey: name)
            if old != nil { parser.abortParsing() }
            self.text = nil
        } else if inApp {
            inApp = false
        } else {
            complete = true
        }
    }
}
