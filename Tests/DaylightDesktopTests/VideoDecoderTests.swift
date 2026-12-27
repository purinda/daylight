import ImageIO
import Metal
import os
import VideoToolbox
import XCTest
@testable import DaylightDesktop

final class VideoDecoderTests: XCTestCase {
    func testMultiSliceAnnexBWithPaddingAndEscapes() throws {
        let unit = try VideoAccessUnit(annexB: Data([
            0, 0, 0, 0, 1, 9, 0xf0, 0, 0, 1, 0x67, 0x64, 0x11, 0, 0,
            0, 0, 0, 1, 0x68, 0x22, 0, 0, 1, 6, 0x80,
            0, 0, 0, 1, 0x65, 0, 0, 3, 1, 0x80, 0, 0, 1, 0x65, 0x33, 0, 0
        ]))
        XCTAssertEqual(unit.sps, Data([0x67, 0x64, 0x11]))
        XCTAssertEqual(unit.pps, Data([0x68, 0x22]))
        XCTAssertTrue(unit.isRandomAccess)
        XCTAssertEqual(try unit.block.dataBytes(), Data([
            0, 0, 0, 2, 6, 0x80, 0, 0, 0, 6, 0x65, 0, 0, 3, 1, 0x80, 0, 0, 0, 2, 0x65, 0x33
        ]))
        let pFrame = try VideoAccessUnit(annexB: Data([0xFA, 0, 0, 1, 0x41, 0x81]).dropFirst())
        XCTAssertFalse(pFrame.isRandomAccess)
        XCTAssertEqual(try pFrame.block.dataBytes(), Data([0, 0, 0, 2, 0x41, 0x81]))
    }

    func testMalformedAndIncompletePicturesRequestIDR() {
        let decoder = VideoDecoder()
        for input: [UInt8] in [
            [], [0], [0, 0, 1], [0, 0, 1, 0x65], [0, 0, 0, 2, 0x65, 1],
            [0, 0, 1, 0xe5, 1], [0, 0, 1, 7, 1], [1, 0, 0, 1, 0x41, 1],
            [0, 0, 1, 0x41, 1, 0, 0, 1], [0, 0, 1, 0x65, 1, 0, 0, 1, 0x41, 1]
        ] {
            XCTAssertThrowsError(try VideoAccessUnit(annexB: Data(input)))
            XCTAssertFalse(decoder.submit(Data(input)))
        }
        XCTAssertFalse(decoder.submit(Data([0, 0, 1, 0x65, 1])))
        XCTAssertFalse(decoder.submit(Data([0, 0, 1, 0x41, 1])))
    }

    func testHEVCHeaderValidationAndRandomAccess() throws {
        let hevc = kCMVideoCodecType_HEVC
        for bytes: [UInt8] in [[0, 0, 1, 38, 1], [0, 0, 1, 38, 0, 0x80],
                               [0, 0, 1, 39, 1, 0x80], [0, 0, 1, 38, 9, 0x80],
                               [0, 0, 1, 64, 1, 0x80], [0, 0, 1, 78, 1, 0x80]] {
            XCTAssertThrowsError(try VideoAccessUnit(annexB: Data(bytes), codec: hevc))
        }
        let cra = Data([0, 0, 1, 42, 1, 0x80])
        XCTAssertTrue(try VideoAccessUnit(annexB: cra, codec: hevc).isRandomAccess)
        XCTAssertFalse(VideoDecoder().submit(cra, codec: hevc), "Incomplete HEVC parameters")
        XCTAssertThrowsError(try VideoAccessUnit(annexB: cra, codec: kCMVideoCodecType_VP9))
    }

    func testHEVCVideoToolboxRoundTripAndReconfiguration() throws {
        try XCTSkipUnless(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
        try roundTrip(codec: kCMVideoCodecType_HEVC)
    }

    func testH264VideoToolboxRoundTripAndReconfiguration() throws {
        try roundTrip(codec: kCMVideoCodecType_H264)
    }

    func testTheBoundedJPEGKeepsTheDecodedOrientationAcrossShutdown() async throws {
        for (width, height, targetWidth, targetHeight) in [(1920, 1080, 960, 540), (1080, 1920, 540, 960)] {
            let decoder = VideoDecoder()
            let first = try XCTUnwrap(encode(width: width, height: height).first)
            XCTAssertTrue(decoder.submit(first))
            let deadline = ContinuousClock.now + .seconds(3)
            while decoder.latest == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let frame = try XCTUnwrap(decoder.latest)
            XCTAssertTrue(decoder.contains(frame))
            let encoding = VideoPresenter.lastFrameJPEG(frame)
            decoder.shutdown()
            XCTAssertFalse(decoder.contains(frame))
            let result = await encoding.value
            let data = try XCTUnwrap(result)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, targetWidth)
            XCTAssertEqual(image.height, targetHeight)
            let gray = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            gray.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            let pixels = try XCTUnwrap(gray.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertGreaterThan(pixels[0], 225)
            XCTAssertLessThan(pixels[255], 30)
        }
    }

    private func roundTrip(codec: CMVideoCodecType) throws {
        let decoder = VideoDecoder()
        for (index, width) in [1920, 1280].enumerated() {
            let encoded = try encode(width: width, height: width * 9 / 16, codec: codec)
            XCTAssertEqual(encoded.count, 2)
            for (offset, data) in encoded.enumerated() {
                let picture = try VideoAccessUnit(annexB: data, codec: codec)
                XCTAssertEqual(picture.isRandomAccess, offset == 0)
                if offset == 0 {
                    XCTAssertNotNil(picture.sps)
                    XCTAssertNotNil(picture.pps)
                    XCTAssertEqual(picture.vps != nil, codec == kCMVideoCodecType_HEVC)
                }
                XCTAssertTrue(decoder.submit(data, codec: codec))
            }
            let number = UInt64((index + 1) * 2)
            let deadline = Date().addingTimeInterval(3)
            while decoder.latest?.number != number, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            let frame = try XCTUnwrap(decoder.latest)
            XCTAssertEqual(frame.number, number)
            XCTAssertEqual(frame.size, CGSize(width: width, height: width * 9 / 16))
            XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixels))
            try checkOrientation(frame)
        }
        XCTAssertFalse(decoder.submit(Data()))
        XCTAssertFalse(decoder.submit(Data([0, 0, 1, 0x41, 1])))
        decoder.shutdown()
        XCTAssertNil(decoder.latest)
        XCTAssertFalse(decoder.submit(try XCTUnwrap(encode(width: 320, height: 240).first)))
    }

    private func encode(width: Int, height: Int, codec: CMVideoCodecType = kCMVideoCodecType_H264) throws -> [Data] {
        var session: VTCompressionSession?
        XCTAssertEqual(VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: codec,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        ), noErr)
        let encoder = try XCTUnwrap(session)
        defer { VTCompressionSessionInvalidate(encoder) }
        XCTAssertEqual(VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AllowFrameReordering,
                                            value: kCFBooleanFalse), noErr)

        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                           nil, &buffer), kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
        let half = CVPixelBufferGetBytesPerRow(image) * height / 2
        memset(bytes, 255, half)
        memset(bytes + half, 0, half)
        CVPixelBufferUnlockBaseAddress(image, [])

        let result = OSAllocatedUnfairLock(initialState: [Data]())
        for index in 0...1 {
            XCTAssertEqual(VTCompressionSessionEncodeFrame(
                encoder, imageBuffer: image, presentationTimeStamp: CMTime(value: Int64(index), timescale: 60),
                duration: CMTime(value: 1, timescale: 60), frameProperties: nil, infoFlagsOut: nil
            ) { status, _, sample in
                guard status == noErr, let sample, let data = Self.annexB(sample, idr: index == 0) else { return }
                result.withLock { $0.append(data) }
            }, noErr)
        }
        XCTAssertEqual(VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid), noErr)
        return result.withLock { $0 }
    }

    private static func annexB(_ sample: CMSampleBuffer, idr: Bool) -> Data? {
        guard let format = sample.formatDescription,
              let avcc = try? sample.dataBuffer?.dataBytes() else { return nil }
        var data = Data()
        if idr {
            for parameter in format.parameterSets {
                data.append(contentsOf: [0, 0, 0, 1])
                data.append(contentsOf: parameter)
            }
        }
        var cursor = 0
        while cursor + 4 <= avcc.count {
            let count = avcc[cursor..<(cursor + 4)].reduce(0) { $0 * 256 + Int($1) }
            cursor += 4
            guard cursor + count <= avcc.count else { return nil }
            data.append(contentsOf: [0, 0, 1])
            data.append(avcc[cursor..<(cursor + count)])
            cursor += count
        }
        return data
    }

    private func checkOrientation(_ frame: DecodedFrame) throws {
        let presenter = try XCTUnwrap(VideoPresenter())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 64, height: 32, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let texture = try XCTUnwrap(presenter.commands.device.makeTexture(descriptor: descriptor))
        let command = try XCTUnwrap(presenter.commands.makeCommandBuffer())
        try presenter.render(frame, to: texture, command: command)
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var bytes = [UInt8](repeating: 0, count: 64 * 32 * 4)
        texture.getBytes(&bytes, bytesPerRow: 64 * 4, from: MTLRegionMake2D(0, 0, 64, 32), mipmapLevel: 0)
        XCTAssertGreaterThan(bytes[0], 225)
        XCTAssertLessThan(bytes[bytes.count - 4], 30)
    }

    func testPresentationCountsOnlyDistinctConfirmedFramesInLastSecond() {
        var history = PresentationHistory()
        history.record(number: 1, time: 89.8)
        history.record(number: 2, time: 90.1)
        history.record(number: 2, time: 90.2)
        history.record(number: 3, time: 0)
        history.record(number: 4, time: 90.5)
        XCTAssertEqual(history.count(at: 90.6), 3)
        XCTAssertEqual(history.count(at: 91), 2)
        XCTAssertEqual(history.count(at: 91.5), 0)
    }
}
