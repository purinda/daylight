import CDaylightHost
import Foundation

struct SharingPermissions: OptionSet, Sendable {
    let rawValue: UInt8
    static let sendText = Self(rawValue: 1)
    static let receiveText = Self(rawValue: 2)
    static let sendFiles = Self(rawValue: 4)
    static let receiveFiles = Self(rawValue: 8)
}

enum SharingFailure: Error {
    case inactive, denied, malformed, busy, unavailable
}

/// Host operation numbers are defined in DLSharing.h. All payload memory
/// crossing this boundary is borrowed for the duration of the callback.
struct ShareMessage {
    enum Kind: UInt8 {
        case frame = 0, text, offer, accept, decline, chunk, finish, committed
        case cancelSender, cancelReceiver, remoteWrite, ignored, progress
    }
    let kind: Kind
    let id: UInt64
    let value: UInt64
    let data: Data
}

/// Owned by a single serial queue. The host closes its session before
/// destroying its own handle. Client instances use an independent Rust peer.
final class SharingProtocol {
    private let host: OpaquePointer?
    private var reference: OpaquePointer?

    init(host: OpaquePointer? = nil, fingerprint: [UInt8] = [],
         local: SharingPermissions, remote: UInt8) throws {
        guard host == nil ? fingerprint.isEmpty : fingerprint.count == 32 else { throw SharingFailure.denied }
        self.host = host
        reference = fingerprint.withUnsafeBufferPointer {
            dl_sharing_create(host, host == nil ? nil : $0.baseAddress, local.rawValue, remote)
        }
        guard reference != nil else { throw SharingFailure.denied }
    }

    deinit { close() }

    var permissions: SharingPermissions {
        guard let reference else { return [] }
        return .init(rawValue: dl_sharing_permissions(host, reference))
    }

    func close() {
        guard let reference else { return }
        self.reference = nil
        dl_sharing_destroy(host, reference)
    }

    func apply(_ operation: ShareMessage.Kind, id: UInt64 = 0, value: UInt64 = 0,
               data: Data = Data()) throws -> ShareMessage {
        guard let reference else { throw SharingFailure.inactive }
        var result: ShareMessage?
        let ok = withUnsafeMutablePointer(to: &result) { context in
            data.withUnsafeBytes { bytes in
                dl_sharing_apply(host, reference, operation.rawValue, id, value,
                                 bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                 context) { context, kind, id, value, data, count in
                    guard let context, let kind = ShareMessage.Kind(rawValue: kind) else { return }
                    let payload = data.map { Data(bytes: $0, count: count) } ?? Data()
                    context.assumingMemoryBound(to: ShareMessage?.self).pointee =
                        ShareMessage(kind: kind, id: id, value: value, data: payload)
                }
            }
        }
        guard ok, let result else { throw SharingFailure.denied }
        return result
    }

    func remoteWrite(_ count: UInt64) throws {
        guard let reference, dl_sharing_apply(host, reference, ShareMessage.Kind.remoteWrite.rawValue,
                                              0, count, nil, 0, nil, nil) else { throw SharingFailure.inactive }
    }
}
