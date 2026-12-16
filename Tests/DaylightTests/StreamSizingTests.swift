import AppKit
import XCTest
@testable import Daylight

final class StreamSizingTests: XCTestCase {
    func testNoWindowChangeBeforePicture() {
        for video in [CGSize.zero, CGSize(width: 0, height: 700), CGSize(width: CGFloat.infinity, height: 800)] {
            XCTAssertNil(VideoWindowFit(video: video, width: 990, available: CGSize(width: 1100, height: 810), scale: 2))
        }
    }

    func testSameWidthAdaptsToActualDecodedShape() throws {
        let bounds = CGSize(width: 1680, height: 1000)
        let wide = try XCTUnwrap(VideoWindowFit(video: CGSize(width: 1920, height: 1080), width: 960,
                                                available: bounds, scale: 2))
        XCTAssertEqual(wide.size, CGSize(width: 960, height: 540))
        let square = try XCTUnwrap(VideoWindowFit(video: CGSize(width: 1024, height: 768), width: 960,
                                                  available: bounds, scale: 1))
        XCTAssertEqual(square.size, CGSize(width: 960, height: 720))
    }

    func testWholePictureFitsAtRetinaAndStandardScales() throws {
        let screen = CGSize(width: 1072, height: 698)
        for scale: CGFloat in [1, 2] {
            for video in [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920),
                          CGSize(width: 1438, height: 899), CGSize(width: 5120, height: 1440),
                          CGSize(width: 768, height: 1024), CGSize(width: 980, height: 980)] {
                for width: CGFloat in [320, 800, 3000] {
                    let fit = try XCTUnwrap(VideoWindowFit(video: video, width: width, available: screen, scale: scale))
                    for size in [fit.minimum, fit.size, fit.maximum] {
                        XCTAssertLessThanOrEqual(size.width, screen.width)
                        XCTAssertLessThanOrEqual(size.height, screen.height)
                        let ratio = video.width / video.height
                        XCTAssertEqual(size.width, size.height * ratio, accuracy: max(1, ratio) / scale)
                        XCTAssertEqual(size.width * scale, floor(size.width * scale))
                        XCTAssertEqual(size.height * scale, floor(size.height * scale))
                    }
                    XCTAssertGreaterThanOrEqual(fit.size.width, fit.minimum.width)
                    XCTAssertLessThanOrEqual(fit.size.height, fit.maximum.height)
                }
            }
        }
    }

    func testMovingBetweenDisplaysWithDifferentOrigins() {
        let display = CGRect(x: -1440, y: 200, width: 1440, height: 850)
        let frame = CGRect(x: -2300, y: 800, width: 920, height: 680)
        let fitted = VideoWindowFit.place(frame, in: display)
        XCTAssertTrue(display.contains(fitted))
        XCTAssertEqual(fitted.size, frame.size)
        XCTAssertEqual(fitted.origin, CGPoint(x: -1440, y: 370))
        XCTAssertEqual(VideoWindowFit.place(fitted, in: display), fitted)
    }
}
