import Darwin
import Foundation
import XCTest
@testable import DaylightHosting

final class SharedFileTests: XCTestCase {
    private let manager = FileManager.default

    private func directory() throws -> URL {
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func contents(_ folder: URL) throws -> [String] {
        try manager.contentsOfDirectory(atPath: folder.path).sorted()
    }

    func testAutomaticInboxIsPrivateAndNumbersEarlyAndLateCollisions() throws {
        let root = try directory()
        let receipt = SharedDownload(downloads: root, name: "Trail guide.pdf")
        let first = try SharedFileDestination(download: receipt, size: 1)
        let folder = receipt.folder
        XCTAssertEqual(folder.lastPathComponent, "Daylight")
        XCTAssertEqual(try manager.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber, 0o700)
        XCTAssertNil(receipt.savedName)
        try first.append(Data([1]), offset: 0)
        try first.flush()
        let original = folder.appending(component: "Trail guide.pdf")
        try Data([0]).write(to: original)
        try first.commit()
        XCTAssertEqual(receipt.savedName, "Trail guide 2.pdf")
        XCTAssertEqual(try Data(contentsOf: original), Data([0]))
        let copy = folder.appending(component: "Trail guide 2.pdf")
        XCTAssertEqual(try Data(contentsOf: copy), Data([1]))
        XCTAssertEqual(try manager.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber, 0o600)

        let next = SharedDownload(downloads: root, name: "Trail guide.pdf")
        let receiver = try SharedFileDestination(download: next, size: 0)
        try receiver.commit()
        XCTAssertEqual(next.savedName, "Trail guide 3.pdf")
        XCTAssertEqual(try contents(folder), ["Trail guide 2.pdf", "Trail guide 3.pdf", "Trail guide.pdf"])
    }

    func testAutomaticInboxRefusesSymlinkRootsAndNonprivateDirectories() throws {
        let root = try directory()
        let alias = root.appending(path: "alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: root)
        let redirected = SharedDownload(downloads: alias, name: "incoming")
        XCTAssertThrowsError(try SharedFileDestination(download: redirected, size: 0))
        let receipt = SharedDownload(downloads: root, name: "incoming")
        try manager.createSymbolicLink(at: receipt.folder, withDestinationURL: root)
        XCTAssertThrowsError(try SharedFileDestination(download: receipt, size: 0))
        XCTAssertEqual(try contents(root), ["Daylight", "alias"])

        let another = SharedDownload(downloads: try directory(), name: "incoming")
        try manager.createDirectory(at: another.folder, withIntermediateDirectories: false)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: another.folder.path)
        XCTAssertThrowsError(try SharedFileDestination(download: another, size: 0))
        XCTAssertEqual(try manager.attributesOfItem(atPath: another.folder.path)[.posixPermissions] as? NSNumber, 0o755)
    }

    func testAutomaticInboxRejectsUntrustedNamesAndCleansUpCancelledItems() throws {
        let root = try directory()
        for name in ["", ".hidden", "..", "a/b", "a\\b", "a:b", "t\u{202e}xt", "x\0y", "a\nb", " trailing "] {
            let download = SharedDownload(downloads: root, name: name)
            XCTAssertThrowsError(try SharedFileDestination(download: download, size: 0))
            XCTAssertNil(download.savedName)
        }
        let download = SharedDownload(downloads: root, name: "Résumé 👩‍💻 #1.txt")
        let receiver = try SharedFileDestination(download: download, size: 0)
        receiver.cancel()
        XCTAssertNil(download.savedName)
        XCTAssertTrue(try contents(download.folder).isEmpty)
    }

    func testChunkBoundariesPrivateStagingAndAtomicPublication() throws {
        let root = try directory()
        let sourceURL = root.appending(path: "Résumé 👩‍💻 #1.bin")
        let receivedURL = root.appending(path: "local-name.bin")
        let bytes = Data(repeating: 0x5a, count: 65_536) + Data([0, 1, 254, 255])
        try bytes.write(to: sourceURL)
        let source = try SharedFileSource(url: sourceURL)
        XCTAssertEqual(source.name, "Résumé 👩‍💻 #1.bin")
        XCTAssertEqual(source.size, UInt64(bytes.count))
        let receiver = try SharedFileDestination(url: receivedURL, size: source.size)
        let entry = try XCTUnwrap(try contents(root).first { $0.hasSuffix(".partial") })
        let attributes = try manager.attributesOfItem(atPath: root.appending(path: entry).path)
        XCTAssertEqual(attributes[.posixPermissions] as? NSNumber, 0o600)
        let first = try XCTUnwrap(source.read())
        XCTAssertEqual(first.count, 65_536)
        try receiver.append(first, offset: 0)
        try receiver.flush()
        let last = try XCTUnwrap(source.read())
        XCTAssertEqual(last.count, 4)
        try receiver.append(last, offset: UInt64(first.count))
        XCTAssertNil(try source.read())
        XCTAssertFalse(manager.fileExists(atPath: receivedURL.path))
        try receiver.commit()
        receiver.cancel()
        XCTAssertThrowsError(try receiver.commit())
        XCTAssertEqual(try Data(contentsOf: receivedURL), bytes)
        XCTAssertEqual(try contents(root).count, 2)
    }

    func testBufferedWritePreservesChunkOrderAndOffsetsForSlicedData() throws {
        let root = try directory()
        let target = root.appending(path: "batched.bin")
        let prefix = Data([0xa1, 0xb2, 0xc3])
        var payload = Data()
        for value: UInt8 in 1...8 {
            payload.append(Data(repeating: value, count: 65_536))
        }
        let bytes = prefix + payload.dropLast(13)
        let sink = try SharedFileDestination(url: target, size: UInt64(bytes.count))
        try sink.appendBatch(prefix, offset: 0)
        try sink.appendBatch(bytes.dropFirst(prefix.count), offset: UInt64(prefix.count))
        try sink.flush()
        XCTAssertFalse(manager.fileExists(atPath: target.path))
        try sink.commit()
        XCTAssertTrue(try Data(contentsOf: target) == bytes)
    }

    func testRevokedBatchStopsBetweenChunksBeforePublication() throws {
        let root = try directory()
        let data = Data(repeating: 5, count: 3 * 65_536)
        let sink = try SharedFileDestination(url: root.appending(path: "batch.bin"), size: UInt64(data.count))
        var checks = 0
        XCTAssertThrowsError(try sink.appendBatch(data, offset: 0) {
            checks += 1
            if checks == 2 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checks, 2)
        let entry = try XCTUnwrap(try contents(root).first { $0.hasSuffix(".partial") })
        XCTAssertEqual(try Data(contentsOf: root.appending(path: entry)).count, 65_536)
        sink.cancel()
        XCTAssertEqual(try contents(root), [])
    }

    func testEmptyFileRoundTrip() throws {
        let root = try directory()
        let url = root.appending(path: "empty")
        let receiver = try SharedFileDestination(url: url, size: 0)
        try receiver.commit()
        let source = try SharedFileSource(url: url)
        XCTAssertEqual(source.size, 0)
        XCTAssertNil(try source.read())
        XCTAssertEqual(try contents(root), ["empty"])
    }

    func testSourceChangeBeforeReadAndBeforeEOFStopsTransfer() throws {
        let root = try directory()
        for change in ["truncation", "rewrite", "replacement", "growth"] {
            let url = root.appending(path: change)
            try Data([1, 2, 3]).write(to: url)
            let source = try SharedFileSource(url: url)
            if change != "truncation" { XCTAssertEqual(try source.read(), Data([1, 2, 3])) }
            let writer = try FileHandle(forWritingTo: url)
            switch change {
            case "truncation": try writer.truncate(atOffset: 1)
            case "rewrite":
                try writer.write(contentsOf: Data([3, 2, 1]))
                try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: url.path)
            case "replacement":
                try manager.removeItem(at: url)
                try Data([1, 2, 3]).write(to: url)
            default:
                try writer.seekToEnd()
                try writer.write(contentsOf: Data([4]))
            }
            try writer.close()
            XCTAssertThrowsError(try source.read())
            XCTAssertThrowsError(try source.read())
        }
    }

    func testRejectsSymlinksIntermediateLinksDirectoriesAndSpecialFiles() throws {
        let root = try directory()
        let file = root.appending(path: "source")
        try Data([4]).write(to: file)
        let link = root.appending(path: "link")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        let alias = root.appending(path: "alias", directoryHint: .isDirectory)
        try manager.createSymbolicLink(at: alias, withDestinationURL: root)
        let fifo = root.appending(path: "fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        for url in [root, link, fifo, alias.appending(path: "source")] {
            XCTAssertThrowsError(try SharedFileSource(url: url))
        }
        XCTAssertThrowsError(try SharedFileDestination(url: link, size: 1))
        XCTAssertThrowsError(try SharedFileDestination(url: alias.appending(path: "new"), size: 1))
        XCTAssertFalse(manager.fileExists(atPath: root.appending(path: "new").path))
        XCTAssertEqual(try Data(contentsOf: file), Data([4]))
    }

    func testInvalidURLsAndUnsafeLeafNamesAreRejected() throws {
        let root = try directory()
        for value in ["https://example.invalid/file", "file://remote.invalid/file",
                      root.absoluteString + "a%00b", root.absoluteString + "a%2Ffile",
                      root.absoluteString + "file?name=bad", root.absoluteString + "file#bad"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertThrowsError(try SharedFileSource(url: url))
            XCTAssertThrowsError(try SharedFileDestination(url: url, size: 1))
        }
        for invalid in ["a:b", " leading", "a\\b", "abc\u{202e}txt", "x\ny", String(repeating: "é", count: 129)] {
            XCTAssertThrowsError(try SharedFileDestination(url: root.appending(path: invalid), size: 0))
        }
        XCTAssertThrowsError(try SharedFileDestination(url: root.appending(path: "large"), size: .max))
        XCTAssertTrue(try contents(root).isEmpty)
    }

    func testExistingFileAndCollisionAfterAcceptanceNeverOverwrite() throws {
        let root = try directory()
        let url = root.appending(path: "saved")
        let receiver = try SharedFileDestination(url: url, size: 1)
        try receiver.append(Data([1]), offset: 0)
        try Data([7]).write(to: url)
        XCTAssertThrowsError(try receiver.commit())
        XCTAssertThrowsError(try SharedFileDestination(url: url, size: 1))
        XCTAssertEqual(try Data(contentsOf: url), Data([7]))
        XCTAssertEqual(try contents(root), ["saved"])
    }

    func testInsufficientStorageRejectsTransferAndRemovesOnlyItsOwnStagingFile() throws {
        let root = try directory()
        let target = root.appending(path: "incoming")
        let saved = root.appending(path: "saved")
        let sibling = root.appending(path: ".daylight-unrelated.partial")
        try Data([7]).write(to: saved)
        try Data([8]).write(to: sibling)
        let original = try contents(root)

        for partial in [false, true] {
            var attempts = 0
            XCTAssertThrowsError(try SharedFileDestination(url: target, size: 8192) { descriptor, length in
                attempts += 1
                XCTAssertEqual(length, 8192)
                let added = try self.contents(root).filter { !original.contains($0) }
                XCTAssertEqual(added.count, 1)
                XCTAssertTrue(added.first?.hasSuffix(".partial") == true)
                var info = stat()
                XCTAssertEqual(fstat(descriptor, &info), 0)
                XCTAssertEqual(info.st_size, 0)
                if partial { return 4096 }
                throw POSIXError(.ENOSPC)
            }) {
                XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
            }
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(try contents(root), original)
            XCTAssertEqual(try Data(contentsOf: saved), Data([7]))
            XCTAssertEqual(try Data(contentsOf: sibling), Data([8]))
        }
    }

    func testInvalidChunksShortTransfersCancelAndDeinitCleanUp() throws {
        let root = try directory()
        let url = root.appending(path: "never-published")
        for (data, offset) in [(Data(), UInt64(0)), (Data([3]), .max), (Data([3]), 1),
                               (Data([1, 2, 3]), 0), (Data(repeating: 1, count: 65_537), 0)] {
            let receiver = try SharedFileDestination(url: url, size: data.count > 3 ? 65_537 : 2)
            XCTAssertThrowsError(try receiver.append(data, offset: offset))
            XCTAssertThrowsError(try receiver.commit())
            XCTAssertTrue(try contents(root).isEmpty)
        }
        for action in ["incomplete", "cancel", "deinit"] {
            var receiver: SharedFileDestination? = try SharedFileDestination(url: url, size: 2)
            try receiver?.append(Data([1]), offset: 0)
            switch action {
            case "incomplete": XCTAssertThrowsError(try receiver?.commit())
            case "cancel": receiver?.cancel()
            default: receiver = nil
            }
            XCTAssertTrue(try contents(root).isEmpty)
        }
    }

    func testStagingReplacementDoesNotPublishOrDeleteTheReplacement() throws {
        let root = try directory()
        let receiver = try SharedFileDestination(url: root.appending(path: "out"), size: 1)
        try receiver.append(Data([2]), offset: 0)
        try receiver.flush()
        let entry = try XCTUnwrap(try contents(root).first)
        let stage = root.appending(path: entry)
        try manager.removeItem(at: stage)
        try Data([8]).write(to: stage)
        XCTAssertThrowsError(try receiver.commit())
        XCTAssertEqual(try Data(contentsOf: stage), Data([8]))
        XCTAssertEqual(try contents(root), [entry])
    }

    func testFlushDoesNotPublishAndAllowsFinalCancellationOrCommit() throws {
        let root = try directory()
        let url = root.appending(path: "received")
        for cancel in [true, false] {
            let receiver = try SharedFileDestination(url: url, size: 2)
            try receiver.append(Data([9, 8]), offset: 0)
            try receiver.flush()
            XCTAssertFalse(manager.fileExists(atPath: url.path))
            if cancel {
                receiver.cancel()
                XCTAssertThrowsError(try receiver.flush())
                XCTAssertThrowsError(try receiver.commit())
                XCTAssertTrue(try contents(root).isEmpty)
            } else {
                try receiver.commit()
                XCTAssertEqual(try Data(contentsOf: url), Data([9, 8]))
            }
        }
    }

    func testInPlaceTamperingAfterFlushPreventsCommit() throws {
        let root = try directory()
        let receiver = try SharedFileDestination(url: root.appending(path: "out"), size: 1)
        try receiver.append(Data([9]), offset: 0)
        try receiver.flush()
        let staged = root.appending(path: try XCTUnwrap(try contents(root).first))
        let writer = try FileHandle(forWritingTo: staged)
        try writer.write(contentsOf: Data([8]))
        try writer.close()
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: staged.path)
        XCTAssertThrowsError(try receiver.commit())
        XCTAssertTrue(try contents(root).isEmpty)
    }
}
