import AppKit
import SwiftUI
import XCTest
@testable import Daylight

@MainActor
final class PanelAppearanceTests: XCTestCase {
    // Render in a hidden window to exercise native foreground and background
    // resolution without a running app, network connection or clipboard.
    private func render(dark: Bool, compact: Bool) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let state = ClipboardAvailability(enabled: true, ready: false, busy: false,
                                          status: "SSH key login failed.", sunshinePaste: true)
        let panel = ClipboardPanel(state: state, host: "studio.example", attemptedUser: "alex",
                                   automatic: true, username: .constant("alex"), sunshinePaste: .constant(true),
                                   close: {}, connect: { _ in }, remember: {}, disable: {}, fetch: {})
            .frame(width: compact ? 312 : 354, height: compact ? 285 : nil)
            .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: panel)
        let bounds = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds))
        host.cacheDisplay(in: bounds, to: image)
        XCTAssertFalse(window.isVisible)
        return image
    }

    func testClipboardTitleContrastsWithSolidPanelInBothAppearances() throws {
        for dark in [false, true] {
            let image = try render(dark: dark, compact: false)
            let background = try XCTUnwrap(image.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB))
            XCTAssertEqual(background.alphaComponent, 1, accuracy: 0.01)
            XCTAssertEqual(background.redComponent, dark ? 0.12 : 1, accuracy: 0.15)
            let scale = CGFloat(image.pixelsWide) / image.size.width
            var ink = 0
            for y in Int(12 * scale)..<Int(40 * scale) {
                for x in Int(14 * scale)..<Int(110 * scale) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       abs(color.redComponent - background.redComponent) > 0.48 { ink += 1 }
                }
            }
            XCTAssertGreaterThan(ink, 30, "The clipboard title must be readable on its own surface.")
        }
    }

    func testShortClipboardPresentationFitsNarrowBounds() throws {
        for dark in [false, true] {
            let image = try render(dark: dark, compact: true)
            XCTAssertEqual(image.size, CGSize(width: 312, height: 285))
            XCTAssertEqual(image.colorAt(x: 4, y: 4)?.alphaComponent, 1)
        }
    }
}
