import Dispatch
import Foundation
import dnssd

/// Only this site may publish a service. A discovered instance remains
/// untrusted until the GameStream identity checks complete.
struct HostDiscovery: Sendable {
    enum Failure: Error, Equatable {
        case invalidRecord, invalidInterface, registration(Int32), withdrawn, timeout
    }

    struct Record: Sendable, Equatable {
        let name: String
        let interface: UInt32
        let port: UInt16
        let type = "_nvstream._tcp"
        let domain = "local."

        init(name: String, interface: UInt32, port: UInt16) throws {
            // Zero would publish on every interface. DNS-SD also reserves
            // special values at the high end of the interface index range.
            guard interface > 0, interface <= Int32.max else { throw Failure.invalidInterface }
            guard (1...63).contains(name.utf8.count), !name.utf8.contains(0), port != 0 else {
                throw Failure.invalidRecord
            }
            self.name = name
            self.interface = interface
            self.port = port
        }
    }

    typealias Report = @Sendable (Result<Void, Failure>) -> Void
    typealias Withdraw = @Sendable () -> Void
    typealias Register = @Sendable (Record, DispatchQueue, @escaping Report) throws -> Withdraw

    let timeout: DispatchTimeInterval
    let register: Register

    init(timeout: DispatchTimeInterval = .seconds(5), register: @escaping Register) {
        self.timeout = timeout
        self.register = register
    }

    static func bonjour(on route: HostRoute) throws -> HostDiscovery {
        guard let interface = route.interface, route.available else { throw Failure.invalidInterface }
        return HostDiscovery { record, queue, report in
            guard record.interface == interface.index, route.available,
                  record.port == HostNetwork.lanPort.rawValue else { throw Failure.invalidInterface }
            let service = BonjourRegistration(report: report)
            try service.start(record, queue: queue)
            return { service.stop() }
        }
    }
}

/// DNS-SD borrows the context until deallocation. The withdrawal closure
/// owns it and runs on the same serial queue as the callbacks.
private final class BonjourRegistration: @unchecked Sendable {
    private var reference: DNSServiceRef?
    private let report: HostDiscovery.Report

    init(report: @escaping HostDiscovery.Report) { self.report = report }

    func start(_ record: HostDiscovery.Record, queue: DispatchQueue) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        var ref: DNSServiceRef?
        let error = DNSServiceRegister(&ref, DNSServiceFlags(kDNSServiceFlagsNoAutoRename),
            record.interface, record.name, record.type, record.domain, nil, record.port.bigEndian,
            0, nil, { _, flags, error, _, _, _, context in
                guard let context else { return }
                let registration = Unmanaged<BonjourRegistration>.fromOpaque(context).takeUnretainedValue()
                if error != 0 {
                    registration.report(.failure(.registration(error)))
                } else if flags & kDNSServiceFlagsAdd == 0 {
                    registration.report(.failure(.withdrawn))
                } else {
                    registration.report(.success(()))
                }
            }, Unmanaged.passUnretained(self).toOpaque())
        guard error == 0, let ref else { throw HostDiscovery.Failure.registration(error) }
        let schedulingError = DNSServiceSetDispatchQueue(ref, queue)
        guard schedulingError == 0 else {
            DNSServiceRefDeallocate(ref)
            throw HostDiscovery.Failure.registration(schedulingError)
        }
        reference = ref
    }

    func stop() {
        guard let reference else { return }
        self.reference = nil
        DNSServiceRefDeallocate(reference)
    }
}

/// Only the host control queue touches the phase or registration. A start
/// completes once DNS-SD confirms the record. Later loss stops the host.
final class HostPublication: @unchecked Sendable {
    private enum Phase {
        case idle, starting(CheckedContinuation<Void, Error>), active, stopped
    }

    private let queue: DispatchQueue
    private let registrar: HostDiscovery
    private let lost: @Sendable () -> Void
    private var phase = Phase.idle
    private var withdraw: HostDiscovery.Withdraw?

    init(queue: DispatchQueue, registrar: HostDiscovery, lost: @escaping @Sendable () -> Void) {
        self.queue = queue
        self.registrar = registrar
        self.lost = lost
    }

    func start(_ record: HostDiscovery.Record) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard case .idle = self.phase else { return completion.resume(throwing: CancellationError()) }
                    self.phase = .starting(completion)
                    do {
                        self.withdraw = try self.registrar.register(record, self.queue) { [weak self] result in
                            // Leave the DNS-SD callback before releasing the reference.
                            self?.queue.async { [weak self] in self?.receive(result) }
                        }
                    } catch {
                        return self.close(error)
                    }
                    self.queue.asyncAfter(deadline: .now() + self.registrar.timeout) { [weak self] in
                        guard let self, case .starting = self.phase else { return }
                        self.close(HostDiscovery.Failure.timeout)
                    }
                }
            }
        } onCancel: {
            self.queue.async { self.stop() }
        }
    }

    private func receive(_ result: Result<Void, HostDiscovery.Failure>) {
        switch (phase, result) {
        case (.starting(let completion), .success):
            phase = .active
            completion.resume()
        case (.starting, .failure(let error)):
            close(error)
        case (.active, .failure(let error)):
            close(error)
            lost()
        default: break
        }
    }

    func stop() { close(CancellationError()) }

    private func close(_ error: Error) {
        dispatchPrecondition(condition: .onQueue(queue))
        let old = phase
        phase = .stopped
        withdraw?()
        withdraw = nil
        if case .starting(let completion) = old { completion.resume(throwing: error) }
    }
}
