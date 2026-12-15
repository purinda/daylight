import Combine
import Foundation
import dnssd

struct Service: Equatable, Sendable {
    let name: String
    let type: String
    let domain: String
    let interface: UInt32

    struct Key: Hashable {
        let instance: String
        let interface: UInt32
    }

    var key: Key { Key(instance: name.lowercased(), interface: interface) }
}

enum ServiceChange: Sendable {
    case added(Service)
    case removed(Service)
}

struct Target: Sendable {
    let host: String
    let port: UInt16
}

struct BonjourFailure: Error {
    let code: DNSServiceErrorType

    var accessDenied: Bool {
        switch Int(code) {
        case kDNSServiceErr_PolicyDenied, kDNSServiceErr_NotPermitted, kDNSServiceErr_NoAuth:
            return true
        default:
            return false
        }
    }
}

typealias BonjourReply<Value> = @MainActor (Result<Value, BonjourFailure>) -> Void

@MainActor
protocol BonjourClient {
    func browse(_ receive: @escaping BonjourReply<ServiceChange>) -> AnyCancellable
    func resolve(_ service: Service, _ receive: @escaping BonjourReply<Target>) -> AnyCancellable
}

struct SunshineBonjour: BonjourClient {
    var interface: UInt32 = 0

    func browse(_ receive: @escaping BonjourReply<ServiceChange>) -> AnyCancellable {
        Request.start(receive) { ref, context in
            DNSServiceBrowse(ref, 0, interface, "_nvstream._tcp.", "local.", {
                _, flags, interface, error, name, type, domain, context in
                Request<ServiceChange>.reply(context, error) {
                    guard let name, let type, let domain else { return nil }
                    let service = Service(
                        name: String(cString: name), type: String(cString: type),
                        domain: String(cString: domain), interface: interface
                    )
                    return flags & kDNSServiceFlagsAdd != 0 ? .added(service) : .removed(service)
                }
            }, context)
        }
    }

    func resolve(_ service: Service, _ receive: @escaping BonjourReply<Target>) -> AnyCancellable {
        Request.start(receive) { ref, context in
            let index = interface == 0 ? service.interface : interface
            return DNSServiceResolve(ref, 0, index, service.name, service.type, service.domain, {
                _, _, _, error, _, host, port, _, _, context in
                Request<Target>.reply(context, error) {
                    guard let host else { return nil }
                    return Target(host: String(cString: host), port: UInt16(bigEndian: port))
                }
            }, context)
        }
    }
}

// DNS-SD borrows the callback context. Keep it alive until the reference has
// been deallocated on the same serial queue that delivers the callbacks.
@MainActor
private final class Request<Value: Sendable> {
    private let receive: BonjourReply<Value>
    private var ref: DNSServiceRef?

    private init(_ receive: @escaping BonjourReply<Value>) {
        self.receive = receive
    }

    static func start(
        _ receive: @escaping BonjourReply<Value>,
        begin: (UnsafeMutablePointer<DNSServiceRef?>, UnsafeMutableRawPointer) -> DNSServiceErrorType
    ) -> AnyCancellable {
        let request = Request(receive)
        let error = begin(&request.ref, Unmanaged.passUnretained(request).toOpaque())
        guard error == 0, let ref = request.ref else {
            receive(.failure(BonjourFailure(code: error)))
            return AnyCancellable {}
        }
        let schedulingError = DNSServiceSetDispatchQueue(ref, .main)
        guard schedulingError == 0 else {
            DNSServiceRefDeallocate(ref)
            receive(.failure(BonjourFailure(code: schedulingError)))
            return AnyCancellable {}
        }
        return AnyCancellable {
            DispatchQueue.main.async { DNSServiceRefDeallocate(request.ref) }
        }
    }

    nonisolated static func reply(
        _ context: UnsafeMutableRawPointer?, _ error: DNSServiceErrorType, value: () -> Value?
    ) {
        guard let context else { return }
        let request = Unmanaged<Request>.fromOpaque(context).takeUnretainedValue()
        // DNS-SD leaves the other callback arguments undefined on failure.
        let result: Result<Value, BonjourFailure>
        if error != 0 {
            result = .failure(BonjourFailure(code: error))
        } else if let value = value() {
            result = .success(value)
        } else {
            return
        }
        MainActor.assumeIsolated { request.receive(result) }
    }
}
