#if DAYLIGHT_HOST_METRICS
import CoreVideo
import Foundation

extension HostVideoEncoder {
    /// Only the simulator benchmark requests this for a congested recovery.
    /// A per-frame base QP would disable normal rate control for the session.
    /// Instead reduce detail on just the forced IDR, keeping dimensions,
    /// chroma and encoder state unchanged for subsequent submissions.
    func encodeRecovery(_ buffer: CVPixelBuffer, frame: UInt64, capacityKbps: Int) throws {
        try encode(RecoveryKeyframe.filtered(buffer, capacityKbps: capacityKbps), frame: frame, forceKeyframe: true)
    }
}

enum RecoveryKeyframe {
    /// Experimental values for the 1080p NV12 reference workload. The
    /// block size controls spatial detail, not a hard encoded-byte limit.
    static func blockSize(capacityKbps: Int) -> Int {
        capacityKbps <= 1_800 ? 8 : 4
    }

    static func filtered(_ source: CVPixelBuffer, capacityKbps: Int) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              width.isMultiple(of: 2), height.isMultiple(of: 2) else {
            throw HostVideoEncoder.Failure.invalidFrame
        }
        var output: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        let status = CVPixelBufferCreate(nil, width, height, format, attributes as CFDictionary, &output)
        guard status == kCVReturnSuccess, let output else { throw HostVideoEncoder.Failure.videoToolbox(status) }
        CVBufferPropagateAttachments(source, output)
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
            throw HostVideoEncoder.Failure.invalidFrame
        }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else {
            throw HostVideoEncoder.Failure.invalidFrame
        }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(source, 0)?.assumingMemoryBound(to: UInt8.self),
              let uv = CVPixelBufferGetBaseAddressOfPlane(source, 1),
              let luma = CVPixelBufferGetBaseAddressOfPlane(output, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(output, 1) else {
            throw HostVideoEncoder.Failure.invalidFrame
        }

        let inputUV = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        let outputUV = CVPixelBufferGetBytesPerRowOfPlane(output, 1)
        for row in 0..<(height / 2) { memcpy(chroma + row * outputUV, uv + row * inputUV, width) }

        let block = blockSize(capacityKbps: capacityKbps)
        let inputY = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        let outputY = CVPixelBufferGetBytesPerRowOfPlane(output, 0)
        for top in stride(from: 0, to: height, by: block) {
            let rows = min(block, height - top)
            let first = luma + top * outputY
            for left in stride(from: 0, to: width, by: block) {
                let columns = min(block, width - left)
                var total = 0
                for row in 0..<rows {
                    let pixels = y + (top + row) * inputY + left
                    for x in 0..<columns { total += Int(pixels[x]) }
                }
                let count = rows * columns
                memset(first + left, Int32((total + count / 2) / count), columns)
            }
            for row in 1..<rows { memcpy(first + row * outputY, first, width) }
        }
        return output
    }
}
#endif
