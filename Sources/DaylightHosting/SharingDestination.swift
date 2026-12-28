import Foundation
import os

/// A label for the peer's receive folder. Never accept a path from the
/// network or use a hint to choose a local file or grant permission.
enum SharingDestination: UInt8, Sendable {
    case macDownloads = 1
    case iPhoneReceived = 2
    case iPadReceived = 3

    /// Optional client-to-host media control, sent after PLAY so earlier
    /// hosts ignore it. The sharing handshake and receipts stay unchanged.
    private static let header: [UInt8] = [DirectMediaProtocol.version, 15]
    var wire: Data { Data(Self.header + [rawValue]) }

    init?(wire: Data) {
        guard wire.count == 3, wire.starts(with: Self.header), let value = wire.last else { return nil }
        self.init(rawValue: value)
    }
}

/// One per desktop. The direct control stream can deliver the hint after
/// the sharing stream binds, but a later message cannot change the folder.
final class SharingDestinationHint: Sendable {
    private let storage: OSAllocatedUnfairLock<SharingDestination?>

    init(_ destination: SharingDestination? = nil) {
        storage = OSAllocatedUnfairLock(initialState: destination)
    }

    var value: SharingDestination? { storage.withLock { $0 } }

    func record(_ destination: SharingDestination) {
        storage.withLock { if $0 == nil { $0 = destination } }
    }
}
