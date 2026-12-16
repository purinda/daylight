import DaylightHosts
import SwiftUI
import XCTest
@testable import Daylight

@MainActor
final class VideoPreferencesTests: XCTestCase {
    private func computer() throws -> SavedComputer {
        try SavedComputer(info: ServerInfo(id: UUID().uuidString, name: "Studio"),
                          endpoint: HostEndpoint(parsing: "studio.example"))
    }

    func testDefaultsAndIndependentDisplayHistorySurviveRelaunch() throws {
        let domain = "VideoPreferencesTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let first = try computer(), second = try computer()
        let retina = CGSize(width: 3024, height: 1964)
        var video = VideoPreferences(defaults)
        let original = try XCTUnwrap(video.mode(for: first, displayPixels: retina))
        XCTAssertEqual(original.dimensions, "1920 × 1080")
        XCTAssertEqual(original.fps, 60)
        XCTAssertEqual(original.rate, "20 Mbps")
        video.record(-20, for: first, mode: original)
        video[first] = VideoSettings(resolution: .matchDisplay, preferHEVC: false, sharpeningPercent: 63)
        let internalMode = try XCTUnwrap(video.mode(for: first, displayPixels: retina))
        XCTAssertEqual(internalMode.dimensions, "3024 × 1964")
        XCTAssertEqual(internalMode.automaticPercent, 100)
        video.record(5, for: first, mode: internalMode)
        let saved = VideoPreferences(defaults)
        XCTAssertEqual(saved[first], video[first])
        XCTAssertEqual(saved.mode(for: first, displayPixels: retina)?.automaticPercent, 105)
        let external = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(saved.mode(for: first, displayPixels: external)?.bitrateKbps, 16_000)
        XCTAssertEqual(saved.mode(for: second, displayPixels: external), original)
        video.remove(first)
        XCTAssertEqual(VideoPreferences(defaults).mode(for: first, displayPixels: retina), original)
    }

    func testHistoryIsClampedAndExpiresWithoutRenewalByShortOrManualSessions() throws {
        let host = try computer()
        var video = VideoPreferences(nil)
        let start = Date(timeIntervalSince1970: 1_000_000)
        let mode = try XCTUnwrap(video.mode(for: host, displayPixels: .zero, now: start))
        video.record(50, for: host, mode: mode, now: start)
        let increased = try XCTUnwrap(video.mode(for: host, displayPixels: .zero, now: start))
        XCTAssertEqual(increased.automaticPercent, 125)
        video.record(-100, for: host, mode: increased, now: start)
        let day13 = start.addingTimeInterval(13 * 86_400)
        let reduced = try XCTUnwrap(video.mode(for: host, displayPixels: .zero, now: day13))
        XCTAssertEqual(reduced.automaticPercent, 40)
        video.record(0, for: host, mode: reduced, now: day13)
        video[host].manualMbps = 150
        let manual = try XCTUnwrap(video.mode(for: host, displayPixels: .zero, now: day13))
        XCTAssertNil(manual.automaticPercent)
        XCTAssertEqual(manual.bitrateKbps, 150_000)
        video.record(5, for: host, mode: manual, now: day13)
        video[host].manualMbps = nil
        XCTAssertEqual(video.mode(for: host, displayPixels: .zero, now: day13), reduced)
        XCTAssertEqual(video.mode(for: host, displayPixels: .zero, now: day13.addingTimeInterval(86_400)), mode)
        XCTAssertEqual(video.mode(for: host, displayPixels: .zero, now: start.addingTimeInterval(-1)), mode)
    }

    func testManualStartsFromDisplayedSuggestionAndPreservesExplicitEdits() throws {
        let host = try computer()
        let video = VideoPreferences(nil)
        var draft = PictureDraft(video[host])
        draft.settings.resolution = .uhd
        let preview = try XCTUnwrap(video.mode(for: host, displayPixels: .zero, preview: draft.value))
        draft.setAutomatic(false, suggestedKbps: preview.bitrateKbps)
        XCTAssertEqual(draft.rate, "80")
        draft.rate = "93"
        draft.setAutomatic(true, suggestedKbps: nil)
        draft.settings.resolution = .qhd
        XCTAssertNil(draft.value?.manualMbps)
        draft.setAutomatic(false, suggestedKbps: 40_000)
        XCTAssertEqual(draft.value?.manualMbps, 93)
        XCTAssertEqual(video[host], VideoSettings())
    }

    func testRateCeilingDoesNotMaskLaterNetworkLoss() throws {
        let host = try computer()
        var video = VideoPreferences(nil)
        video[host] = VideoSettings(resolution: .custom, customWidth: 4096, customHeight: 4096)
        for _ in 0..<5 {
            let capped = try XCTUnwrap(video.mode(for: host, displayPixels: .zero))
            XCTAssertEqual(capped.bitrateKbps, 100_000)
            video.record(5, for: host, mode: capped)
        }
        let mode = try XCTUnwrap(video.mode(for: host, displayPixels: .zero))
        video.record(-20, for: host, mode: mode)
        XCTAssertEqual(video.mode(for: host, displayPixels: .zero)?.bitrateKbps, 80_000)
    }

    func testOnlyTwelveRecentPixelSizesAreRemembered() throws {
        let host = try computer()
        var video = VideoPreferences(nil)
        video[host].resolution = .matchDisplay
        let sizes = (0...12).map { CGSize(width: 1920 + $0 * 2, height: 1080) }
        for size in sizes {
            let mode = try XCTUnwrap(video.mode(for: host, displayPixels: size))
            video.record(-20, for: host, mode: mode)
        }
        XCTAssertEqual(video.mode(for: host, displayPixels: sizes[0])?.automaticPercent, 100)
        for size in sizes.dropFirst() {
            XCTAssertEqual(video.mode(for: host, displayPixels: size)?.automaticPercent, 80)
        }
    }

    func testDisplayReaderTracksOnlyItsAttachedWindow() async {
        _ = NSApplication.shared
        let frame = NSRect(x: 60, y: 60, width: 600, height: 350)
        let picker = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let other = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let sentinel = CGSize(width: -1, height: -1)
        var pixels = sentinel
        let observer = PickerDisplay.Observer(pixels: Binding(get: { pixels }, set: { pixels = $0 }))
        picker.contentView = observer
        let center = NotificationCenter.default
        for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
            pixels = sentinel
            center.post(name: name, object: other)
            XCTAssertEqual(pixels, sentinel)
            center.post(name: name, object: picker)
            XCTAssertEqual(pixels, VideoResolution.displayPixels(for: picker.screen))
        }
        picker.contentView = nil
        pixels = sentinel
        center.post(name: NSWindow.didChangeScreenNotification, object: picker)
        await Task.yield()
        XCTAssertEqual(pixels, sentinel)
        XCTAssertFalse(picker.isVisible || other.isVisible)
    }

    func testDraftRejectsInvalidNumbersAndIgnoresHiddenFields() throws {
        var draft = PictureDraft(VideoSettings(resolution: .custom, manualMbps: 50))
        for invalid in ["", "4", "151", "9.8", "+50", "50Mbps", "-8", String(repeating: "9", count: 80)] {
            draft.rate = invalid
            XCTAssertNil(draft.value)
            XCTAssertFalse(draft.validRate)
        }
        draft.rate = "5"
        XCTAssertEqual(draft.value?.manualMbps, 5)
        draft.rate = ""
        draft.setAutomatic(true, suggestedKbps: nil)
        XCTAssertNotNil(draft.value)
        for invalid in ["", "0", "4098", "1921", "123.4", "-300"] {
            draft.width = invalid
            XCTAssertNil(draft.value)
        }
        draft.settings.resolution = .fullHD
        XCTAssertNotNil(draft.value)
        draft.settings.sharpeningPercent = 101
        XCTAssertNil(draft.value)
    }

    func testPictureSheetFitsSmallestPickerAndLiveSliderFitsPopover() throws {
        _ = NSApplication.shared
        let host = try computer()
        var video = VideoPreferences(nil)
        for option in VideoResolution.allCases {
            for rate: Int? in [nil, 150] {
                video[host] = VideoSettings(resolution: option, customWidth: 3840, customHeight: 2160, manualMbps: rate)
                let sheet = PictureSettings(computer: host, displayPixels: CGSize(width: 3024, height: 1964),
                                            video: video, save: { _ in XCTFail("Unexpected change") })
                let view = NSHostingView(rootView: sheet)
                let size = view.fittingSize
                XCTAssertEqual(size.width, 488)
                XCTAssertLessThan(size.height, 518)
                XCTAssertGreaterThan(size.height, 300)
            }
        }
        let slider = NSHostingView(rootView: SharpeningSlider(percent: .constant(100)))
        XCTAssertLessThanOrEqual(slider.fittingSize.width, 236)
        XCTAssertLessThanOrEqual(slider.fittingSize.height, 78)
    }
}
