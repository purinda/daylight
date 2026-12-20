import CDaylightHost
import DaylightHosts
import DaylightStream
import Network
import XCTest
import os
@testable import DaylightDesktop
@testable import DaylightHosting
@testable import DaylightPairing

@MainActor
final class HostNetworkTests: LoopbackTestCase {
    func testUnavailableHEVCHardwareKeepsTheServerOnH264() async throws {
        let invoked = OSAllocatedUnfairLock(initialState: false)
        let runtime = try XCTUnwrap(HostRuntime(store: nil, probeHEVC: {
            invoked.withLock { $0 = true }
            return nil
        }, now: { .now }))
        defer { runtime.stop() }
        let run = try await runtime.listen(name: "Mac", streaming: true, sharing: false, allowHEVC: true)
        XCTAssertTrue(invoked.withLock { $0 })
        try await checkH264(run)
    }

    func testStoppedHardwareProbeCannotReviveAnOldHostOrChangeANewOne() async throws {
        let invoked = OSAllocatedUnfairLock(initialState: false)
        let (wait, resume) = AsyncStream<Void>.makeStream()
        let runtime = try XCTUnwrap(HostRuntime(store: nil, probeHEVC: {
            invoked.withLock { $0 = true }
            for await _ in wait { break }
            return HEVCOffer(keyframe: Data([0, 0, 0, 1, 64, 1, 128, 0, 0, 0, 1, 66, 1]))
        }, now: { .now }))
        defer { runtime.stop() }
        let pending = Task {
            try await runtime.listen(name: "Old", streaming: true, sharing: true, allowHEVC: true)
        }
        defer { resume.finish(); pending.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while !invoked.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(invoked.withLock { $0 })
        runtime.stop()
        let active = try await runtime.listen(name: "New", streaming: true, sharing: false)
        resume.finish()
        do {
            _ = try await pending.value
            XCTFail("A stopped run resumed listening")
        } catch is CancellationError {}
        try await checkH264(active)
    }

    private func checkH264(_ run: HostRun) async throws {
        let endpoint = try HostEndpoint(host: run.address.literal, port: Int(run.port))
        let http = SunshineHTTP(endpoint: endpoint, trust: nil)
        let info = try await http.request("/serverinfo", query: "")
        let response = try SunshineResponse(info)
        XCTAssertEqual(try response.checkHost(run.id, authenticated: false), Int(run.securePort))
        XCTAssertEqual(response.fields["ServerCodecModeSupport"], "1")
    }

    func testOnlyTheSelectedLiveInterfaceCanSupplyTheSubnet() throws {
        let local = try XCTUnwrap(DaylightIPv4("192.168.31.7"))
        var ip = sockaddr_in()
        ip.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        ip.sin_family = sa_family_t(AF_INET)
        ip.sin_addr.s_addr = local.number.bigEndian
        var mask = sockaddr_in()
        mask.sin_len = 7 // Compact BSD mask, including three significant octets.
        mask.sin_addr.s_addr = UInt32(0xffff_ff00).bigEndian
        let wrong = try XCTUnwrap(DaylightIPv4("192.168.31.8"))
        "test0".withCString { name in
            withUnsafeMutablePointer(to: &ip) { address in
                withUnsafeMutablePointer(to: &mask) { netmask in
                    var entry = ifaddrs()
                    entry.ifa_name = UnsafeMutablePointer(mutating: name)
                    entry.ifa_addr = UnsafeMutableRawPointer(address).assumingMemoryBound(to: sockaddr.self)
                    entry.ifa_netmask = UnsafeMutableRawPointer(netmask).assumingMemoryBound(to: sockaddr.self)
                    let active = UInt32(IFF_UP | IFF_RUNNING | IFF_BROADCAST)
                    entry.ifa_flags = active
                    XCTAssertEqual(HostRoute.netmask(named: "test0", local: local, addresses: &entry), 0xffff_ff00)
                    XCTAssertNil(HostRoute.netmask(named: "test1", local: local, addresses: &entry))
                    XCTAssertNil(HostRoute.netmask(named: "test0", local: wrong, addresses: &entry))
                    for flags in [active & ~UInt32(IFF_UP), active & ~UInt32(IFF_RUNNING),
                                  active | UInt32(IFF_POINTOPOINT), active | UInt32(IFF_LOOPBACK)] {
                        entry.ifa_flags = flags
                        XCTAssertNil(HostRoute.netmask(named: "test0", local: local, addresses: &entry))
                    }
                    entry.ifa_flags = active
                    entry.ifa_netmask = nil
                    XCTAssertNil(HostRoute.netmask(named: "test0", local: local, addresses: &entry))
                }
            }
        }
    }

    func testPeerCheckRequiresAnExactNumericSourceAndNonzeroPort() throws {
        let route = HostRoute.loopback
        XCTAssertTrue(route.permits(.hostPort(host: .ipv4(.loopback), port: 49152)))
        XCTAssertFalse(route.permits(.hostPort(host: .ipv4(.loopback), port: .any)))
        XCTAssertFalse(route.permits(.hostPort(host: .name("127.0.0.1", nil), port: 49152)))
        XCTAssertFalse(route.permits(.hostPort(host: .ipv6(.loopback), port: 49152)))
        let other = try XCTUnwrap(IPv4Address("192.168.12.1"))
        XCTAssertFalse(route.permits(.hostPort(host: .ipv4(other), port: 49152)))
    }

    func testUnavailableInterfacePreventsListeningAndDisappearanceDuringStartupUnwinds() async throws {
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        for missingAtStart in [true, false] {
            let index = OSAllocatedUnfairLock(initialState: missingAtStart ? 0 : if_nametoindex("lo0"))
            let route = HostRoute(loopbackIndex: { index.withLock { $0 } })
            do {
                _ = try await runtime.listen(name: "Studio", streaming: true, sharing: true, route: route, bind: {
                    channel, parameters in
                    XCTAssertFalse(missingAtStart)
                    let listener = try NWListener(using: parameters)
                    if channel == .http { index.withLock { $0 = 0 } }
                    return listener
                })
                XCTFail("Started on a missing interface")
            } catch {
                XCTAssertEqual(runtime.status, UInt8(DL_HOST_STOPPED))
            }
        }
    }

    func play(_ launch: StreamLaunch) async throws -> StreamSession {
        let stream = StreamSession()
        let decoder = VideoDecoder()
        try await stream.startLoopback(launch) { decoder.submit($0, codec: $1) }
        let limit = ContinuousClock.now + .seconds(4)
        do {
            while decoder.latest == nil, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            _ = try XCTUnwrap(decoder.latest)
            return stream
        } catch {
            stream.stop()
            throw error
        }
    }

    private func expectRetired(_ listener: NWListener, within duration: Duration = .seconds(2)) async throws {
        let deadline = ContinuousClock.now + duration
        while listener.state != .cancelled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(listener.state, .cancelled)
    }

    func testFixedHTTPPortCanRestartAfterARequestButRejectsConcurrentHosts() async throws {
        let host = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        let other = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { host.stop(); other.stop() }
        // Let the kernel pick an isolated loopback port, then keep that
        // port fixed across runs just like the LAN control listener.
        let captured = OSAllocatedUnfairLock<NWListener?>(initialState: nil)
        func start(_ runtime: HostRuntime, on port: NWEndpoint.Port) async throws -> HostRun {
            try await runtime.listen(name: "Studio", streaming: true, sharing: false, bind: { role, parameters in
                if role == .http {
                    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
                }
                let listener = try HostNetwork.bind(role, parameters)
                // Loopback alone can rebind without reuse, unlike a native LAN flow.
                XCTAssertEqual(listener.parameters.allowLocalEndpointReuse, role == .http && port != .any)
                if role == .http { captured.withLock { $0 = listener } }
                return listener
            })
        }
        let initial = try await start(host, on: .any)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: initial.port))
        host.stop()
        try await expectRetired(XCTUnwrap(captured.withLock { $0 }))
        let fixed = try await start(host, on: port)
        let active = try XCTUnwrap(captured.withLock { $0 })
        do {
            _ = try await start(other, on: port)
            XCTFail("Two hosts accepted the same control endpoint")
        } catch NWError.posix(.EADDRINUSE) {}
        XCTAssertEqual(other.status, UInt8(DL_HOST_STOPPED))
        try await checkH264(fixed)
        host.stop()
        try await expectRetired(active)
        let restarted = try await start(other, on: port)
        XCTAssertEqual(restarted.port, fixed.port)
        try await checkH264(restarted)
    }

    func testSharingListenerOnlyExistsForAnOutstandingTicket() async throws {
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let bindings = OSAllocatedUnfairLock(initialState: [NWListener]())
        let run = try await runtime.listen(name: "Studio", streaming: true, sharing: true, bind: { role, parameters in
            let listener = try NWListener(using: parameters)
            if role == .sharing { bindings.withLock { $0.append(listener) } }
            return listener
        })
        XCTAssertTrue(bindings.withLock { $0.isEmpty })
        let client = SunshineSessionClient(store: IsolatedPairings())
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let peer = try XCTUnwrap(run.pairedCertificates().first)
        for grants: SharingPermissions in [[], [.sendText]] {
            try run.authorize(peer, .synthetic, grants)
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                        height: 720, fps: 60, bitrateKbps: 15_000)
            let stream = try await play(launch)
            XCTAssertTrue(bindings.withLock { $0.isEmpty })
            if grants.isEmpty {
                do {
                    _ = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
                    XCTFail("Received a ticket without local grants")
                } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
                XCTAssertTrue(bindings.withLock { $0.isEmpty })
                stream.stop()
                let limit = ContinuousClock.now + .seconds(3)
                while runtime.status == DL_HOST_IN_SESSION, ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(runtime.status, UInt8(DL_HOST_AVAILABLE))
                continue
            }
            defer { stream.stop() }
            _ = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let original = try XCTUnwrap(bindings.withLock { $0.last })
            XCTAssertEqual(original.state, .ready)
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let current = try XCTUnwrap(bindings.withLock { $0.last })
            XCTAssertFalse(current === original)
            try await expectRetired(original)
            XCTAssertEqual(current.state, .ready)
            let remote = try await SharingSession.connect(ticket, grants: [.receiveText])
            defer { remote.stop() }
            try await expectRetired(current)
            XCTAssertEqual(remote.permissions, [.receiveText])
            XCTAssertEqual(run.sharing()?.permissions, [.sendText])
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        }
    }

    func testFailedBindAndUnusedTicketLeaveTheStreamAvailableForSharing() async throws {
        let runtime = try XCTUnwrap(HostRuntime(store: nil, now: { .now }))
        defer { runtime.stop() }
        let failOnce = OSAllocatedUnfairLock(initialState: true)
        let bound = OSAllocatedUnfairLock<NWListener?>(initialState: nil)
        let run = try await runtime.listen(name: "Studio", streaming: true, sharing: true, bind: { role, parameters in
            if role == .sharing, failOnce.withLock({ flag in
                defer { flag = false }
                return flag
            }) { throw POSIXError(.EADDRINUSE) }
            let listener = try NWListener(using: parameters)
            if role == .sharing { bound.withLock { $0 = listener } }
            return listener
        })
        let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
        let client = SunshineSessionClient(store: IsolatedPairings())
        try await client.pair(id: run.id, endpoint: endpoint) { pin in
            do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
        }
        let peer = try XCTUnwrap(run.pairedCertificates().first)
        try run.authorize(peer, .synthetic, [.receiveFiles])
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        let stream = try await play(launch)
        defer { stream.stop() }
        do {
            _ = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            XCTFail("Issued a ticket after failing to create its listener")
        } catch { XCTAssertEqual(error as? SessionError, .unauthorized) }
        XCTAssertFalse(failOnce.withLock { $0 })
        XCTAssertNil(bound.withLock { $0 })
        let issued = ContinuousClock.now
        _ = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
        let idle = try XCTUnwrap(bound.withLock { $0 })
        try await expectRetired(idle, within: .seconds(12))
        XCTAssertGreaterThanOrEqual(issued.duration(to: .now), .seconds(9))
        XCTAssertNil(run.sharing())
        XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
        let fresh = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
        let remote = try await SharingSession.connect(fresh, grants: [.sendFiles])
        defer { remote.stop() }
        XCTAssertEqual(remote.permissions, [.sendFiles])
        XCTAssertEqual(run.sharing()?.permissions, [.receiveFiles])
    }

    func testLosingAnyListenerEndsTheLaunchAndAllowsAFreshStart() async throws {
        let store = HostIdentityStore(storage: MemoryHostIdentityStorage())
        let runtime = try XCTUnwrap(HostRuntime(store: store, now: { .now }))
        defer { runtime.stop() }
        let client = SunshineSessionClient(store: IsolatedPairings())
        for channel in HostNetwork.Channel.allCases {
            let captured = OSAllocatedUnfairLock<NWListener?>(initialState: nil)
            let run = try await runtime.listen(name: "Studio", streaming: true, sharing: true, bind: { role, parameters in
                XCTAssertEqual(parameters.requiredLocalEndpoint, .hostPort(host: .ipv4(.loopback), port: .any))
                let listener = try NWListener(using: parameters)
                if role == channel { captured.withLock { $0 = listener } }
                return listener
            })
            let endpoint = try HostEndpoint(host: "127.0.0.1", port: Int(run.port))
            if run.pairedCertificates().isEmpty {
                try await client.pair(id: run.id, endpoint: endpoint) { pin in
                    do { try run.approve(pin) } catch { XCTFail("Local approval failed") }
                }
            }
            let peer = try XCTUnwrap(run.pairedCertificates().first)
            try run.authorize(peer, .synthetic, [.sendText, .receiveFiles])
            let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                        height: 720, fps: 60, bitrateKbps: 15_000)
            var stream: StreamSession?
            defer { stream?.stop() }
            if channel == .sharing {
                stream = try await play(launch)
                _ = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            }
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_IN_SESSION))
            // Simulate a listener disappearing independently of a normal stop.
            try XCTUnwrap(captured.withLock { $0 }).cancel()
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while runtime.status != DL_HOST_STOPPED, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(runtime.status, UInt8(DL_HOST_STOPPED), "Lost \(channel)")
            XCTAssertThrowsError(try run.authorize(peer, .synthetic, []))
            XCTAssertTrue(run.pairedCertificates().isEmpty)
        }
    }
}
