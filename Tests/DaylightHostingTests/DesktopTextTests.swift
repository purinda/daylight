import CoreImage
import CoreText
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

/// Fixed small text over the stationary portion of the moving fixture.
/// Leave the sequence marker untouched and rasterize only once per test.
private struct DesktopText: Sendable {
    private let x = 64, y = 128
    private static let width = 640, height = 128
    private let samples: [UInt8]

    init() throws {
        let width = Self.width, height = Self.height
        var bytes = [UInt8](repeating: 235, count: width * height)
        try bytes.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            for row in 0..<6 {
                let bottom = row * 21
                let dark = row.isMultiple(of: 2)
                context.setFillColor(gray: CGFloat(dark ? 16 : 235) / 255, alpha: 1)
                context.fill(CGRect(x: 0, y: bottom, width: width, height: 21))
                context.setFillColor(gray: CGFloat(dark ? 235 : 16) / 255, alpha: 1)
                let font = CTFontCreateWithName("Menlo" as CFString, CGFloat(11 + row), nil)
                let line = "Daylight  0O 1Il 8B  [] {} ()  ~/Documents  0123456789  ++ = !="
                let text = NSAttributedString(string: line, attributes: [
                    .init(kCTFontAttributeName as String): font,
                    .init(kCTForegroundColorFromContextAttributeName as String): true
                ])
                context.textPosition = CGPoint(x: 4, y: bottom + 5)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
        }
        samples = bytes
    }

    func draw(_ pixels: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetWidthOfPlane(pixels, 0) >= x + Self.width,
              CVPixelBufferGetHeightOfPlane(pixels, 0) >= y + Self.height,
              CVPixelBufferLockBaseAddress(pixels, []) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return false }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        return samples.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            for row in 0..<Self.height {
                memcpy(luma + (row + y) * stride + x, base + row * Self.width, Self.width)
            }
            return true
        }
    }

    func read(_ pixels: CVPixelBuffer, using context: CIContext) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: samples.count)
        let region = CGRect(x: x, y: CVPixelBufferGetHeight(pixels) - y - Self.height,
                            width: Self.width, height: Self.height)
        context.render(CIImage(cvPixelBuffer: pixels), toBitmap: &bytes, rowBytes: Self.width,
                       bounds: region, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        return bytes
    }

    /// Count horizontal transitions through glyphs, ignoring background
    /// and the horizontal boundaries between light and dark rows.
    func retainedEdges(reference: [UInt8], decoded: [UInt8]) throws -> Double {
        guard reference.count == samples.count, decoded.count == samples.count else {
            throw MotionFixture.Failure.surface
        }
        var edges = 0, retained = 0
        for i in 1..<reference.count where !i.isMultiple(of: Self.width) {
            let before = Int(reference[i]) - Int(reference[i - 1])
            guard abs(before) >= 96 else { continue }
            edges += 1
            let after = Int(decoded[i]) - Int(decoded[i - 1])
            if before.signum() == after.signum(), 2 * abs(after) >= abs(before) { retained += 1 }
        }
        guard edges > 1_000 else { throw MotionFixture.Failure.marker }
        return Double(retained) / Double(edges)
    }
}

extension LoopbackStreamTests {
    func testDesktopTextDetectsHalfResolutionDetail() throws {
        let chart = try DesktopText()
        let source = try MotionFixture(width: 1280, height: 720) { chart.draw($0) }
        let reference = chart.read(try XCTUnwrap(source.latestVideo()), using: CIContext())
        XCTAssertEqual(try chart.retainedEdges(reference: reference, decoded: reference), 1)
        // Downsample each adjacent pair, then display it at the original size.
        var reduced = reference
        for i in stride(from: 0, to: reduced.count, by: 2) {
            reduced[i] = UInt8((Int(reference[i]) + Int(reference[i + 1])) / 2)
            reduced[i + 1] = reduced[i]
        }
        XCTAssertLessThan(try chart.retainedEdges(reference: reference, decoded: reduced), 0.75)
    }

    func testDesktopTextSurvivesMoving1440pAnd4KStreams() async throws {
        let chart = try DesktopText()
        let context = CIContext()
        let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: true)
        defer { host.stop() }
        let modes = [(2560, 1440, 35_000), (3840, 2160, 60_000)]
        for (width, height, bitrate) in modes {
            for codec in [HostVideoCodec.h264, .hevc] {
                let source = try MotionFixture(width: width, height: height) { chart.draw($0) }
                let reference = chart.read(try XCTUnwrap(source.latestVideo()), using: context)
                try run.authorize(der, HostDesktop { _, _, _, _ in source }, [])
                let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: width,
                                                            height: height, fps: 60, bitrateKbps: bitrate)
                let decoder = VideoDecoder()
                try await receivePictures(launch, from: host, decoder: decoder,
                                          allowHEVC: codec == .hevc, expectedCodec: codec) {
                    let pixels = try XCTUnwrap(decoder.latest?.pixels)
                    let decoded = chart.read(pixels, using: context)
                    let retained = try chart.retainedEdges(reference: reference, decoded: decoded)
                    print("Desktop text \(codec) \(width)x\(height) retained=\(String(format: "%.2f", retained * 100))%")
                    XCTAssertGreaterThan(retained, 0.95)
                }
                try await expectDisconnect(host)
            }
        }
    }
}
