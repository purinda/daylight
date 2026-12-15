import Foundation

/// Unauthenticated metadata from the selected computer.
public struct ServerInfo: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    static let maximumBytes = 64 * 1024

    static func parse(_ data: Data) throws -> ServerInfo {
        guard data.count <= maximumBytes else { throw HostError.responseTooLarge }

        // Sunshine sends UTF-8 without a DTD. Exclude declarations before parsing
        // so even internal entity expansion cannot amplify a small response.
        guard !data.contains(0), let xml = String(data: data, encoding: .utf8),
              hasSupportedEncoding(xml),
              data.range(of: Data("<!DOCTYPE".utf8)) == nil,
              let document = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
              document.dtd == nil, let root = document.rootElement(),
              root.name == "root", root.uri == nil,
              root.attribute(forName: "status_code")?.stringValue == "200" else {
            throw HostError.invalidResponse
        }

        func field(_ key: String) throws -> String {
            let matches = root.elements(forName: key)
            guard let element = matches.first else { return "" }
            guard matches.count == 1, element.uri == nil,
                  (element.children ?? []).allSatisfy({ $0.kind == .text }) else {
                throw HostError.invalidResponse
            }
            return (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let id = try field("uniqueid")
        guard id.utf8.count <= 128, id.contains(where: { $0.isLetter || $0.isNumber }),
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
              id != "00000000-0000-0000-0000-000000000000" else {
            throw HostError.invalidResponse
        }

        let name = try field("hostname")
        guard name.utf8.count <= 256,
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw HostError.invalidResponse
        }
        return ServerInfo(id: id, name: name)
    }

    private static func hasSupportedEncoding(_ xml: String) -> Bool {
        // XMLDocument honours an encoding override even on otherwise valid UTF-8.
        let declaration = xml.prefix { $0 != ">" }
        guard declaration.contains("<?xml"), declaration.contains("encoding") else { return true }
        return declaration.range(of: #"encoding\s*=\s*['"]utf-?8['"]"#,
                                 options: [.regularExpression, .caseInsensitive]) != nil
    }
}
