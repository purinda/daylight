import Foundation

struct SSHCommand: Sendable {
    static let bootstrap = #"python3 -u -c 'import sys; s=sys.stdin.buffer; n=int(s.readline(16)); exec(compile(s.read(n),"<daylight_clipboard>","exec"))'"#

    let arguments: [String]

    init(host: String, user: String) throws {
        guard Self.validHost(host) else { throw ClipboardFailure.host }
        guard (1...32).contains(user.utf8.count), user.utf8.allSatisfy({ $0 < 128 }),
              user.first?.isLetter == true || user.first == "_",
              user.allSatisfy({ $0.isLetter || $0.isNumber || "_.-".contains($0) })
        else { throw ClipboardFailure.user }

        // No shell on the Mac. Ignore ssh_config aliases, Match exec, proxy
        // commands, forwarding and multiplexing. Keep OpenSSH's known hosts,
        // default identity files and access to keys already in the local agent.
        arguments = [
            "-F", "/dev/null", "-T", "-x", "-a",
            "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey",
            "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
            "-o", "CheckHostIP=no", "-o", "VerifyHostKeyDNS=no",
            "-o", "AddKeysToAgent=no", "-o", "ClearAllForwardings=yes",
            "-o", "ControlPath=none", "-o", "PermitLocalCommand=no",
            "-o", "ConnectTimeout=6", "-o", "ConnectionAttempts=1",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
            "-l", user, "--", host, Self.bootstrap
        ]
    }

    // The app passes a bare HostEndpoint.host, without a port or IPv6 brackets.
    private static func validHost(_ host: String) -> Bool {
        guard (1...254).contains(host.utf8.count), host.utf8.allSatisfy({ $0 > 0 && $0 < 128 }) else { return false }
        if host.contains(":") {
            let parts = host.split(separator: "%", omittingEmptySubsequences: false)
            var address = in6_addr()
            guard parts[0].allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }),
                  inet_pton(AF_INET6, String(parts[0]), &address) == 1 else { return false }
            if parts[0].contains("."), let tail = parts[0].split(separator: ":").last,
               !validIPv4(tail) { return false }
            if parts.count == 1 { return true }
            let zone = parts[1]
            return parts.count == 2 && address.__u6_addr.__u6_addr8.0 == 0xfe
                && address.__u6_addr.__u6_addr8.1 & 0xc0 == 0x80
                && (1..<Int(IF_NAMESIZE)).contains(zone.count)
                && (zone.first?.isLetter == true || (UInt32(zone) ?? 0) > 0)
                && zone.allSatisfy { $0.isLetter || $0.isNumber || "_-".contains($0) }
        }
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        var address = in_addr()
        if inet_aton(name, &address) == 1 || name.allSatisfy({ $0.isNumber || $0 == "." }) {
            return validIPv4(host[...])
        }
        return name.utf8.count <= 253 && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            (1...63).contains($0.count) && $0.first != "-" && $0.last != "-"
                && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }

    private static func validIPv4(_ value: Substring) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy {
            UInt8($0) != nil && $0.allSatisfy(\.isNumber) && ($0.count == 1 || $0.first != "0")
        }
    }

    func process() -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        child.arguments = arguments
        var environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin", "SSH_ASKPASS_REQUIRE": "never"]
        environment["SSH_AUTH_SOCK"] = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        child.environment = environment
        return child
    }

    static func preamble(resource: URL?) throws -> Data {
        guard let url = resource, let script = try? Data(contentsOf: url),
              (1...262144).contains(script.count), !script.contains(0),
              String(data: script, encoding: .utf8) != nil else { throw ClipboardFailure.resource }
        return Data("\(script.count)\n".utf8) + script
    }
}
