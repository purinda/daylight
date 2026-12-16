import AppKit
import SwiftUI

// Use opaque system surfaces even when the video behind them is changing.
// Standard macOS secondary labels can be too faint for small instructions.
enum PanelStyle {
    static let background = Color(nsColor: .windowBackgroundColor)
    static let detail = Color(nsColor: .textColor).opacity(0.76)
}

extension View {
    func panelBackground<S: InsettableShape>(in shape: S) -> some View {
        background(PanelStyle.background, in: shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false))
    }
}
