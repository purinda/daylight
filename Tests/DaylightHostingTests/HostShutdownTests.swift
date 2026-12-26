import AppKit
import Darwin
import XCTest
@testable import Daylight
@testable import DaylightHosting
@testable import DaylightPairing

/// Inspect only the current process's loopback media and the known
/// listener ports. No connections or packets go to a retired port.
private enum LocalSockets {
    private static var lastError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    static func datagrams() throws -> Set<UInt16> {
        var ports = Set<UInt16>()
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { throw lastError }
        // Allow descriptors to open between the size query and enumeration.
        var entries = [proc_fdinfo](repeating: .init(), count: Int(size) / stride + 64)
        let bytes = entries.withUnsafeMutableBytes {
            proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { throw lastError }
        guard Int(bytes).isMultiple(of: stride), Int(bytes) < entries.count * stride else {
            throw POSIXError(.EOVERFLOW)
        }
        for entry in entries.prefix(Int(bytes) / stride) where entry.proc_fdtype == PROX_FDTYPE_SOCKET {
            let fd = entry.proc_fd
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            guard result == 0, address.sin_family == AF_INET,
                  UInt32(bigEndian: address.sin_addr.s_addr) == INADDR_LOOPBACK else { continue }
            var kind: Int32 = 0
            length = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_TYPE, &kind, &length) == 0, kind == SOCK_DGRAM {
                ports.insert(UInt16(bigEndian: address.sin_port))
            }
        }
        return ports
    }

    // NWListener need not appear as a listening descriptor in this
    // process. Check whether its exact address can be bound again.
    // SO_REUSEADDR permits TIME_WAIT without sharing a listening port.
    static func tcpInUse(_ port: UInt16) throws -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw lastError }
        defer { close(fd) }
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0
        else { throw lastError }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return false }
        guard errno == EADDRINUSE else { throw lastError }
        return true
    }

    // Network.framework can retire listeners asynchronously.
    static func expectReusable(_ ports: Set<UInt16>, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while try ports.contains(where: tcpInUse) {
            guard ContinuousClock.now < deadline else {
                return XCTFail("Loopback listener port still in use", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

extension LoopbackStreamTests {
    func testQuitBeforePlayClosesReservedMediaAndListeners() async throws {
        try await checkSocketLifetime(.beforePlay)
    }

    func testQuitWithUnusedSharingInvitationClosesItsListener() async throws {
        try await checkSocketLifetime(.invited)
    }

    func testQuitWithLiveSharingReleasesMediaBeforeTheClientStops() async throws {
        try await checkSocketLifetime(.sharing)
    }

    private enum QuitPhase { case beforePlay, invited, sharing }

    private func checkSocketLifetime(_ phase: QuitPhase) async throws {
        let delegate = DaylightDelegate()
        let embedded = try XCTUnwrap(delegate.host)
        let (host, run, endpoint, client, peer) = try await pairedHost(sharing: true, using: embedded)
        defer { host.stop() }
        let listeners: Set<UInt16> = [run.port, run.securePort, try XCTUnwrap(run.streamPort)]
        let paired = try LocalSockets.datagrams()
        XCTAssertEqual(listeners.count, 3)
        XCTAssertTrue(try listeners.allSatisfy(LocalSockets.tcpInUse))
        let all: SharingPermissions = [.sendText, .receiveText, .sendFiles, .receiveFiles]
        let input = RecordingInput()
        let probe = HostStreamActivityProbe()
        let desktop = probe.observing(HostDesktop(input: { _, _ in input }, open: HostDesktop.synthetic.open))
        try run.authorize(peer, desktop, all)
        let launch = try await client.launchDesktop(id: run.id, endpoint: endpoint, width: 1280,
                                                    height: 720, fps: 60, bitrateKbps: 15_000)
        // The client has not opened media yet. Only the host has added
        // its control, audio and video sockets since pairing.
        let media = try LocalSockets.datagrams().subtracting(paired)
        XCTAssertEqual(media.count, 3)
        XCTAssertEqual(probe.starts, 0)

        func quit(_ ports: Set<UInt16>) async throws {
            XCTAssertTrue(try media.isSubset(of: LocalSockets.datagrams()))
            XCTAssertEqual(delegate.prepareToTerminate { XCTFail("Unexpected deferred reply") }, .terminateNow)
            XCTAssertEqual(host.status, .stopped)
            XCTAssertFalse(probe.active)
            XCTAssertNil(run.sharing())
            XCTAssertThrowsError(try run.authorize(peer, desktop, all))
            XCTAssertTrue(try LocalSockets.datagrams().isDisjoint(with: media))
            try await LocalSockets.expectReusable(ports)
        }
        if phase == .beforePlay {
            try await quit(listeners)
            XCTAssertEqual(input.releases, 0)
            return
        }
        let termination = LoopbackTermination()
        try await receivePictures(launch, from: host, termination: termination) {
            XCTAssertTrue(probe.active)
            XCTAssertEqual(probe.starts, 1)
            try await input.exercise()
            let ticket = try await client.sharingInvitation(for: XCTUnwrap(launch.sharingRequest))
            let ports = listeners.union([ticket.port])
            XCTAssertEqual(ports.count, 4)
            XCTAssertTrue(try ports.allSatisfy(LocalSockets.tcpInUse))
            if phase == .sharing {
                let remote = try await SharingSession.connect(ticket, grants: all)
                defer { remote.stop() }
                let local = try XCTUnwrap(run.sharing())
                try await LocalSockets.expectReusable([ticket.port])
                XCTAssertTrue(try listeners.allSatisfy(LocalSockets.tcpInUse))
                try await SharingPeer.exchangeTextAndFiles(local, remote)
                try await quit(ports)
                XCTAssertTrue(local.permissions.isEmpty)
                let deadline = ContinuousClock.now + .seconds(2)
                while !remote.permissions.isEmpty, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(remote.permissions.isEmpty)
            } else {
                try await quit(ports)
            }
            try await termination.expect()
            XCTAssertEqual(input.releases, 1)
        }
    }
}
