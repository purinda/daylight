import CoreMedia
import DaylightDiscovery
import DaylightPairing
import Foundation
import os

/// What the app asks a paired Mac for over the internet. The host treats
/// each value as a preference and answers with what it will use, within this
/// device's saved access, exactly as it does on its local network.
package struct DirectDesktopRequest: Equatable, Sendable {
    package let width: Int
    package let height: Int
    package let fps: Int
    /// This Mac decodes HEVC in hardware and the user allows it.
    package let hevc: Bool
    /// The picture settings' bitrate. The host starts there and never exceeds it.
    package let bitrateKbps: Int

    package init(width: Int, height: Int, fps: Int, hevc: Bool, bitrateKbps: Int) {
        self.width = width
        self.height = height
        self.fps = fps
        self.hevc = hevc
        self.bitrateKbps = bitrateKbps
    }

    /// Audio and every sharing direction this Mac supports. The host narrows
    /// both to the device's saved access. A host starts every direct launch
    /// afresh, so there is nothing to resume.
    var launch: DirectLaunchRequest {
        DirectLaunchRequest(resume: false, width: width, height: height, fps: fps, hevc: hevc, audio: true,
                            startBitrateKbps: bitrateKbps, maximumBitrateKbps: bitrateKbps,
                            sharing: HostAccess.all.sharing)
    }
}

/// Why a desktop did not open over the internet, in the terms the app
/// explains it to the user.
package enum DirectDesktopFailure: Error, Equatable, Sendable {
    /// The Macs did not meet, or their link ended before the host answered.
    /// Trying again may work.
    case unreachable
    /// The host does not let this device connect.
    case denied
    /// Another device is using the desktop.
    case busy
    /// The host cannot open a desktop of the requested size, rate or bitrate.
    case unsupported
    /// The host speaks another version of the direct protocol.
    case incompatible
    /// Hosting stopped, or the host ended the desktop before it opened.
    case unavailable

    init(_ failure: DirectConnectionFailure) {
        switch failure {
        case .undelivered, .unreachable: self = .unreachable
        case .refused(.blocked): self = .denied
        case .refused(.busy): self = .busy
        case .refused(.invalidRequest): self = .unsupported
        case .refused(.unsupportedVersion): self = .incompatible
        case .refused(.unavailable): self = .unavailable
        case .ended(let reason):
            switch DirectDesktopEnding(reason) {
            case .revoked: self = .denied
            case .hostStopped, .endedByHost: self = .unavailable
            case .mediaFailed, .lost: self = .unreachable
            }
        }
    }
}

/// Why a desktop ended other than because this Mac stopped it.
package enum DirectDesktopEnding: Error, Equatable, Sendable {
    /// The host's operator ended it.
    case endedByHost
    /// The host changed this device's access.
    case revoked
    /// Hosting stopped, for example because the host went to sleep.
    case hostStopped
    /// Pictures stopped decoding, or media stopped arriving.
    case mediaFailed
    /// The link went silent or closed, or carried something unexpected.
    case lost

    init(_ reason: DirectEndReason) {
        switch reason {
        case .endedByHost: self = .endedByHost
        case .revoked: self = .revoked
        case .hostStopped: self = .hostStopped
        case .mediaFailed: self = .mediaFailed
        case .disconnected, .protocolError, .timedOut: self = .lost
        }
    }
}

/// Opens a paired Mac's desktop when it does not answer on the local
/// network. The account directory relays a signed wake request, the
/// coordinator introduces the two Macs, and each authenticates the other with
/// its existing pairing before the host applies this device's saved access.
package final class DirectDesktopConnector: Sendable {
    private let connector: DirectConnector

    /// Wakes hosts through `directory` and meets them at `coordinator`. Uses
    /// the same pairing client as Connect, so forgetting or pairing again ends
    /// an attempt at once.
    package convenience init(client: SunshineSessionClient, directory: AccountDiscovery, coordinator: DirectEndpoint) {
        self.init(DirectConnector(client: client, relay: directory, coordinator: coordinator))
    }

    init(_ connector: DirectConnector) {
        self.connector = connector
    }

    /// Returns once the host has committed to a desktop. Nothing plays until
    /// the caller plays it. Throws `DirectDesktopFailure`, a pairing error, or
    /// `CancellationError`, which also withdraws an undelivered wake request.
    package func open(_ host: UUID, _ request: DirectDesktopRequest) async throws -> DirectDesktop {
        do {
            return DirectDesktop(try await connector.open(host, request: request.launch))
        } catch let failure as DirectConnectionFailure {
            throw DirectDesktopFailure(failure)
        }
    }
}

/// One desktop opened over the internet. It lasts only while its owner holds
/// it: releasing one that has not ended ends it as `stop()` would.
package final class DirectDesktop: Sendable {
    let session: DirectClientSession
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    init(_ session: DirectClientSession) {
        self.session = session
    }

    /// Whether the host takes this Mac's input.
    package var inputAllowed: Bool { session.reply.inputAllowed }

    /// The latest round trip on the link, in milliseconds.
    package var estimatedRTT: Int? {
        session.estimatedRTT.map { Int(($0 / .milliseconds(1)).rounded()) }
    }

    /// The receiver's suggestion for the next automatic session, in percent.
    package var bitrateAdjustmentPercent: Int { session.bitrateAdjustmentPercent }

    /// Arm the receiver, then ask the host to play. Throws the ending if the
    /// desktop ended first. `ended` reports, once and on another queue, an
    /// ending this Mac did not ask for. Never wait there for another queue.
    package func play(video: @escaping @Sendable (Data, CMVideoCodecType) -> Bool,
                      ended: @escaping @Sendable (DirectDesktopEnding) -> Void) throws {
        do {
            try session.play(video: video) { [stopped] reason in
                guard !stopped.withLock({ $0 }) else { return }
                ended(DirectDesktopEnding(reason))
            }
        } catch DirectClientSession.Failure.ended(let reason) {
            throw DirectDesktopEnding(reason)
        }
    }

    /// One GameStream input payload. False if the host does not take input
    /// from this Mac or the desktop is not playing.
    package func send(input payload: Data) -> Bool {
        session.send(input: payload)
    }

    /// End the desktop from this side. Idempotent, and never waits for a
    /// picture still being decoded.
    package func stop() {
        stopped.withLock { $0 = true }
        session.stop()
    }
}
