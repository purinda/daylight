import Foundation

/// The four sharing directions are from the hosting Mac's perspective.
/// Disabling connections retains the other choices for a later re-enable.
struct HostAccess: Equatable, Sendable {
    var connections = false
    var input = false
    var audio = false
    var sharing: SharingPermissions = []

    static let all = HostAccess(connections: true, input: true, audio: true,
                                sharing: [.sendText, .receiveText, .sendFiles, .receiveFiles])
    static let review = HostAccess(input: true, audio: true, sharing: all.sharing)

    var requiresInput: Bool { connections && input }
    var isValid: Bool { sharing.isSubset(of: Self.all.sharing) }
}

/// Keyed by the complete certificate, independent of device name and network
/// address. A certificate without a decision predates saved access.
struct HostAccessList: Equatable, Sendable {
    let certificates: [Data]
    let permissions: [Data: HostAccess]
}
