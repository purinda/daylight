import CryptoKit
import Foundation

/// OpenSSH still checks the Mac's normal user and system records. Daylight can
/// only enroll into an empty private file, once per address across all users.
struct SSHHostKeyStore: Sendable {
    static let application = SSHHostKeyStore(
        directory: URL.applicationSupportDirectory.appending(path: "Daylight/SSH"),
        userFiles: ["~/.ssh/known_hosts", "~/.ssh/known_hosts2"],
        systemFiles: ["/etc/ssh/ssh_known_hosts", "/etc/ssh/ssh_known_hosts2"]
    )

    let directory: URL
    let userFiles: [String]
    let systemFiles: [String]

    func name(for host: String) -> String {
        // No host or account text goes into a path or an OpenSSH option.
        SHA256.hash(data: Data(host.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func strict(host: String, requiredPin: String? = nil, interrupted: () -> Bool) throws -> [String] {
        let folder = try openDirectory(create: false)
        defer { if folder >= 0 { close(folder) } }
        let name = name(for: host)
        if folder >= 0, let pin = try existingPin(folder, name: name, host: host) {
            if let requiredPin, requiredPin != pin { throw ClipboardFailure.hostKeyChanged }
            // Check every ordinary trust source (including revocations) first.
            // OpenSSH accepts a match in *any* file. Limit both hostfile slots
            // to the checked pin for login so a concurrently added positive
            // entry cannot authorize a replacement between lookup and login.
            try checkOtherFiles(host: host, pin: pin, interrupted: interrupted)
            let path = directory.appending(path: name).path
            return try options(users: [path], system: [path])
        }
        guard requiredPin == nil else { throw ClipboardFailure.trust }
        return try options(users: userFiles, system: systemFiles)
    }

    func enroll(host: String, interrupted: () -> Bool, using check: ([String]) throws -> Void) throws -> String {
        let folder = try openDirectory(create: true)
        defer { close(folder) }
        // Serialize enrollment across app instances without waiting on a lock.
        guard flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw ClipboardFailure.trust }
        let name = name(for: host)
        guard try existingPin(folder, name: name, host: host) == nil else {
            throw ClipboardFailure.hostKeyChanged
        }
        try checkOtherFiles(host: host, pin: nil, interrupted: interrupted)
        let temporary = ".pending-" + UUID().uuidString
        let fd = openat(folder, temporary, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ClipboardFailure.trust }
        defer {
            close(fd)
            unlinkat(folder, temporary, 0)
        }
        guard fchmod(fd, 0o600) == 0 else { throw ClipboardFailure.trust }
        guard !interrupted() else { throw CancellationError() }
        try check(options(users: [directory.appending(path: temporary).path] + userFiles, system: systemFiles))
        guard !interrupted() else { throw CancellationError() }

        // accept-new can continue even after a failed write. Require a single
        // complete record on the original descriptor before the strict retry.
        let key = try readPin(fd, host: host)
        try checkOtherFiles(host: host, pin: key, interrupted: interrupted)
        var before = stat(), after = stat()
        guard fsync(fd) == 0, fstat(fd, &before) == 0,
              fstatat(folder, temporary, &after, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_nlink == 1 else { throw ClipboardFailure.trust }
        guard !interrupted() else { throw CancellationError() }
        guard renameatx_np(folder, temporary, folder, name, UInt32(RENAME_EXCL)) == 0,
              fsync(folder) == 0 else { throw ClipboardFailure.trust }
        return key
    }

    private func openDirectory(create: Bool) throws -> Int32 {
        let parent = directory.deletingLastPathComponent()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var root = open(parent.path, flags)
        if root < 0, !create, errno == ENOENT { return -1 }
        // The library normally creates Daylight when saving a computer, but
        // sharing must also work before that directory has been created.
        if root < 0, create, errno == ENOENT {
            let support = open(parent.deletingLastPathComponent().path, flags)
            guard support >= 0 else { throw ClipboardFailure.trust }
            defer { close(support) }
            try makePrivateDirectory(parent.lastPathComponent, in: support)
            root = openat(support, parent.lastPathComponent, flags)
        }
        guard root >= 0 else { throw ClipboardFailure.trust }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw ClipboardFailure.trust
        }
        let leaf = directory.lastPathComponent
        if create { try makePrivateDirectory(leaf, in: root) }
        let fd = openat(root, leaf, flags)
        if fd < 0, !create, errno == ENOENT { return -1 }
        guard fd >= 0 else { throw ClipboardFailure.trust }
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            close(fd)
            throw ClipboardFailure.trust
        }
        return fd
    }

    private func makePrivateDirectory(_ leaf: String, in parent: Int32) throws {
        if mkdirat(parent, leaf, 0o700) == 0 {
            // Correct a restrictive umask only on the directory we just made.
            guard fchmodat(parent, leaf, 0o700, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw ClipboardFailure.trust
            }
        } else if errno != EEXIST {
            throw ClipboardFailure.trust
        }
    }

    private func existingPin(_ folder: Int32, name: String, host: String) throws -> String? {
        let fd = openat(folder, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw ClipboardFailure.trust }
        defer { close(fd) }
        return try readPin(fd, host: host)
    }

    // OpenSSH writes exactly one un-hashed record for this address. The
    // subsequent strict SSH exchange verifies the public key itself.
    private func readPin(_ fd: Int32, host: String) throws -> String {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600,
              info.st_nlink == 1, (1...16384).contains(info.st_size) else { throw ClipboardFailure.trust }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard pread(fd, &bytes, bytes.count, 0) == bytes.count, bytes.last == 10,
              let line = String(bytes: bytes.dropLast(), encoding: .ascii) else { throw ClipboardFailure.trust }
        let fields = line.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == host.lowercased(),
              !fields[1].isEmpty, fields[1].allSatisfy({ $0.isLetter || $0.isNumber || "-@.".contains($0) }),
              let key = Data(base64Encoded: String(fields[2])), !key.isEmpty else { throw ClipboardFailure.trust }
        return fields[1] + " " + fields[2]
    }

    // The -o argument is parsed as ssh_config by OpenSSH even without a shell.
    // Quote spaces and reject token/environment expansion and line breaks.
    private func options(users: [String], system: [String]) throws -> [String] {
        func paths(_ list: [String]) throws -> String {
            guard !list.isEmpty else { throw ClipboardFailure.trust }
            return try list.map { path in
                guard path.hasPrefix("/") || path.hasPrefix("~/"),
                      !path.utf8.contains(where: { $0 < 32 || $0 == 127 || [34, 36, 37, 92].contains($0) })
                else { throw ClipboardFailure.trust }
                return "\"" + path + "\""
            }.joined(separator: " ")
        }
        return try ["-o", "UserKnownHostsFile=" + paths(users), "-o", "GlobalKnownHostsFile=" + paths(system)]
    }

    // Use OpenSSH's own name, wildcard and hashed-host matching. A conflicting
    // or revoked entry blocks enrollment and must also block a saved pin.
    private func checkOtherFiles(host: String, pin: String?, interrupted: () -> Bool) throws {
        for file in userFiles + systemFiles {
            let path = (file as NSString).expandingTildeInPath
            var info = stat()
            if stat(path, &info) != 0 {
                if errno == ENOENT { continue }
                throw ClipboardFailure.trust
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw ClipboardFailure.trust }
            let matches = try matchingKeys(host: host, path: path, interrupted: interrupted)
            for line in matches.split(separator: "\n") where !line.hasPrefix("#") {
                let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard let pin, fields.count >= 3, !fields[0].hasPrefix("@"),
                      fields[1] + " " + fields[2] == pin else { throw ClipboardFailure.hostKeyChanged }
            }
        }
    }

    private func matchingKeys(host: String, path: String, interrupted: () -> Bool) throws -> String {
        guard !interrupted() else { throw CancellationError() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        child.arguments = ["-F", host.lowercased(), "-f", path]
        child.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        child.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        let output = pipe.fileHandleForReading
        let fd = output.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw ClipboardFailure.trust }
        do { try child.run() } catch { throw ClipboardFailure.trust }
        defer {
            if child.isRunning { child.terminate() }
            try? output.close()
        }
        let deadline = ContinuousClock.now + .seconds(2)
        var bytes = [UInt8](), buffer = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            guard !interrupted() else { throw CancellationError() }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard bytes.count + count <= 262144 else { throw ClipboardFailure.trust }
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0, !child.isRunning {
                guard child.terminationReason == .exit else { throw ClipboardFailure.trust }
                if child.terminationStatus == 1 && bytes.isEmpty { return "" }
                guard child.terminationStatus == 0 else { throw ClipboardFailure.trust }
                return String(decoding: bytes, as: UTF8.self)
            } else if count == 0 || errno == EAGAIN || errno == EINTR {
                usleep(5_000)
            } else {
                throw ClipboardFailure.trust
            }
        }
        throw ClipboardFailure.trust
    }
}
