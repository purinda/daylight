import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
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

struct PresentationRequest: Equatable {
    let number: UInt64
    let size: CGSize
    let sharpening: Double
}

/// Only a completed draw satisfies a request. A display tick can retry
/// a missed drawable or pick up the latest settings after a busy frame.
struct PresentationState {
    private var submitted: PresentationRequest?
    private var completed: PresentationRequest?
    // Keep only a reference to an existing decoder surface when requested.
    // A frame already in flight when retention is enabled is not eligible.
    private var retainSubmission = false
    private var lastFrame: DecodedFrame?
    var keepsLastFrame = false {
        didSet {
            if !keepsLastFrame {
                retainSubmission = false
                lastFrame = nil
            }
        }
    }

    mutating func begin(_ request: PresentationRequest) -> Bool {
        guard submitted == nil, request != completed else { return false }
        submitted = request
        retainSubmission = keepsLastFrame
        return true
    }

    mutating func finish(success: Bool, frame: DecodedFrame? = nil) {
        if success {
            completed = submitted
            if retainSubmission, let frame, frame.number == submitted?.number { lastFrame = frame }
        }
        retainSubmission = false
        submitted = nil
    }

    mutating func takeLastFrame() -> DecodedFrame? {
        defer { keepsLastFrame = false }
        return lastFrame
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
    private let state = OSAllocatedUnfairLock(initialState: PresentationState())
    private let history = OSAllocatedUnfairLock(initialState: PresentationHistory())
    private let sharpener = OSAllocatedUnfairLock<LumaSharpener?>(initialState: nil)
    private var intermediate: MTLTexture?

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
        // First use can compile Metal code. Keep both the UI and the render
        // queue free to present the unfiltered picture while it prepares.
        DispatchQueue.global(qos: .userInitiated).async { [sharpener] in
            let pipeline = LumaSharpener(device: device)
            sharpener.withLock { $0 = pipeline }
        }
    }

    var fps: Int { history.withLock { $0.count(at: CACurrentMediaTime()) } }
    var sharpeningReady: Bool { sharpener.withLock { $0 != nil } }
    var keepsLastFrame: Bool {
        get { state.withLock { $0.keepsLastFrame } }
        set { state.withLock { $0.keepsLastFrame = newValue } }
    }

    func takeLastFrame() -> DecodedFrame? { state.withLock { $0.takeLastFrame() } }

    static func clampedSharpening(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    @MainActor
    func present(_ frame: DecodedFrame, sharpening: Double) {
        let size = layer.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        let request = PresentationRequest(number: frame.number, size: size,
                                          sharpening: sharpeningReady ? sharpening : 0)
        guard state.withLockIfAvailable({ $0.begin(request) }) == true else { return }
        queue.async { [self] in
            autoreleasepool {
                guard let drawable = layer.nextDrawable(),
                      let command = commands.makeCommandBuffer(),
                      (try? render(frame, to: drawable.texture, command: command,
                                   sharpening: request.sharpening)) != nil else {
                    state.withLock { $0.finish(success: false) }
                    return
                }
                drawable.addPresentedHandler { [history, number = frame.number] drawable in
                    history.withLock { $0.record(number: number, time: drawable.presentedTime) }
                }
                command.addCompletedHandler { [state, frame] buffer in
                    state.withLock { $0.finish(success: buffer.status == .completed, frame: frame) }
                }
                command.present(drawable)
                command.commit()
            }
        }
    }

    /// The source already has the desktop's orientation. Only a Metal
    /// destination needs the vertical flip used by the display path.
    static func lastFrameJPEG(_ frame: DecodedFrame) -> Task<Data?, Never> {
        Task.detached(priority: .utility) {
            autoreleasepool {
                guard !Task.isCancelled, let color = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
                let source = CIImage(cvPixelBuffer: frame.pixels)
                let size = source.extent.size
                guard size == frame.size, size.width >= 2, size.height >= 2 else { return nil }
                let ratio = min(1, 960 / max(size.width, size.height))
                let target = CGRect(x: 0, y: 0, width: max(1, (size.width * ratio).rounded()),
                                    height: max(1, (size.height * ratio).rounded()))
                let image = scale(source, to: target).settingProperties([:])
                let context = CIContext(options: [.cacheIntermediates: false])
                let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
                let data = context.jpegRepresentation(of: image, colorSpace: color, options: [quality: 0.82])
                return Task.isCancelled ? nil : data
            }
        }
    }

    private static func scale(_ image: CIImage, to target: CGRect) -> CIImage {
        guard image.extent.size != target.size else { return image }
        let x = target.width / image.extent.width
        let y = target.height / image.extent.height
        let edges = image.clampedToExtent()
        // At 2:1 each target pixel covers a complete 2x2 block. Core Image
        // also prefilters larger reductions before its final resampling.
        if x <= 0.5 && y <= 0.5 {
            return edges.transformed(by: CGAffineTransform(scaleX: x, y: y),
                                     highQualityDownsample: true).cropped(to: target)
        }
        // A nonnegative cubic kernel avoids bright and dark fringes. Widen
        // the footprint as the image shrinks, up to B = 0.6 at UHD → 1440p.
        // At native size and above, retain the intensity of single-pixel lines.
        let scaler = CIFilter.bicubicScaleTransform()
        scaler.inputImage = edges
        scaler.scale = Float(y)
        scaler.aspectRatio = Float(x / y)
        let reduction = 1 - min(1, x, y)
        scaler.parameterB = 0.6 * min(1, Float(reduction * 3))
        scaler.parameterC = 0
        return (scaler.outputImage ?? edges.transformed(
            by: CGAffineTransform(scaleX: x, y: y), highQualityDownsample: true
        )).cropped(to: target)
    }

    private func scaledTexture(for target: MTLTexture) -> MTLTexture? {
        if let intermediate, intermediate.width == target.width, intermediate.height == target.height {
            return intermediate
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: target.width, height: target.height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderWrite, .shaderRead]
        intermediate = commands.device.makeTexture(descriptor: descriptor)
        return intermediate
    }

    func render(_ frame: DecodedFrame, to texture: MTLTexture, command: MTLCommandBuffer,
                sharpening: Double = 0) throws {
        let image = CIImage(cvPixelBuffer: frame.pixels)
        let target = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let scaled = Self.scale(image, to: target)
        let amount = Self.clampedSharpening(sharpening)
        func draw(to output: MTLTexture) throws {
            let destination = CIRenderDestination(mtlTexture: output, commandBuffer: command)
            destination.isFlipped = true // Metal's first row is the top of the desktop.
            destination.colorSpace = colorSpace
            try context.startTask(toRender: scaled, from: target, to: destination, at: .zero)
        }
        if amount > 0, let pipeline = sharpener.withLock({ $0 }), let staging = scaledTexture(for: texture) {
            try draw(to: staging)
            if pipeline.encode(source: staging, target: texture, amount: Float(amount), command: command) {
                return
            }
        }
        intermediate = nil
        try draw(to: texture)
    }
}
