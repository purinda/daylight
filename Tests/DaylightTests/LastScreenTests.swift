import AppKit
import XCTest
@testable import Daylight

/// A coloured test surface, never a capture of the test machine.
@MainActor
func sampleJPEG(width: Int = 80, height: Int = 50) throws -> Data {
    let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                              isPlanar: false, colorSpaceName: .deviceRGB,
                                              bytesPerRow: 0, bitsPerPixel: 0))
    let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image)).cgContext
    context.setFillColor(NSColor.systemTeal.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try XCTUnwrap(image.representation(using: .jpeg, properties: [:]))
}

@MainActor
final class LastScreenTests: XCTestCase {
    func testOptOutClearsOnlyThatComputerAndSurvivesRelaunchUntilForgotten() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let domain = "LastScreenTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let cache = LastScreenCache(folder: folder)
        let screens = LastScreens(defaults: defaults, cache: cache)
        let a = UUID(), b = UUID(), pairing = UUID()
        for id in [a, b] {
            XCTAssertTrue(screens.enabled(for: id))
            XCTAssertFalse(screens.canCapture(id))
            await screens.restore(id, pairing: pairing)
            await screens.save(try sampleJPEG(), for: id)
            XCTAssertNotNil(screens.image(for: id))
        }
        let dir = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dir.isExcludedFromBackup, true)
        let perms = try FileManager.default.attributesOfItem(atPath: folder.path)
        XCTAssertEqual(perms[.posixPermissions] as? Int, 0o700)
        await screens.setEnabled(false, for: a)
        XCTAssertNil(screens.image(for: a))
        await screens.save(try sampleJPEG(), for: a)
        let saved = await cache.savedIDs()
        XCTAssertEqual(saved, [b])
        let next = LastScreens(defaults: defaults, cache: cache)
        let pending = await next.pending([a, b])
        XCTAssertEqual(pending, [b])
        await next.restore(a, pairing: UUID())
        XCTAssertFalse(next.enabled(for: a))
        XCTAssertNil(next.image(for: a))
        await next.restore(b, pairing: pairing)
        XCTAssertNotNil(next.image(for: b))
        await next.forget(a)
        await next.forget(b)
        let empty = await cache.savedIDs()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(LastScreens(defaults: defaults, cache: cache).enabled(for: a))
    }

    func testReplacementPairingAndUnverifiedPairingCannotSeeAPreviousDesktop() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = UUID(), cache = LastScreenCache(folder: folder)
        let screens = LastScreens(cache: cache)
        await screens.restore(id, pairing: UUID())
        await screens.save(try sampleJPEG(), for: id)
        await screens.restore(id, pairing: UUID())
        XCTAssertNil(screens.image(for: id))
        await screens.save(try sampleJPEG(), for: id)
        XCTAssertNotNil(screens.image(for: id))
        await screens.restore(id, pairing: nil)
        XCTAssertNil(screens.image(for: id))
        let stored = await cache.savedIDs()
        XCTAssertTrue(stored.isEmpty)
    }

    func testRejectedFrameDoesNotOverwritePreviousDisplayAndCorruptionFallsBack() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = UUID(), pairing = UUID(), cache = LastScreenCache(folder: folder)
        let screens = LastScreens(cache: cache)
        await screens.restore(id, pairing: pairing)
        await screens.save(try sampleJPEG(), for: id)
        await screens.save(try sampleJPEG(width: 42, height: 84), for: id)
        await screens.save(try sampleJPEG(width: 961), for: id)
        await screens.save(Data(), for: id)
        let saved = await cache.load(id, pairing: pairing)
        XCTAssertEqual(saved?.width, 42)
        XCTAssertEqual(saved?.height, 84)
        try Data("invalid".utf8).write(to: folder.appending(path: id.uuidString))
        let corrupted = await cache.load(id, pairing: pairing)
        XCTAssertNil(corrupted)
        let stored = await cache.savedIDs()
        XCTAssertTrue(stored.isEmpty)
    }
}
