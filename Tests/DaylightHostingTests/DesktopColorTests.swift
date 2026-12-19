import CoreVideo
import Metal
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

/// Flat patches in the video-range NV12 format selected for display
/// capture. Sample the centres, away from chroma subsampling at edges.
private struct DesktopColors: Sendable {
    private let x = 64, y = 128, size = 64
    private let colors: [(UInt8, UInt8, UInt8)] = [
        (16, 128, 128), (32, 128, 128), (96, 128, 128), (160, 128, 128),
        (220, 128, 128), (235, 128, 128), (69, 106, 222), (160, 60, 46),
        (52, 208, 120), (196, 36, 138), (103, 198, 170), (181, 154, 42)
    ]

    func draw(_ pixels: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetWidth(pixels) >= x + size * colors.count,
              CVPixelBufferGetHeight(pixels) >= y + size,
              CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { return false }
        let ys = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let cs = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
        for (index, color) in colors.enumerated() {
            let left = x + index * size
            for row in y..<(y + size) {
                memset(luma + row * ys + left, Int32(color.0), size)
                if row.isMultiple(of: 2) {
                    let pairs = (chroma + row / 2 * cs + left).assumingMemoryBound(to: UInt8.self)
                    for column in stride(from: 0, to: size, by: 2) {
                        pairs[column] = color.1
                        pairs[column + 1] = color.2
                    }
                }
            }
        }
        return true
    }

    func reference(matrix: CFString, presenter: VideoPresenter, texture: MTLTexture) throws -> [Int] {
        let pixels = try HostVideoEncoder.testPattern(width: texture.width, height: texture.height)
        guard draw(pixels) else { throw MotionFixture.Failure.surface }
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return try render(DecodedFrame(number: 1, pixels: pixels), presenter: presenter, texture: texture)
    }

    func render(_ frame: DecodedFrame, presenter: VideoPresenter, texture: MTLTexture,
                sharpening: Double = 0) throws -> [Int] {
        let command = try XCTUnwrap(presenter.commands.makeCommandBuffer())
        try presenter.render(frame, to: texture, command: command, sharpening: sharpening)
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var channels = [Int]()
        var bytes = [UInt8](repeating: 0, count: 8 * 8 * 4)
        for i in colors.indices {
            let region = MTLRegionMake2D(x + i * size + size / 2 - 4, y + size / 2 - 4, 8, 8)
            texture.getBytes(&bytes, bytesPerRow: 8 * 4, from: region, mipmapLevel: 0)
            for channel in 0..<3 {
                let total = stride(from: channel, to: bytes.count, by: 4).reduce(0) { $0 + Int(bytes[$1]) }
                channels.append((total + 32) / 64)
            }
        }
        return channels
    }
}

extension LoopbackStreamTests {
    func testSDRDesktopColorsThroughMetalAt1440pAnd4K() async throws {
        let chart = DesktopColors()
        let presenter = try XCTUnwrap(VideoPresenter())
        let deadline = ContinuousClock.now + .seconds(5)
        while !presenter.sharpeningReady, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(presenter.sharpeningReady)
        let (host, run, endpoint, client, der) = try await pairedHost(allowHEVC: true)
        defer { host.stop() }
        for (width, height, bitrate) in [(2560, 1440, 35_000), (3840, 2160, 60_000)] {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            let texture = try XCTUnwrap(presenter.commands.device.makeTexture(descriptor: descriptor))
            let expected = try chart.reference(matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                                               presenter: presenter, texture: texture)
            // The first six patches are a neutral ramp from video black
            // (16) to video white (235). Check the rendered range too.
            XCTAssertEqual(expected.count, 12 * 3)
            XCTAssertTrue(expected.prefix(3).allSatisfy { $0 <= 2 })
            XCTAssertTrue(expected.dropFirst(5 * 3).prefix(3).allSatisfy { $0 >= 253 })
            func peakError(_ channels: [Int]) throws -> Int {
                XCTAssertEqual(channels.count, expected.count)
                return try XCTUnwrap(zip(channels, expected).map { abs($0 - $1) }.max())
            }
            let wrong = try chart.reference(matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                                            presenter: presenter, texture: texture)
            let wrongError = try peakError(wrong)
            XCTAssertGreaterThan(wrongError, 12)
            for codec in [HostVideoCodec.h264, .hevc] {
                // The capture and controller use Rec. 709. Check a source
                // which supplies the pixels without per-surface attachments.
                let source = try MotionFixture(width: width, height: height) { chart.draw($0) }
                try run.authorize(der, HostDesktop { _, _, _, _ in source }, [])
                let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: width,
                                                            height: height, fps: 60, bitrateKbps: bitrate)
                let decoder = VideoDecoder()
                try await receivePictures(launch, from: host, decoder: decoder,
                                          allowHEVC: codec == .hevc, expectedCodec: codec) {
                    let frame = try XCTUnwrap(decoder.latest)
                    for sharpening in [0.0, 1.0] {
                        let decoded = try chart.render(frame, presenter: presenter, texture: texture,
                                                       sharpening: sharpening)
                        let delta = try peakError(decoded)
                        print("Desktop SDR \(codec) \(width)x\(height) sharpening=\(sharpening) "
                            + "peak=\(delta) wrongMatrix=\(wrongError)")
                        XCTAssertLessThanOrEqual(delta, 8)
                    }
                    for (key, value) in [
                        (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
                        (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                        (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)
                    ] {
                        let actual = CVBufferCopyAttachment(frame.pixels, key, nil)
                        XCTAssertEqual(actual as? String, value as String, "\(key)")
                    }
                }
                try await expectDisconnect(host)
            }
        }
    }
}
