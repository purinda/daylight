import SwiftUI

/// Keep incomplete edits out of saved settings, including while a field is blank.
struct PictureDraft {
    var settings: VideoSettings
    var width: String
    var height: String
    private(set) var automatic: Bool
    private var manualEntry: String?
    var rate: String {
        get { manualEntry ?? "" }
        set { manualEntry = newValue }
    }

    init(_ settings: VideoSettings) {
        self.settings = settings
        width = String(settings.customWidth)
        height = String(settings.customHeight)
        automatic = settings.manualMbps == nil
        manualEntry = settings.manualMbps.map(String.init)
    }

    mutating func setAutomatic(_ enabled: Bool, suggestedKbps: Int?) {
        if !enabled, manualEntry == nil, let suggestedKbps {
            let mbps = Int((Double(suggestedKbps) / 1000).rounded())
            let range = VideoSettings.manualRange
            rate = String(min(range.upperBound, max(range.lowerBound, mbps)))
        }
        automatic = enabled
    }

    private func number(_ text: String) -> Int? {
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(text)
    }

    var validRate: Bool { automatic || number(rate).map(VideoSettings.manualRange.contains) == true }

    var value: VideoSettings? {
        var updated = settings
        if updated.resolution == .custom {
            guard let width = number(width), let height = number(height) else { return nil }
            updated.customWidth = width
            updated.customHeight = height
        }
        if automatic {
            updated.manualMbps = nil
        } else {
            guard let rate = number(rate) else { return nil }
            updated.manualMbps = rate
        }
        return updated.valid ? updated : nil
    }
}

@MainActor
struct PictureSettings: View {
    let computer: SavedComputer
    let displayPixels: CGSize
    let video: VideoPreferences
    let save: (VideoSettings) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PictureDraft

    init(computer: SavedComputer, displayPixels: CGSize, video: VideoPreferences,
         save: @escaping (VideoSettings) -> Void) {
        self.computer = computer
        self.displayPixels = displayPixels
        self.video = video
        self.save = save
        _draft = State(initialValue: PictureDraft(video[computer]))
    }

    private var mode: DesktopMode? {
        guard let settings = draft.value else { return nil }
        return video.mode(for: computer, displayPixels: displayPixels, preview: settings)
    }

    private var resolutionHint: String {
        if draft.settings.resolution == .matchDisplay, max(displayPixels.width, displayPixels.height) > 4096 {
            return "This Mac display exceeds the 4096-pixel limit. Daylight fits the stream within it. Set the host display to the size below for sharper text."
        }
        return "For sharper text, match the remote desktop’s pixel dimensions. Set its display resolution separately on the host."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Picture", systemImage: "display").font(.title2.bold())
                Spacer()
                Text(computer.name).foregroundStyle(PanelStyle.detail).lineLimit(1)
            }
            Divider()
            HStack {
                Text("Resolution")
                Spacer()
                Picker("Resolution", selection: $draft.settings.resolution) {
                    ForEach(VideoResolution.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .labelsHidden().frame(width: 190, alignment: .trailing)
            }
            if draft.settings.resolution == .custom {
                HStack(spacing: 8) {
                    Text("Pixels")
                    Spacer()
                    TextField("Width", text: $draft.width).frame(width: 78)
                    Text("×").accessibilityHidden(true)
                    TextField("Height", text: $draft.height).frame(width: 78)
                }
            }
            Text(resolutionHint)
                .font(.callout).foregroundStyle(PanelStyle.detail)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text("Bitrate")
                Spacer()
                Picker("Bitrate", selection: Binding(
                    get: { draft.automatic },
                    set: { draft.setAutomatic($0, suggestedKbps: mode?.bitrateKbps) }
                )) {
                    Text("Automatic").tag(true)
                    Text("Manual").tag(false)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 190, alignment: .trailing)
            }
            if draft.automatic {
                Text("Daylight uses the resolution and recent network conditions to suggest a bitrate for the next connection.")
                    .font(.callout).foregroundStyle(PanelStyle.detail)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text("5–150 Mbps").foregroundStyle(PanelStyle.detail)
                    Spacer()
                    TextField("Bitrate", text: $draft.rate).frame(width: 78)
                    Text("Mbps")
                }
            }
            Divider()
            SharpeningSlider(percent: $draft.settings.sharpeningPercent)
            Divider()
            HStack {
                if let mode {
                    Text("\(mode.dimensions) · \(mode.fps) fps · \(mode.rate)")
                        .monospacedDigit().foregroundStyle(PanelStyle.detail)
                } else {
                    Label(validationMessage, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let settings = draft.value, mode != nil else { return }
                    save(settings)
                    dismiss()
                }
                .disabled(mode == nil).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 488)
        .background(PanelStyle.background)
    }

    private var validationMessage: String {
        if !draft.validRate {
            return "Enter whole Mbps from 5 to 150."
        }
        if draft.settings.resolution == .matchDisplay {
            return "Display unavailable. Choose another size."
        }
        return "Use even dimensions from 2 to 4096 pixels."
    }
}

struct SharpeningSlider: View {
    @Binding var percent: Int

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Sharpening")
                Spacer()
                Text(percent == 0 ? "Off" : "\(percent)%")
                    .monospacedDigit().foregroundStyle(PanelStyle.detail)
                Button {
                    percent = VideoSettings.defaultSharpening
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Reset sharpening to 25 percent")
                .help("Reset to 25%")
            }
            Slider(value: Binding(get: { Double(percent) }, set: { percent = Int($0.rounded()) }),
                   in: 0...100) {
                Text("Sharpening")
            }
            .labelsHidden()
            .accessibilityValue(percent == 0 ? "Off" : "\(percent)%")
        }
    }
}

/// Read the picker's screen, even if a sheet or a settings window is key.
struct PickerDisplay: NSViewRepresentable {
    @Binding var pixels: CGSize

    func makeNSView(context: Context) -> Observer { Observer(pixels: $pixels) }
    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        let pixels: Binding<CGSize>

        init(pixels: Binding<CGSize>) {
            self.pixels = pixels
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
                center.addObserver(self, selector: #selector(refresh), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(refresh),
                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }

        @objc private func refresh() {
            guard let window else { return }
            let size = VideoResolution.displayPixels(for: window.screen)
            if size != pixels.wrappedValue { pixels.wrappedValue = size }
        }
    }
}
