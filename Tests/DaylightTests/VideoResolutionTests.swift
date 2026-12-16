import AppKit
import XCTest
@testable import Daylight

final class VideoResolutionTests: XCTestCase {
    func testPresetsIgnoreUnavailableDisplayAndCustomFields() throws {
        for (mode, width, height): (VideoResolution, Int, Int) in [
            (.hd, 1280, 720), (.fullHD, 1920, 1080), (.qhd, 2560, 1440), (.uhd, 3840, 2160)
        ] {
            let size = try XCTUnwrap(mode.resolved(displayPixels: .zero, customWidth: -1, customHeight: -1))
            XCTAssertEqual(size.width, width)
            XCTAssertEqual(size.height, height)
        }
        XCTAssertEqual(VideoResolution.matchDisplay.title, "Match Mac Display")
        XCTAssertEqual(VideoResolution.custom.title, "Custom")
        XCTAssertEqual(Set(VideoResolution.allCases.map(\.title)).count, 6)
    }

    @MainActor
    func testSelectedDisplayUsesFullRetinaBackingSize() async throws {
        let pixels = VideoResolution.displayPixels(for: RetinaScreen())
        XCTAssertEqual(pixels, CGSize(width: 3024, height: 1964))
        let size = try XCTUnwrap(match(pixels))
        XCTAssertEqual(size.width, 3024)
        XCTAssertEqual(size.height, 1964)
        XCTAssertNil(match(VideoResolution.displayPixels(for: nil)))
    }

    func testDisplayScalesBothAxesTogetherAndPreservesOrientation() throws {
        for (width, height, expectedWidth, expectedHeight): (Int, Int, Int, Int) in [
            (3440, 1440, 3440, 1440), (1365, 767, 1364, 766),
            (4096, 2160, 4096, 2160), (5120, 1440, 4096, 1152),
            (5120, 2880, 4096, 2304), (6016, 3384, 4096, 2304),
            (7680, 4320, 4096, 2304), (5120, 5120, 4096, 4096)
        ] {
            let landscape = try XCTUnwrap(match(CGSize(width: width, height: height)))
            XCTAssertEqual(landscape.width, expectedWidth)
            XCTAssertEqual(landscape.height, expectedHeight)
            let portrait = try XCTUnwrap(match(CGSize(width: height, height: width)))
            XCTAssertEqual(portrait.width, expectedHeight)
            XCTAssertEqual(portrait.height, expectedWidth)
        }
    }

    func testDisplayFitRoundsToEvenPixelsWithoutUpscaling() throws {
        for screen in [CGSize(width: 4480, height: 2520), CGSize(width: 2160, height: 4992),
                       CGSize(width: 6144, height: 3457), CGSize(width: 6017, height: 3071)] {
            let size = try XCTUnwrap(match(screen))
            let scale = min(1, 4096 / max(screen.width, screen.height))
            for (pixels, original) in [(size.width, screen.width), (size.height, screen.height)] {
                XCTAssertTrue(pixels.isMultiple(of: 2))
                XCTAssertTrue((2...4096).contains(pixels))
                XCTAssertLessThanOrEqual(CGFloat(pixels), original)
                XCTAssertEqual(CGFloat(pixels), original * scale, accuracy: 1)
            }
        }
    }

    func testImpossibleDisplaySizesFailWithoutUsingCustomFields() {
        for invalid in [CGFloat.zero, 1, -20, .infinity, -.infinity, .nan, .greatestFiniteMagnitude] {
            XCTAssertNil(match(CGSize(width: invalid, height: 1080)))
            XCTAssertNil(match(CGSize(width: 1920, height: invalid)))
        }
    }

    func testCustomIsExactOrRejectedOnEitherAxis() throws {
        func custom(_ width: Int, _ height: Int) -> (width: Int, height: Int)? {
            VideoResolution.custom.resolved(displayPixels: .zero, customWidth: width, customHeight: height)
        }
        for (width, height) in [(2, 2), (4096, 4096), (3024, 1964), (1080, 1920), (3440, 1440)] {
            let result = try XCTUnwrap(custom(width, height))
            XCTAssertEqual(result.width, width)
            XCTAssertEqual(result.height, height)
        }
        for invalid in [Int.min, -2, 0, 1, 3, 1079, 4095, 4097, 4098, Int.max] {
            XCTAssertNil(custom(invalid, 1080))
            XCTAssertNil(custom(1920, invalid))
        }
    }

    private func match(_ pixels: CGSize) -> (width: Int, height: Int)? {
        VideoResolution.matchDisplay.resolved(displayPixels: pixels, customWidth: 1920, customHeight: 1080)
    }
}

private final class RetinaScreen: NSScreen {
    override var frame: CGRect { CGRect(x: -1512, y: 123, width: 1512, height: 982) }
    override var visibleFrame: CGRect { frame.insetBy(dx: 0, dy: 32) }
    override func convertRectToBacking(_ rect: NSRect) -> NSRect {
        CGRect(x: 0, y: 0, width: rect.width * 2, height: rect.height * 2)
    }
}
