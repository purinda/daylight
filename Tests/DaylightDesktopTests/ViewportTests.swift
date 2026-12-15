import XCTest
@testable import DaylightDesktop

final class ViewportTests: XCTestCase {
    func testLetterboxAndDrag() {
        let viewport = Viewport(bounds: CGRect(x: 0, y: 0, width: 960, height: 600),
                                frameSize: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(viewport.rect, CGRect(x: 0, y: 30, width: 960, height: 540))
        XCTAssertNil(viewport.position(CGPoint(x: 480, y: 20)))
        XCTAssertNil(viewport.position(CGPoint(x: 480, y: 570)))
        XCTAssertEqual(viewport.position(CGPoint(x: 480, y: 300)),
                       PointerPosition(x: 960, y: 540, width: 1920, height: 1080))
        XCTAssertEqual(viewport.position(CGPoint(x: 959, y: 569)),
                       PointerPosition(x: 1919, y: 1079, width: 1920, height: 1080))
        XCTAssertEqual(viewport.position(CGPoint(x: -1, y: 580), dragging: true),
                       PointerPosition(x: 0, y: 1079, width: 1920, height: 1080))
        XCTAssertEqual(viewport.position(CGPoint(x: 970, y: 20), dragging: true),
                       PointerPosition(x: 1919, y: 0, width: 1920, height: 1080))
    }

    func testPillarboxAndInvalidSize() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 400)
        let viewport = Viewport(bounds: bounds, frameSize: CGSize(width: 800, height: 800))
        XCTAssertNil(viewport.position(CGPoint(x: 299, y: 0)))
        XCTAssertEqual(viewport.position(CGPoint(x: 699.9, y: 399.9)),
                       PointerPosition(x: 799, y: 799, width: 800, height: 800))
        for size in [CGSize.zero, CGSize(width: 1, height: 1), CGSize(width: 32768, height: 12)] {
            XCTAssertNil(Viewport(bounds: bounds, frameSize: size).position(.zero, dragging: true))
        }
    }
}
