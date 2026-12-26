import ScreenCaptureKit
import SwiftUI

/// The selection sets the first picture for each connection. A supported
/// client can move to another display without changing this selection.
@MainActor
struct HostDisplayPicker: View {
    let displays: [HostDisplayChoice]
    @Binding var selection: CGDirectDisplayID?
    let thumbnails: [CGDirectDisplayID: CGImage]
    let compact: Bool

    var body: some View {
        let multiple = displays.count > 1
        VStack(alignment: .leading, spacing: compact ? 7 : 10) {
            Text(multiple ? "Start sharing with" : "Display")
                .font(.system(size: 15, weight: .semibold))
            if displays.isEmpty {
                Label("No displays connected. Connect a display to this Mac.", systemImage: "display")
                    .foregroundStyle(Color.hostDetail)
                    .padding(.vertical, 20)
            } else {
                let count = min(3, displays.count)
                let columns = Array(repeating: GridItem(.flexible(), spacing: 18), count: count)
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                        if multiple {
                            let selected = selection == display.id
                            Button { selection = display.id } label: {
                                tile(display, number: index + 1, selected: selected)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: display.title))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .help("Start sharing with \(display.title)")
                        } else {
                            tile(display, number: index + 1, selected: false)
                        }
                    }
                }
                .frame(maxWidth: CGFloat(count) * (compact ? 175 : 238))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 4)
                .padding(.top, 2)
                if multiple {
                    Text("Paired devices can switch between these displays during a session.")
                        .foregroundStyle(Color.hostDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func tile(_ display: HostDisplayChoice, number: Int, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        return VStack(spacing: 7) {
            shape.fill(Color(nsColor: .controlBackgroundColor))
                .aspectRatio(16.0 / 9, contentMode: .fit)
                .overlay {
                    if let image = thumbnails[display.id] {
                        Image(decorative: image, scale: 2).resizable().scaledToFit()
                    } else {
                        Label("\(number)", systemImage: "display")
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(Color.hostDetail)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.15), lineWidth: 1))
                .overlay {
                    if selected {
                        shape.stroke(Color.accentColor, lineWidth: 3).padding(-2)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .background(Circle().fill(.white).padding(-1))
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                            .padding(7)
                    }
                }
                .accessibilityHidden(true)
            Text(verbatim: display.title)
                .lineLimit(1)
                .truncationMode(.middle)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(selected ? Color.accentColor : .primary)
        }
        .contentShape(Rectangle())
    }
}

/// Capture one small image per screen, excluding Daylight's own windows.
/// A missing permission, disappearing display or temporary failure leaves
/// the numbered placeholder usable. Only Start Hosting requests access.
enum HostDisplayThumbnails {
    static func capture(_ ids: [CGDirectDisplayID]) async -> [CGDirectDisplayID: CGImage] {
        #if DAYLIGHT_REFERENCE_STREAM
        // No screen capture in this build, even if a future picker requests it.
        return [:]
        #else
        guard !ids.isEmpty, !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let app = content.applications.first(where: { $0.processID == getpid() }) else { return [:] }
        let configuration = SCStreamConfiguration()
        configuration.width = 512
        configuration.height = 288
        configuration.preservesAspectRatio = true
        configuration.showsCursor = false
        var images = [CGDirectDisplayID: CGImage]()
        for display in content.displays where ids.contains(display.displayID) {
            guard !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return [:] }
            let filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
            images[display.displayID] = try? await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                                  configuration: configuration)
        }
        return images
        #endif
    }
}
