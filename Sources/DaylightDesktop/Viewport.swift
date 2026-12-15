import CoreGraphics

struct PointerPosition: Equatable {
    let x, y, width, height: Int16
}

/// View and pointer coordinates both use a top-left origin.
struct Viewport {
    let rect: CGRect
    let size: CGSize

    init(bounds: CGRect, frameSize: CGSize) {
        size = frameSize
        guard !bounds.isEmpty, frameSize.width > 0, frameSize.height > 0 else {
            rect = .zero
            return
        }
        let scale = min(bounds.width / frameSize.width, bounds.height / frameSize.height)
        let width = frameSize.width * scale
        let height = frameSize.height * scale
        rect = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    func position(_ point: CGPoint, dragging: Bool = false) -> PointerPosition? {
        guard !rect.isEmpty, point.x.isFinite, point.y.isFinite,
              dragging || rect.contains(point),
              let width = Int16(exactly: size.width), let height = Int16(exactly: size.height),
              width >= 2, height >= 2 else { return nil }

        func pixel(_ offset: CGFloat, in length: CGFloat, extent: Int16) -> Int16 {
            // The last whole point inside a downscaled picture must still reach
            // the last source pixel, even on a 1x display.
            if offset <= 0 { return 0 }
            if offset >= length - 1 { return extent - 1 }
            return Int16(offset / length * CGFloat(extent))
        }
        // common-c subtracts one from the reference dimensions on the wire.
        return PointerPosition(x: pixel(point.x - rect.minX, in: rect.width, extent: width),
                               y: pixel(point.y - rect.minY, in: rect.height, extent: height),
                               width: width, height: height)
    }
}
