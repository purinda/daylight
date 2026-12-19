import AppKit
import SwiftUI

@MainActor
struct HostSharingSheet: View {
    @ObservedObject var model: HostSharingModel
    let deviceName: String
    let prompt: HostSharingPrompt

    @State private var folder = URL.downloadsDirectory
    @State private var source: SharingSession.PreparedFile?
    @State private var errorMessage: String?
    @State private var loading: Task<Void, Never>?
    @State private var panel: NSOpenPanel?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch prompt.request {
            case .receiveText(_, let delivery):
                title("Copy Text from \(deviceName)?")
                note("Replace the text on this Mac’s clipboard with the text offered by \(deviceName).")
                preview(delivery.text)
                actions("Decline", "Copy to Mac")
            case .sendText(_, let text):
                title("Send Text to \(deviceName)?")
                note("Share the current clipboard text with \(deviceName) once. Check it for sensitive information first.")
                preview(text)
                actions("Cancel", "Send Text")
            case .receiveFile(let file):
                title("Receive a File from \(deviceName)?")
                fileCard(name: file.name, size: file.size)
                destination
                note("Save only if you recognise this file. Existing files won’t be overwritten.")
                actions("Decline", "Save")
            case .sendFile:
                title("Send a File to \(deviceName)")
                if let source { fileCard(name: source.name, size: source.size) }
                HStack {
                    Text("File")
                    Spacer()
                    if loading != nil { ProgressView().controlSize(.small) }
                    Button(source == nil ? "Choose File…" : "Change File…") { choose(directory: false) }
                        .disabled(loading != nil)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                }
                note("\(deviceName) must accept this file before the transfer starts.")
                actions("Cancel", "Send", disabled: source == nil || loading != nil)
            }
        }
        .padding(24)
        .frame(width: 446)
        // Newer macOS appearances can resolve both system backgrounds to
        // the same colour. Keep the text and file cards visually distinct.
        .background(Color.primary.opacity(0.04))
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: model.prompt?.id) { _, current in
            if prompt.id != current { closePicker() }
        }
        .onDisappear { closePicker() }
    }

    private func title(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.title2.bold())
            .lineLimit(2)
            .truncationMode(.middle)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .foregroundStyle(Color(nsColor: .textColor).opacity(0.76))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func preview(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .privacySensitive()
        }
        .frame(height: 96)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func fileCard(name: String, size: UInt64) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "doc.text")
                .font(.system(size: 26))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }

    private var destination: some View {
        let standard = [URL.downloadsDirectory, .desktopDirectory, .documentsDirectory]
        let choices = standard.contains(folder) ? standard : standard + [folder]
        return HStack {
            Text("Save to")
            Spacer()
            Menu {
                Picker("Save to", selection: $folder) {
                    ForEach(choices, id: \.self) { url in
                        Text(url.lastPathComponent).tag(url)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Choose Folder…") { choose(directory: true) }
            } label: {
                Text(verbatim: folder.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 220)
            }
            .help(folder.path)
        }
    }

    @ViewBuilder private func actions(_ cancel: String, _ confirm: String, disabled: Bool = false) -> some View {
        Divider()
        HStack(spacing: 10) {
            Spacer()
            Button(cancel) { model.dismiss(prompt) }
                .keyboardShortcut(.cancelAction)
            Button(confirm) { model.approve(prompt, file: source, folder: folder) }
                .buttonStyle(.borderedProminent)
                .disabled(disabled || panel != nil || prompt.id != model.prompt?.id)
        }
    }

    private func choose(directory: Bool) {
        guard prompt.id == model.prompt?.id, panel == nil, let window = NSApp.keyWindow else { return }
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = directory
        chooser.canChooseFiles = !directory
        chooser.canCreateDirectories = directory
        chooser.allowsMultipleSelection = false
        chooser.resolvesAliases = false
        chooser.prompt = "Choose"
        panel = chooser
        chooser.beginSheetModal(for: window) { response in
            guard panel === chooser else { return }
            panel = nil
            guard response == .OK, let url = chooser.url, prompt.id == model.prompt?.id else { return }
            if directory { folder = url }
            else { prepare(url) }
        }
    }

    private func prepare(_ url: URL) {
        source = nil
        errorMessage = nil
        loading = Task {
            defer { loading = nil }
            do {
                source = try await model.prepareFile(url, for: prompt)
            } catch SharedFileError.tooLarge {
                errorMessage = "Choose a file of 8 GB or less."
            } catch {
                if !Task.isCancelled { errorMessage = "Can’t open this file. Choose a readable, regular file." }
            }
        }
    }

    private func closePicker() {
        loading?.cancel()
        panel?.cancel(nil)
        panel = nil
    }
}
