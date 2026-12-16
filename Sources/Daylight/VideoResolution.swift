import AppKit

/// The requested stream size. Sunshine's advertised modes don't tell us
/// the current size of the Linux desktop.
enum VideoResolution: String, CaseIterable, Codable, Sendable {
    case hd, fullHD, qhd, uhd, matchDisplay, custom

    var title: String {
        switch self {
        case .hd: return "720p HD"
        case .fullHD: return "1080p Full HD"
        case .qhd: return "1440p QHD"
        case .uhd: return "4K UHD (2160p)"
        case .matchDisplay: return "Match Mac Display"
        case .custom: return "Custom"
        }
    }

    @MainActor
    static func displayPixels(for screen: NSScreen?) -> CGSize {
        guard let screen else { return .zero }
        return screen.convertRectToBacking(screen.frame).size
    }

    func resolved(displayPixels: CGSize, customWidth: Int, customHeight: Int) -> (width: Int, height: Int)? {
        switch self {
        case .hd: return (1280, 720)
        case .fullHD: return (1920, 1080)
        case .qhd: return (2560, 1440)
        case .uhd: return (3840, 2160)
        case .custom:
            guard (2...4096).contains(customWidth), (2...4096).contains(customHeight),
                  customWidth.isMultiple(of: 2), customHeight.isMultiple(of: 2) else { return nil }
            return (customWidth, customHeight)
        case .matchDisplay:
            let width = displayPixels.width
            let height = displayPixels.height
            guard width.isFinite, height.isFinite, width >= 2, height >= 2 else { return nil }

            // Fit both axes at one scale, then choose the nearest even pixel
            // count on each axis without exceeding the display or stream limit.
            let scale = min(1, 4096 / max(width, height))
            func even(_ pixels: CGFloat) -> Int {
                Int(min((pixels / 2).rounded(.down), (pixels * scale / 2).rounded())) * 2
            }
            let result = (even(width), even(height))
            guard result.0 >= 2, result.1 >= 2 else { return nil }
            return result
        }
    }
}
