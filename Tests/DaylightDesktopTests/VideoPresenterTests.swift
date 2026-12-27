import AppKit
import CoreText
import CoreVideo
import ImageIO
import Metal
import XCTest
@testable import DaylightDesktop

final class VideoPresenterTests: XCTestCase {
    @MainActor
    func testAViewWithoutASuccessfulDrawProducesNoJPEG() {
        _ = NSApplication.shared
        let view = DesktopView(frame: .zero)
        XCTAssertFalse(view.keepsLastFrame)
        view.keepsLastFrame = true
        XCTAssertNil(view.takeLastFrameJPEG())
        XCTAssertFalse(view.keepsLastFrame)
        view.keepsLastFrame = true
        view.shutdown()
        view.keepsLastFrame = true
        XCTAssertFalse(view.keepsLastFrame)
        XCTAssertNil(view.takeLastFrameJPEG())
    }

    func testOnlyTheLastSuccessfulDrawIsAvailableOnce() throws {
        let source = try colorBars(fullRange: false)
        var state = PresentationState()
        func begin(_ number: UInt64) {
            XCTAssertTrue(state.begin(.init(number: number, size: source.size, sharpening: 0)))
        }
        begin(1)
        state.finish(success: true, frame: source)
        XCTAssertNil(state.takeLastFrame(), "Retention is off by default")

        state.keepsLastFrame = true
        begin(2)
        state.finish(success: true, frame: .init(number: 2, pixels: source.pixels))
        begin(3)
        state.finish(success: true, frame: .init(number: 3, pixels: source.pixels))
        begin(4)
        state.finish(success: false, frame: .init(number: 4, pixels: source.pixels))
        begin(5)
        let last = try XCTUnwrap(state.takeLastFrame())
        XCTAssertEqual(last.number, 3)
        XCTAssertTrue(last.pixels === source.pixels)
        state.finish(success: true, frame: .init(number: 5, pixels: source.pixels))
        XCTAssertNil(state.takeLastFrame(), "A late command must not repopulate a consumed frame")

        state.keepsLastFrame = true
        begin(6)
        state.finish(success: true, frame: .init(number: 6, pixels: source.pixels))
        begin(7)
        state.keepsLastFrame = false
        state.keepsLastFrame = true
        state.finish(success: true, frame: .init(number: 7, pixels: source.pixels))
        XCTAssertNil(state.takeLastFrame(), "Re-enabling cannot resurrect either old draw")
    }

    func testJPEGConvertsBothRec709RangesToSRGBWithoutUpscaling() async throws {
        for fullRange in [false, true] {
            let frame = try colorBars(fullRange: fullRange)
            let result = await VideoPresenter.lastFrameJPEG(frame).value
            let data = try XCTUnwrap(result)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 64)
            XCTAssertEqual(image.height, 32)
            XCTAssertEqual(image.colorSpace?.name, CGColorSpace.sRGB)
            let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8,
                bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 32))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertLessThan(pixels[8 * 4], 10)
            XCTAssertGreaterThan(pixels[24 * 4], 245)
            XCTAssertTrue((110...155).contains(pixels[40 * 4]))
            XCTAssertGreaterThan(pixels[56 * 4], 235)
            XCTAssertLessThan(pixels[56 * 4 + 1], 30)
            XCTAssertLessThan(pixels[56 * 4 + 2], 30)
        }
    }

    @MainActor
    func testViewClampsSharpening() async {
        _ = NSApplication.shared
        let view = DesktopView(frame: .zero)
        defer { view.shutdown() }
        XCTAssertEqual(view.sharpening, 0)
        view.sharpening = -1
        XCTAssertEqual(view.sharpening, 0)
        view.sharpening = 0.25
        XCTAssertEqual(view.sharpening, 0.25)
        view.sharpening = 3
        XCTAssertEqual(view.sharpening, 1)
        view.sharpening = .nan
        XCTAssertEqual(view.sharpening, 0)
    }

    func testStillFrameRedrawsOncePerChangeWithOneCommandInFlight() {
        var state = PresentationState()
        let size = CGSize(width: 2560, height: 1440)
        let initial = PresentationRequest(number: 1, size: size, sharpening: 0)
        let adjusted = PresentationRequest(number: 1, size: size, sharpening: 0.25)
        XCTAssertTrue(state.begin(initial))
        XCTAssertFalse(state.begin(adjusted))
        state.finish(success: true)
        XCTAssertFalse(state.begin(initial))
        XCTAssertTrue(state.begin(adjusted))
        state.finish(success: false)
        XCTAssertTrue(state.begin(adjusted))
        state.finish(success: true)
        XCTAssertFalse(state.begin(adjusted))
        XCTAssertTrue(state.begin(initial))
        state.finish(success: true)
        XCTAssertTrue(state.begin(.init(number: 2, size: size, sharpening: 0)))
        state.finish(success: true)
        XCTAssertTrue(state.begin(.init(number: 2, size: CGSize(width: 3840, height: 2160), sharpening: 0)))
    }

    func testTextSharpensWithoutFringesAndUHDDownsamplingRejectsAliasing() throws {
        let presenter = try readyPresenter()
        for (source, width) in [(2560, 2560), (2560, 3840), (3840, 3840), (3840, 2560), (3840, 1920)] {
            try autoreleasepool {
                let frame = try textFrame(width: source)
                let texture = try makeTexture(presenter, width: width, height: width * 9 / 16)
                let mode = "\(source) → \(width)"
                func scaled(_ x: Int) -> Int { x * width / source }
                var previousContrast = 0
                for amount in [0.0, 0.25, 1.0] {
                    try render(frame, with: presenter, to: texture, amount: amount)
                    let stride = scaled(460)
                    let text = texture.pixels(0, scaled(24), stride, scaled(80)).map { Int($0 & 255) }
                    XCTAssertGreaterThanOrEqual(text.min()!, 58, mode)
                    XCTAssertLessThanOrEqual(text.max()!, 182, mode)
                    // Squared horizontal gradients measure the contrast of the glyph stems.
                    var contrast = 0
                    for x in 1..<text.count where x % stride != 0 {
                        let delta = text[x] - text[x - 1]
                        contrast += delta * delta
                    }
                    XCTAssertGreaterThan(contrast, previousContrast, mode)
                    previousContrast = contrast

                    // Hard edges and the very last pixels must not acquire halos or transparent seams.
                    let edge = texture.pixels(scaled(780), 0, scaled(40), 1).map { Int($0 & 255) }
                    XCTAssertEqual(edge.min()!, 60, accuracy: 2, mode)
                    XCTAssertEqual(edge.max()!, 180, accuracy: 2, mode)
                    XCTAssertEqual(texture.pixels(0, 0, 1, 1)[0], 0xffb4b4b4, mode)
                    XCTAssertEqual(texture.pixels(width - 1, texture.height - 1, 1, 1)[0], 0xff3c3c3c, mode)
                    if width < source {
                        let lines = texture.pixels(scaled(520), scaled(64), scaled(120), 1).map { Int($0 & 255) }
                        XCTAssertLessThanOrEqual(lines.max()! - lines.min()!, width == 1920 ? 3 : 22, mode)
                    }
                }
            }
        }
    }

    func testRec709RangeAndColorOnVideoSurfaces() throws {
        let presenter = try readyPresenter()
        let texture = try makeTexture(presenter, width: 64, height: 32)
        for fullRange in [false, true] {
            let frame = try colorBars(fullRange: fullRange)
            try render(frame, with: presenter, to: texture, amount: 0)
            let original = texture.pixels(0, 16, 64, 1)
            func rgb(_ pixel: UInt32) -> [Int] {
                [16, 8, 0].map { Int((pixel >> $0) & 255) }
            }
            XCTAssertTrue(rgb(original[8]).allSatisfy { $0 < 3 })
            XCTAssertTrue(rgb(original[24]).allSatisfy { $0 > 252 })
            let gray = rgb(original[40])
            XCTAssertLessThanOrEqual(gray.max()! - gray.min()!, 2)
            XCTAssertTrue(gray.allSatisfy { (110...155).contains($0) })
            let red = rgb(original[56])
            XCTAssertGreaterThan(red[0], 245)
            XCTAssertLessThan(red[1], 20)
            XCTAssertLessThan(red[2], 20)
            for amount in [0.25, 1, 0] {
                try render(frame, with: presenter, to: texture, amount: amount)
                let row = texture.pixels(0, 16, 64, 1)
                for x in [8, 24, 40, 56] { XCTAssertEqual(row[x], original[x]) }
                // Across color boundaries, a luma correction moves all RGB channels equally.
                for (before, after) in zip(original, row) {
                    let changes = zip(rgb(before), rgb(after)).map(-)
                    XCTAssertLessThanOrEqual(changes.max()! - changes.min()!, 1)
                }
                if amount == 0 { XCTAssertEqual(row, original) }
            }
        }
    }

    private func colorBars(fullRange: Bool) throws -> DecodedFrame {
        let format = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                               : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let buffer = try makeBuffer(64, 32, format)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma: [UInt8] = fullRange ? [0, 255, 128, 54] : [16, 235, 126, 63]
        let red: [UInt8] = fullRange ? [99, 255] : [102, 240]
        for plane in 0...1 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
                for x in 0..<64 {
                    let value = plane == 0 ? luma[x / 16] : (x < 48 ? 128 : red[x % 2])
                    row.storeBytes(of: value, toByteOffset: x, as: UInt8.self)
                }
            }
        }
        return DecodedFrame(number: 1, pixels: buffer)
    }

    private func textFrame(width: Int) throws -> DecodedFrame {
        let height = width * 9 / 16
        let buffer = try makeBuffer(width, height, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ))
        let ink = CGColor(srgbRed: 60/255, green: 60/255, blue: 60/255, alpha: 1)
        context.setFillColor(red: 180/255, green: 180/255, blue: 180/255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(ink)
        context.fill(CGRect(x: 800, y: 0, width: width - 800, height: height))
        for x in stride(from: 500, to: 700, by: 2) {
            context.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        let line = NSAttributedString(string: "if (value != 0) return 1Il_O0;", attributes: [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 22, nil),
            .init(kCTForegroundColorAttributeName as String): ink
        ])
        context.setShouldSmoothFonts(false)
        context.textPosition = CGPoint(x: 40, y: height - 76)
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        return DecodedFrame(number: 1, pixels: buffer)
    }

    private func makeBuffer(_ width: Int, _ height: Int, _ format: OSType) throws -> CVPixelBuffer {
        let attributes = [kCVPixelBufferMetalCompatibilityKey: true,
                          kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, attributes, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func readyPresenter() throws -> VideoPresenter {
        let presenter = try XCTUnwrap(VideoPresenter())
        let deadline = Date().addingTimeInterval(5)
        while !presenter.sharpeningReady && Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertTrue(presenter.sharpeningReady)
        return presenter
    }

    private func makeTexture(_ presenter: VideoPresenter, width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        return try XCTUnwrap(presenter.commands.device.makeTexture(descriptor: descriptor))
    }

    private func render(_ frame: DecodedFrame, with presenter: VideoPresenter,
                        to texture: MTLTexture, amount: Double) throws {
        let command = try XCTUnwrap(presenter.commands.makeCommandBuffer())
        try presenter.render(frame, to: texture, command: command, sharpening: amount)
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
    }
}

private extension MTLTexture {
    func pixels(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> [UInt32] {
        var values = [UInt32](repeating: 0, count: w * h)
        getBytes(&values, bytesPerRow: w * 4, from: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0)
        return values
    }
}
