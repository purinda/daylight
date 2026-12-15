import CoreImage
import Metal
import os
import QuartzCore

struct PresentationHistory {
    private var lastNumber: UInt64 = 0
    private var times: [CFTimeInterval] = []

    mutating func record(number: UInt64, time: CFTimeInterval) {
        guard time > 0, number > lastNumber else { return }
        lastNumber = number
        times.removeAll { $0 <= time - 1 }
        times.append(time)
    }

    func count(at now: CFTimeInterval) -> Int {
        times.filter { $0 > now - 1 && $0 <= now }.count
    }
}

/// Metal-backed Core Image reads the decoder's IOSurfaces directly. Keep
/// drawable acquisition off the event thread, including during live resize.
final class VideoPresenter: @unchecked Sendable {
    let layer = CAMetalLayer()
    let commands: MTLCommandQueue
    private let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private let queue = DispatchQueue(label: "Daylight.render", qos: .userInteractive)
    private let available = DispatchSemaphore(value: 1)
    private let history = OSAllocatedUnfairLock(initialState: PresentationHistory())
    private var lastNumber: UInt64 = 0
    private var lastSize = CGSize.zero

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else {
            return nil
        }
        self.commands = commands
        context = CIContext(mtlCommandQueue: commands, options: [.cacheIntermediates: false])
        layer.device = device
        layer.framebufferOnly = false
        layer.colorspace = colorSpace
        layer.pixelFormat = .bgra8Unorm
    }

    var fps: Int { history.withLock { $0.count(at: CACurrentMediaTime()) } }

    @MainActor
    func present(_ frame: DecodedFrame) {
        let size = layer.drawableSize
        guard size.width > 0, size.height > 0,
              available.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            autoreleasepool {
                guard lastNumber != frame.number || lastSize != size,
                      let drawable = layer.nextDrawable(),
                      let command = commands.makeCommandBuffer(),
                      (try? render(frame, to: drawable.texture, command: command)) != nil else {
                    available.signal()
                    return
                }
                lastNumber = frame.number
                lastSize = size
                drawable.addPresentedHandler { [history, number = frame.number] drawable in
                    history.withLock { $0.record(number: number, time: drawable.presentedTime) }
                }
                command.addCompletedHandler { [available, frame] _ in
                    withExtendedLifetime(frame) { _ = available.signal() }
                }
                command.present(drawable)
                command.commit()
            }
        }
    }

    func render(_ frame: DecodedFrame, to texture: MTLTexture, command: MTLCommandBuffer) throws {
        let image = CIImage(cvPixelBuffer: frame.pixels)
        let target = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let scaled = image.clampedToExtent().transformed(by: CGAffineTransform(
            scaleX: target.width / image.extent.width, y: target.height / image.extent.height
        ))
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: command)
        destination.isFlipped = true // Metal's first row is the top of the desktop.
        destination.colorSpace = colorSpace
        try context.startTask(toRender: scaled, from: target, to: destination, at: .zero)
    }
}
