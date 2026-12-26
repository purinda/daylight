import SwiftUI

@MainActor
package struct HostPanel: View {
    @ObservedObject private var model: HostPanelModel
    private let wallpaper: NSImage
    @State private var thumbnails: [CGDirectDisplayID: CGImage]
    @State private var previewRevision = 0
    @State private var stopping = false
    @State private var ending: UUID?

    package init(model: HostPanelModel, wallpaper: NSImage) {
        self.init(model: model, wallpaper: wallpaper, thumbnails: [:])
    }

    init(model: HostPanelModel, wallpaper: NSImage, thumbnails: [CGDirectDisplayID: CGImage]) {
        self.model = model
        self.wallpaper = wallpaper
        _thumbnails = State(initialValue: thumbnails)
    }

    package var body: some View {
        GeometryReader { size in
            content(compact: size.size.width < 680 || size.size.height < 620)
        }
        .task { await model.observeChoices() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            model.refreshDisplays()
            previewRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.checkSettings()
            model.refreshDisplays()
            previewRevision += 1
        }
        .sheet(item: $model.sheet) { sheet in
            HostSheet(model: model, sheet: sheet)
                .id(sheet.id)
                .interactiveDismissDisabled()
                .presentationBackground(Color(nsColor: .windowBackgroundColor))
        }
    }

    private func content(compact: Bool) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 10 : (model.hosting ? 16 : 12)) {
                    heading
                    HostSummary(model: model, wallpaper: wallpaper, compact: compact)
                        .padding(.top, !compact && model.hosting ? 5 : 0)
                    if model.connected {
                        VStack(alignment: .leading, spacing: 0) {
                            field(model.deviceName, "laptopcomputer") { address }
                            Divider()
                            HostSharingControls(model: model.sharing, deviceName: model.deviceName)
                        }
                    } else if model.hosting {
                        waiting
                    } else {
                        configuration(compact: compact).disabled(model.starting)
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, compact ? 22 : (model.hosting ? 32 : 24))
                .padding(.bottom, compact || !model.hosting ? 10 : 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 16) {
                Divider()
                if model.hosting { sessionButtons } else { setupButtons(compact: compact) }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, compact ? 20 : 32)
        }
        .alert("Stop Hosting?", isPresented: $stopping) {
            Button("Cancel", role: .cancel) {}
            Button("Stop Hosting", role: .destructive) { model.stop() }
        } message: {
            Text("Disconnect the device, cancel transfers and stop accepting connections. Pairing will be kept.")
        }
        .alert("End Session?", isPresented: Binding(
            get: { ending != nil }, set: { if !$0 { ending = nil } }
        ), presenting: ending) { id in
            Button("Cancel", role: .cancel) {}
            Button("End Session", role: .destructive) { model.endSession(id) }
        } message: { _ in
            Text("Disconnect \(model.deviceName) and cancel unfinished transfers. Allowed devices can reconnect while hosting stays on.")
        }
        .onChange(of: model.session?.id) { _, _ in
            ending = nil
            stopping = false
        }
    }

    private var heading: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Host This Mac").font(.system(size: 27, weight: .bold))
                Text(verbatim: model.hostname.isEmpty ? model.name : "\(model.name) · \(model.hostname)")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.hostDetail)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                Task { await model.showDevices() }
            } label: {
                Label("Paired Devices…", systemImage: "lock")
            }
            .fixedSize()
            .disabled(model.starting || model.managing || model.verifying != nil)
        }
    }

    private func field(_ title: String, _ icon: String, height: CGFloat = 49,
                       @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(Color.hostDetail).frame(width: 19).accessibilityHidden(true)
            Text(verbatim: title)
            Spacer(minLength: 8)
            value().foregroundStyle(Color.hostDetail)
        }
        .font(.system(size: 14))
        .frame(minHeight: model.connected ? 52 : height)
    }

    private struct PreviewRequest: Equatable {
        let ids: [CGDirectDisplayID]
        let revision: Int
    }

    private func configuration(compact: Bool) -> some View {
        let height: CGFloat = compact ? 37 : 43
        return VStack(alignment: .leading, spacing: 0) {
            if model.showsDisplaySection {
                let ids = model.canPreviewDisplays ? model.displays.map(\.id) : []
                HostDisplayPicker(displays: model.displays, selection: $model.displayID,
                                  thumbnails: thumbnails, compact: compact)
                    .padding(.bottom, compact ? 8 : 12)
                    .onChange(of: ids) { _, _ in thumbnails.removeAll() }
                    .task(id: PreviewRequest(ids: ids, revision: previewRevision)) {
                        guard !ids.isEmpty else { return }
                        let images = await HostDisplayThumbnails.capture(ids)
                        guard !Task.isCancelled else { return }
                        thumbnails = model.canPreviewDisplays ? images : [:]
                    }
                    .onDisappear { thumbnails.removeAll() }
                Divider()
            }
            field("Network", "globe", height: height) {
                if model.discovering {
                    ProgressView().controlSize(.small).accessibilityLabel("Looking for networks")
                } else if model.networks.isEmpty {
                    Text("No private networks")
                } else {
                    Picker("Network", selection: $model.networkID) {
                        ForEach(model.networks) { Text(verbatim: $0.title).tag(Optional($0.id)) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            Divider()
            let allowed = "\(model.allowedAddressTitle) (optional)"
            field(allowed, "laptopcomputer", height: height) {
                TextField(allowed, text: $model.peer, prompt: Text("Any IP address"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 168)
                    .disabled(model.network == nil)
            }
            Divider()
            field("Show on Local Network", "wifi", height: height) {
                Toggle("Show on Local Network", isOn: $model.advertise).labelsHidden().toggleStyle(.switch)
            }
            Text(model.advertise
                 ? "Nearby devices can see \(model.name). This doesn’t change who can pair."
                 : "Connect by IP address. Daylight won’t advertise this Mac.")
                .foregroundStyle(Color.hostDetail)
                .padding(.leading, 29)
        }
    }

    @ViewBuilder private var address: some View {
        if model.connectedOverInternet {
            Label(model.sessionAddress, systemImage: "globe")
        } else {
            Text(verbatim: model.sessionAddress).monospacedDigit().textSelection(.enabled)
        }
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 0) {
            field("Display", "display") { Text(verbatim: model.display?.title ?? "") }
            Divider()
            field("Network", "globe") { Text(verbatim: model.network?.title ?? "").textSelection(.enabled) }
            Divider()
            field(model.allowedAddressTitle, "laptopcomputer") {
                Text(verbatim: model.allowedAddress).monospacedDigit().textSelection(.enabled)
            }
            Divider()
            field("Local discovery", "wifi") { Text(model.advertise ? "On" : "Off") }
            if let issue = model.issue {
                AccessIssue(model: model, message: issue)
            } else {
                Text(model.savedAccessHint)
                    .foregroundStyle(Color.hostDetail)
                    .padding(.leading, 29)
            }
        }
    }

    @ViewBuilder private func setupButtons(compact: Bool) -> some View {
        if model.starting {
            HStack {
                ProgressView().controlSize(.small)
                Text("Starting hosting…")
                Spacer()
                Button("Cancel", action: model.stop).controlSize(.large)
            }
        } else {
            let stacked = compact && model.canStartWithoutControl
            let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout())
            layout {
                if let issue = model.issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(model.setupHint)
                        .foregroundStyle(!model.address.isEmpty && !model.canStart ? Color.red : Color.hostDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !stacked { Spacer() }
                HStack {
                    if stacked { Spacer() }
                    if model.canStartWithoutControl {
                        Button("Start Without Control", action: model.startWithoutControl)
                            .disabled(!model.canStart)
                    }
                    if model.permission != nil {
                        Button("Open System Settings…", action: model.openSettings)
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Start Hosting", action: model.start)
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canStart)
                    }
                }
                .controlSize(.large)
                .fixedSize(horizontal: !stacked, vertical: true)
            }
        }
    }

    private var sessionButtons: some View {
        HStack(spacing: 10) {
            Button("Stop Hosting") {
                if model.session != nil { stopping = true } else { model.stop() }
            }
            .controlSize(.large)
            Spacer()
            if let session = model.session {
                if model.connected {
                    Button("Session Details…") { model.sheet = .details(session.id) }
                }
                Button("End Session", role: .destructive) { ending = session.id }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            } else if model.verifying != nil {
                ProgressView().controlSize(.small)
                Text("Verifying device…")
            } else if model.devices.isEmpty {
                Text("Waiting for a pairing request…").foregroundStyle(Color.hostDetail)
            } else {
                Text("Manage access in Paired Devices.").foregroundStyle(Color.hostDetail)
            }
        }
    }
}

extension Color {
    static let hostDetail = Color(nsColor: .textColor).opacity(0.76)
}

struct HostCountdown: View {
    let deadline: ContinuousClock.Instant

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { _ in
            let remaining = max(0, Int(ContinuousClock.now.duration(to: deadline).components.seconds))
            Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
                .monospacedDigit().fontWeight(.semibold)
        }
    }
}

@MainActor
private struct HostSummary: View {
    @ObservedObject var model: HostPanelModel
    let wallpaper: NSImage
    let compact: Bool
    @Environment(\.colorScheme) private var scheme

    private var hasAllowedDevice: Bool { model.permissions.values.contains(where: \.connections) }

    private var title: String {
        switch model.session?.phase {
        case .approved, .starting: return "Connecting…"
        case .streaming: return compact ? "Connected" : "\(model.deviceName) is connected"
        case nil: break
        }
        if model.starting { return "Starting hosting…" }
        guard model.hosting else { return "Hosting is off" }
        if model.devices.isEmpty { return "Ready to pair" }
        return hasAllowedDevice ? "Ready for connections" : "No devices allowed"
    }

    @ViewBuilder private var detail: some View {
        switch model.session?.phase {
        case .approved, .starting:
            Text("Starting the stream on \(model.sharedDisplay?.title ?? "this Mac")…")
        case .streaming(let width, let height, let fps):
            Text(verbatim: "\(model.sharedDisplay?.title ?? "") · \(width) × \(height) · \(fps) fps")
            Text("\(model.access.input ? "Keyboard and mouse enabled" : "View only") · \(model.access.audio ? "Audio on" : "Audio off")")
        case nil:
            if !model.hosting {
                Text(model.internetConnections ? "Paired devices can connect locally or over the internet while Daylight is open." :
                     "Connect from a paired device on your local network while Daylight is open.")
            } else if model.devices.isEmpty {
                Text(model.advertise ? "Choose \(model.name) in Daylight on the other device, then select Pair." :
                     "Add \(model.network?.address ?? "") in Daylight on the other device, then select Pair.")
                    .textSelection(.enabled)
            } else if hasAllowedDevice {
                Text(model.internetConnections ?
                     "Paired devices on your account can connect over the internet. Only one device can connect at a time." :
                     "Choose Desktop on an allowed device. Only one device can connect at a time.")
            } else if model.internetConnections {
                Text("Turn on Allow Connections in Paired Devices for the Mac you want to use.")
            } else {
                Text("Check Paired Devices and the allowed IP address before connecting.")
            }
        }
    }

    var body: some View {
        summary
            .background {
                let dark = scheme == .dark
                ZStack {
                    LinearGradient(colors: dark ? [Color(red: 0.20, green: 0.27, blue: 0.31), Color(white: 0.19)] :
                                    [Color(red: 0.86, green: 0.89, blue: 0.92), Color(red: 0.94, green: 0.95, blue: 0.97)],
                                   startPoint: .bottomLeading, endPoint: .topTrailing)
                    RadialGradient(colors: [dark ? Color(red: 0.32, green: 0.27, blue: 0.25) :
                                                Color(red: 1, green: 0.93, blue: 0.86), .clear],
                                   center: UnitPoint(x: 0.16, y: 0.05), startRadius: 15, endRadius: 305)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
    }

    @ViewBuilder private var summary: some View {
        if model.hosting {
            HStack(spacing: compact ? 20 : 36) {
                monitor.scaleEffect(compact ? 0.62 : 1)
                    .frame(width: compact ? 137 : 220, height: compact ? 96 : 155)
                    .accessibilityHidden(true)
                status(titleSize: compact ? 19 : 22)
                    .font(.system(size: 14))
                    .lineSpacing(2)
            }
            .padding(.horizontal, compact ? 20 : 38)
            .padding(.vertical, compact ? 14 : 21)
            .frame(maxWidth: .infinity, minHeight: compact ? 124 : 197)
        } else {
            HStack(spacing: 14) {
                Image(systemName: "airplayvideo")
                    .font(.system(size: compact ? 26 : 34))
                    .foregroundStyle(Color.hostDetail)
                    .accessibilityHidden(true)
                status(titleSize: 17).font(.system(size: 13))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func status(titleSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(model.connected ? Color.accentColor : model.hosting ? .green : .gray)
                    .frame(width: 10, height: 10).accessibilityHidden(true)
                Text(verbatim: title).font(.system(size: titleSize, weight: .bold))
            }
            .padding(.bottom, model.hosting ? 5 : 0)
            detail.foregroundStyle(Color.hostDetail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var monitor: some View {
        VStack(spacing: 0) {
            Image(nsImage: wallpaper).resizable().scaledToFill()
                .frame(width: 210, height: 118).clipped()
                .padding(5).background(Color(white: 0.08))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(.gray, lineWidth: 0.8))
                .overlay(alignment: .top) { Circle().fill(.indigo.opacity(0.4)).frame(width: 3).padding(.top, 1) }
                .shadow(color: .black.opacity(0.19), radius: 7, y: 5)
                .zIndex(1)
            LinearGradient(colors: [.gray, Color(white: 0.84)], startPoint: .top, endPoint: .bottom)
                .frame(width: 40, height: 24)
            Capsule().fill(LinearGradient(colors: [Color(white: 0.92), .gray], startPoint: .top, endPoint: .bottom))
                .frame(width: 66, height: 3)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
        }
    }
}
