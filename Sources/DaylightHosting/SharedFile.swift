import Darwin
import Foundation
import os

/// These bounds mirror the v1 wire limits. Reject oversized selections before
/// opening a transfer or allocating space, even if the peer skips negotiation.
private let maxFileSize: UInt64 = 8 * 1024 * 1024 * 1024
private let maxChunkSize = 64 * 1024

enum SharedFileError: Error, Equatable {
    case invalidSelection, tooLarge, changed, invalidChunk, incomplete, closed
}

private func ioError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

/// Only a local selection supplies the path. Pin its directory and the opened
/// file separately so neither a rename nor a new symlink redirects any I/O.
private final class SelectedFile {
    let name: String
    let descriptor: Int32
    private let folder: Int32
    private let entry: String
    private let copyNumber: Int?
    private var staged: Bool

    convenience init(url: URL, receiving: Bool) throws {
        let encoded = url.path(percentEncoded: true)
        guard url.isFileURL, url.host?.isEmpty != false, url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil, !url.hasDirectoryPath,
              encoded.range(of: "%2f", options: .caseInsensitive) == nil,
              let path = encoded.removingPercentEncoding, path.hasPrefix("/"), !path.utf8.contains(0),
              path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }),
              let separator = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { throw SharedFileError.invalidSelection }
        let leaf = String(decoding: path.utf8[path.utf8.index(after: separator)...], as: UTF8.self)
        let parent = String(decoding: path.utf8[...separator], as: UTF8.self)
        try self.init(directory: Self.directory(parent), leaf: leaf, receiving: receiving, numbered: false)
    }

    /// Only the local Mac supplies the directory. Open each level without
    /// following links and never change permissions on an existing folder.
    convenience init(downloads: URL, incoming leaf: String) throws {
        guard downloads.isFileURL, downloads.host?.isEmpty != false, !leaf.hasPrefix(".") else {
            throw SharedFileError.invalidSelection
        }
        let root = try Self.directory(downloads.path(percentEncoded: false))
        defer { close(root) }
        let component = SharedDownload.directoryName
        guard mkdirat(root, component, 0o700) == 0 || errno == EEXIST else { throw ioError() }
        let directory = openat(root, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ioError() }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(directory)
            throw SharedFileError.invalidSelection
        }
        try self.init(directory: directory, leaf: leaf, receiving: true, numbered: true)
    }

    private static func directory(_ path: String) throws -> Int32 {
        // Foundation returns /var for the standard temporary directory even
        // after URL resolution. Use the fixed macOS roots directly so every
        // subsequent component is still checked by O_NOFOLLOW_ANY.
        var parent = path
        if parent.hasPrefix("/var/") || parent.hasPrefix("/tmp/") {
            parent = "/private" + parent
        }
        let directory = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directory >= 0 else { throw ioError() }
        return directory
    }

    private init(directory: Int32, leaf: String, receiving: Bool, numbered: Bool) throws {
        do {
            guard !leaf.isEmpty, leaf.utf8.count <= 255,
                  leaf == leaf.trimmingCharacters(in: .whitespacesAndNewlines),
                  !leaf.unicodeScalars.contains(where: Self.unsafeCharacter)
            else { throw SharedFileError.invalidSelection }
            var existing = stat()
            if numbered {
                // Search for older copies on the storage worker, not on
                // the shared control queue that commits the final rename.
                self.copyNumber = try Self.availableCopy(of: leaf, in: directory)
            } else {
                self.copyNumber = nil
                let status = fstatat(directory, leaf, &existing, AT_SYMLINK_NOFOLLOW)
                if receiving {
                    guard status != 0 else { throw POSIXError(.EEXIST) }
                    guard errno == ENOENT else { throw ioError() }
                } else {
                    guard status == 0 else { throw ioError() }
                    guard existing.st_mode & S_IFMT == S_IFREG else { throw SharedFileError.invalidSelection }
                }
            }
            let entry = receiving ? ".daylight-\(UUID().uuidString).partial" : leaf
            let flags = receiving ? O_WRONLY | O_CREAT | O_EXCL : O_RDONLY | O_NONBLOCK
            let fd = openat(directory, entry, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw ioError() }
            if !receiving {
                var opened = stat()
                guard fstat(fd, &opened) == 0, existing.st_dev == opened.st_dev, existing.st_ino == opened.st_ino else {
                    close(fd)
                    throw SharedFileError.changed
                }
            }
            self.name = leaf
            self.folder = directory
            self.entry = entry
            self.descriptor = fd
            self.staged = receiving
        } catch {
            close(directory)
            throw error
        }
    }

    // Reject the wire format's separators and direction overrides while
    // retaining ordinary Unicode, including joiners in emoji filenames.
    private static func unsafeCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061c, 0x200e...0x200f, 0x2028...0x202e, 0x2066...0x2069: true
        default: scalar.properties.generalCategory == .control || scalar == "/" || scalar == ":" || scalar == "\\"
        }
    }

    deinit {
        // Never remove a replacement entry, the source or the published file.
        if staged, (try? metadata()) != nil { unlinkat(folder, entry, 0) }
        close(descriptor)
        close(folder)
    }

    func metadata() throws -> stat {
        var opened = stat(), named = stat()
        guard fstat(descriptor, &opened) == 0 else { throw ioError() }
        guard opened.st_mode & S_IFMT == S_IFREG, opened.st_size >= 0,
              fstatat(folder, entry, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino
        else { throw SharedFileError.changed }
        return opened
    }

    private static func availableCopy(of name: String, in directory: Int32) throws -> Int {
        var existing = stat()
        for number in 1...10_000 {
            let candidate = try copyName(name, number)
            if fstatat(directory, candidate, &existing, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw ioError() }
                return number
            }
        }
        throw POSIXError(.EEXIST)
    }

    private static func copyName(_ name: String, _ number: Int) throws -> String {
        guard number > 1 else { return name }
        let dot = name.lastIndex(of: ".") ?? name.endIndex
        let tail = " \(number)" + name[dot...]
        var stem = name[..<dot]
        while !stem.isEmpty, stem.utf8.count + tail.utf8.count > 255 { stem.removeLast() }
        guard !stem.isEmpty else { throw SharedFileError.invalidSelection }
        return stem + tail
    }

    func publish() throws -> String {
        guard staged else { throw SharedFileError.closed }
        // A local file can appear during the transfer. Retry a bounded
        // number of late collisions only for automatically saved items.
        let first = copyNumber ?? 1
        for number in first..<(first + (copyNumber == nil ? 1 : 8)) {
            let candidate = try Self.copyName(name, number)
            if renameatx_np(folder, entry, folder, candidate, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 {
                staged = false
                return candidate
            }
            guard errno == EEXIST else { throw ioError() }
        }
        throw POSIXError(.EEXIST)
    }
}

private func unchanged(_ original: stat, _ current: stat) -> Bool {
    original.st_size == current.st_size &&
        original.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec &&
        original.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec &&
        original.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec &&
        original.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec
}

/// Serialised by the session's file queue. Recheck the source after each read
/// and at EOF so changed contents never produce a successful finish message.
final class SharedFileSource {
    let name: String
    let size: UInt64
    private let original: stat
    private var file: SelectedFile?
    private var offset: UInt64 = 0
    private var finished = false

    init(url: URL) throws {
        let source = try SelectedFile(url: url, receiving: false)
        let info = try source.metadata()
        guard UInt64(info.st_size) <= maxFileSize else { throw SharedFileError.tooLarge }
        self.file = source
        self.name = source.name
        self.original = info
        self.size = UInt64(info.st_size)
    }

    func read() throws -> Data? {
        if finished { return nil }
        guard let file else { throw SharedFileError.closed }
        do {
            guard unchanged(original, try file.metadata()) else { throw SharedFileError.changed }
            if offset == size {
                self.file = nil
                finished = true
                return nil
            }
            var bytes = Data(count: min(maxChunkSize, Int(size - offset)))
            try bytes.withUnsafeMutableBytes { buffer in
                var done = 0
                while done < buffer.count {
                    let count = Darwin.read(file.descriptor, buffer.baseAddress! + done, buffer.count - done)
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { throw ioError() }
                    guard count > 0 else { throw SharedFileError.changed }
                    done += count
                }
            }
            guard unchanged(original, try file.metadata()) else { throw SharedFileError.changed }
            offset += UInt64(bytes.count)
            return bytes
        } catch {
            self.file = nil
            throw error
        }
    }
}

/// The local storage adapter owns staging. Only the session may authorize
/// publication after the digest, flush and current grants have been checked.
protocol SharedFileSink: AnyObject {
    func append(_ bytes: Data, offset: UInt64) throws
    func flush() throws
    func commit() throws
    func cancel()
}

extension SharedFileSink {
    /// Combine small arrivals while the disk is busy, then keep individual
    /// staging writes within the same bound as a single wire chunk.
    func appendBatch(_ bytes: Data, offset: UInt64, checkActive: () throws -> Void = {}) throws {
        var remaining = bytes
        while !remaining.isEmpty {
            try checkActive()
            let chunk = remaining.prefix(maxChunkSize)
            try append(chunk, offset: offset + UInt64(bytes.count - remaining.count))
            remaining.removeFirst(chunk.count)
        }
    }
}

/// Pass the committed file name back to the UI without retaining the
/// destination or exposing paths to the sending peer.
struct SharedDownload: Sendable {
    fileprivate static let directoryName = "Daylight"
    fileprivate let downloads: URL
    fileprivate let proposedName: String
    fileprivate let published = OSAllocatedUnfairLock<String?>(initialState: nil)

    init(downloads: URL, name: String) {
        self.downloads = downloads
        self.proposedName = name
    }

    var folder: URL { downloads.appending(component: Self.directoryName, directoryHint: .isDirectory) }
    var savedName: String? { published.withLock { $0 } }
}

/// One private, incomplete file in the selected directory.
final class SharedFileDestination: SharedFileSink {
    private let size: UInt64
    private var file: SelectedFile?
    private var version: stat
    private var offset: UInt64 = 0
    private var syncedOffset: UInt64?
    private let download: SharedDownload?

    private static func reserve(_ descriptor: Int32, length: off_t) throws -> off_t {
        var storage = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                               fst_offset: 0, fst_length: length, fst_bytesalloc: 0)
        guard fcntl(descriptor, F_PREALLOCATE, &storage) == 0 else { throw ioError() }
        return storage.fst_bytesalloc
    }

    convenience init(url: URL, size: UInt64) throws {
        try self.init(url: url, size: size, reserve: Self.reserve)
    }

    convenience init(download: SharedDownload, size: UInt64) throws {
        guard size <= maxFileSize else { throw SharedFileError.tooLarge }
        let target = try SelectedFile(downloads: download.downloads, incoming: download.proposedName)
        try self.init(target: target, size: size, download: download, reserve: Self.reserve)
    }

    convenience init(url: URL, size: UInt64, reserve: (Int32, off_t) throws -> off_t) throws {
        guard size <= maxFileSize else { throw SharedFileError.tooLarge }
        let target = try SelectedFile(url: url, receiving: true)
        try self.init(target: target, size: size, download: nil, reserve: reserve)
    }

    private init(target: SelectedFile, size: UInt64, download: SharedDownload?,
                 reserve: (Int32, off_t) throws -> off_t) throws {
        if size > 0 {
            let allocated = try reserve(target.descriptor, off_t(size))
            guard allocated >= off_t(size) else { throw POSIXError(.ENOSPC) }
        }
        self.version = try target.metadata()
        self.file = target
        self.size = size
        self.download = download
    }

    private func verify(_ target: SelectedFile) throws {
        let info = try target.metadata()
        guard info.st_nlink == 1, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_size == off_t(offset), unchanged(version, info) else { throw SharedFileError.changed }
    }

    func append(_ bytes: Data, offset: UInt64) throws {
        guard let file else { throw SharedFileError.closed }
        do {
            guard self.offset == offset, !bytes.isEmpty, bytes.count <= maxChunkSize,
                  UInt64(bytes.count) <= size - offset else { throw SharedFileError.invalidChunk }
            try verify(file)
            try bytes.withUnsafeBytes { buffer in
                var done = 0
                while done < buffer.count {
                    let count = Darwin.write(file.descriptor, buffer.baseAddress! + done, buffer.count - done)
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { throw ioError() }
                    guard count > 0 else { throw POSIXError(.EIO) }
                    done += count
                }
            }
            self.offset += UInt64(bytes.count)
            version = try file.metadata()
        } catch {
            cancel()
            throw error
        }
    }

    /// Perform the potentially expensive sync on the I/O queue. Any later
    /// append advances the offset and requires another sync before publication.
    func flush() throws {
        guard let file else { throw SharedFileError.closed }
        do {
            guard fsync(file.descriptor) == 0 else { throw ioError() }
            try verify(file)
            syncedOffset = offset
        } catch {
            cancel()
            throw error
        }
    }

    /// The control queue can commit immediately after its final grant check.
    /// Revalidate the staging entry even if a worker already flushed it.
    func commit() throws {
        guard let file else { throw SharedFileError.closed }
        defer { self.file = nil }
        guard offset == size else { throw SharedFileError.incomplete }
        if syncedOffset != size { try flush() }
        else { try verify(file) }
        let savedName = try file.publish()
        download?.published.withLock { $0 = savedName }
    }

    func cancel() { file = nil }
}
