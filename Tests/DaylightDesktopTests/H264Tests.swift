import Metal
import os
import VideoToolbox
import XCTest
@testable import DaylightDesktop

final class H264Tests: XCTestCase {
    func testMultiSliceAnnexBWithPaddingAndEscapes() throws {
        let unit = try H264AccessUnit(annexB: Data([
            0, 0, 0, 0, 1, 9, 0xf0, 0, 0, 1, 0x67, 0x64, 0x11, 0, 0,
            0, 0, 0, 1, 0x68, 0x22, 0, 0, 1, 6, 0x80,
            0, 0, 0, 1, 0x65, 0, 0, 3, 1, 0x80, 0, 0, 1, 0x65, 0x33, 0, 0
        ]))
        XCTAssertEqual(unit.sps, Data([0x67, 0x64, 0x11]))
        XCTAssertEqual(unit.pps, Data([0x68, 0x22]))
        XCTAssertTrue(unit.isIDR)
        XCTAssertEqual(try unit.block.dataBytes(), Data([
            0, 0, 0, 2, 6, 0x80, 0, 0, 0, 6, 0x65, 0, 0, 3, 1, 0x80, 0, 0, 0, 2, 0x65, 0x33
        ]))
        let pFrame = try H264AccessUnit(annexB: Data([0xFA, 0, 0, 1, 0x41, 0x81]).dropFirst())
        XCTAssertFalse(pFrame.isIDR)
        XCTAssertEqual(try pFrame.block.dataBytes(), Data([0, 0, 0, 2, 0x41, 0x81]))
    }

    func testMalformedAndIncompletePicturesRequestIDR() {
        let decoder = H264Decoder()
        for input: [UInt8] in [
            [], [0], [0, 0, 1], [0, 0, 1, 0x65], [0, 0, 0, 2, 0x65, 1],
            [0, 0, 1, 0xe5, 1], [0, 0, 1, 7, 1], [1, 0, 0, 1, 0x41, 1],
            [0, 0, 1, 0x41, 1, 0, 0, 1], [0, 0, 1, 0x65, 1, 0, 0, 1, 0x41, 1]
        ] {
            XCTAssertThrowsError(try H264AccessUnit(annexB: Data(input)))
            XCTAssertFalse(decoder.submit(Data(input)))
        }
        XCTAssertFalse(decoder.submit(Data([0, 0, 1, 0x65, 1])))
        XCTAssertFalse(decoder.submit(Data([0, 0, 1, 0x41, 1])))
    }

    func testVideoToolboxRoundTripAndReconfiguration() throws {
        let decoder = H264Decoder()
        for (index, width) in [1920, 1280].enumerated() {
            let encoded = try encode(width: width, height: width * 9 / 16)
            XCTAssertEqual(encoded.count, 2)
            for (offset, data) in encoded.enumerated() {
                XCTAssertEqual(try H264AccessUnit(annexB: data).isIDR, offset == 0)
                XCTAssertTrue(decoder.submit(data))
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

    private func encode(width: Int, height: Int) throws -> [Data] {
        var session: VTCompressionSession?
        XCTAssertEqual(VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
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
