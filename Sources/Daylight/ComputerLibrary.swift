import Combine
import DaylightHosts
import Foundation

struct SavedComputer: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    let endpoint: HostEndpoint

    init(info: ServerInfo, endpoint: HostEndpoint) throws {
        guard let uuid = UUID(uuidString: info.id) else { throw LibraryError.invalidIdentity }
        id = uuid
        let reportedName = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
        name = reportedName.isEmpty ? endpoint.host : reportedName
        self.endpoint = endpoint
    }
}

enum LibraryError: LocalizedError {
    case invalidIdentity
    case duplicate(SavedComputer)
    case changedIdentity(SavedComputer)
    case unreadable
    case unwritable

    var errorDescription: String? {
        switch self {
        case .invalidIdentity:
            return "The server didn't return a valid computer ID. Check the Sunshine address and port."
        case .duplicate(let saved):
            return "Already saved as \(saved.name) at \(saved.endpoint.displayAddress). To change the address, forget it first."
        case .changedIdentity(let saved):
            return "This address belongs to \(saved.name), but the server ID has changed. Verify the computer before removing the saved entry."
        case .unreadable:
            return "Couldn't load saved computers. Check the Daylight folder in Application Support, then retry. Your file is unchanged."
        case .unwritable:
            return "Couldn't save changes. Check your available disk space and access to the Daylight folder in Application Support."
        }
    }
}

@MainActor
final class ComputerLibrary: ObservableObject {
    enum Destination: Hashable {
        case computer(UUID)
        case accountHost(UUID)
        #if arch(arm64)
        case hosting
        #endif
    }

    @Published private(set) var computers: [SavedComputer] = []
    @Published var destination: Destination? {
        didSet {
            switch destination {
            case .computer(let id): selection = id
            case .accountHost, nil: selection = nil
            #if arch(arm64)
            case .hosting: break // Keep the outgoing computer selected in Settings.
            #endif
            }
        }
    }
    private(set) var selection: UUID?
    @Published private(set) var loadError: String?

    private let file: URL

    var selected: SavedComputer? {
        computers.first { $0.id == selection }
    }

    init(file: URL = URL.applicationSupportDirectory
        .appending(path: "Daylight/Computers.json")) {
        self.file = file
        load()
    }

    func load() {
        do {
            let data = try Data(contentsOf: file)
            let saved = try JSONDecoder().decode([SavedComputer].self, from: data)
            guard Set(saved.map(\.id)).count == saved.count,
                  Set(saved.map(\.endpoint)).count == saved.count else {
                throw LibraryError.unreadable
            }
            computers = saved
        } catch CocoaError.fileReadNoSuchFile {
            computers = []
        } catch {
            loadError = LibraryError.unreadable.localizedDescription
            return
        }
        destination = computers.first.map { .computer($0.id) }
        loadError = nil
    }

    func add(_ info: ServerInfo, at endpoint: HostEndpoint) throws {
        let computer = try SavedComputer(info: info, endpoint: endpoint)
        if let saved = computers.first(where: { $0.endpoint == endpoint && $0.id != computer.id }) {
            throw LibraryError.changedIdentity(saved)
        }
        if let saved = computers.first(where: { $0.id == computer.id }) {
            throw LibraryError.duplicate(saved)
        }
        try save(computers + [computer])
        destination = .computer(computer.id)
    }

    func forget(_ computer: SavedComputer) throws {
        try save(computers.filter { $0.id != computer.id })
        if destination == .computer(computer.id) {
            destination = computers.first.map { .computer($0.id) }
        } else if selection == computer.id {
            selection = computers.first?.id
        }
    }

    private func save(_ updated: [SavedComputer]) throws {
        guard loadError == nil else { throw LibraryError.unreadable }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        } catch {
            throw LibraryError.unwritable
        }
        computers = updated
    }
}
