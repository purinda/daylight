import SwiftUI

@main
@MainActor
struct DaylightApp: App {
    @StateObject private var library = ComputerLibrary()
    @State private var adding = false

    var body: some Scene {
        Window("Daylight", id: "computers") {
            ComputerPicker(library: library, adding: $adding)
                .sheet(isPresented: $adding) {
                    AddComputerSheet(library: library)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 944, height: 650)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Computer…") { adding = true }
                    .keyboardShortcut("n")
                    .disabled(adding || library.loadError != nil)
            }
        }
    }
}
