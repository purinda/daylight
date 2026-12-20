import XCTest
@testable import DaylightHosting

/// What the app asks for over the internet, and how it reads each outcome.
final class DirectDesktopAdapterTests: XCTestCase {
    func testARequestAsksForAudioAndEverySharingDirectionWithinThePictureBitrate() {
        let request = DirectDesktopRequest(width: 2560, height: 1440, fps: 60, hevc: true, bitrateKbps: 35_000)
        XCTAssertEqual(request.launch, DirectLaunchRequest(
            resume: false, width: 2560, height: 1440, fps: 60, hevc: true, audio: true,
            startBitrateKbps: 35_000, maximumBitrateKbps: 35_000, sharing: HostAccess.all.sharing
        ))
    }

    func testOnlyALinkThatNeverFormedOrFailedReadsAsUnreachable() {
        let failures: [(DirectConnectionFailure, DirectDesktopFailure)] = [
            (.undelivered, .unreachable),
            (.unreachable, .unreachable),
            (.refused(.blocked), .denied),
            (.refused(.busy), .busy),
            (.refused(.invalidRequest), .unsupported),
            (.refused(.unsupportedVersion), .incompatible),
            (.refused(.unavailable), .unavailable),
            (.ended(.revoked), .denied),
            (.ended(.hostStopped), .unavailable),
            (.ended(.endedByHost), .unavailable),
            (.ended(.mediaFailed), .unreachable),
            (.ended(.disconnected), .unreachable),
            (.ended(.protocolError), .unreachable),
            (.ended(.timedOut), .unreachable)
        ]
        for (failure, expected) in failures {
            XCTAssertEqual(DirectDesktopFailure(failure), expected, "\(failure)")
        }
    }

    func testEndingsKeepTheHostsReasonAndFoldTransportLossTogether() {
        let endings: [(DirectEndReason, DirectDesktopEnding)] = [
            (.endedByHost, .endedByHost),
            (.revoked, .revoked),
            (.hostStopped, .hostStopped),
            (.mediaFailed, .mediaFailed),
            (.disconnected, .lost),
            (.protocolError, .lost),
            (.timedOut, .lost)
        ]
        for (reason, expected) in endings {
            XCTAssertEqual(DirectDesktopEnding(reason), expected, "\(reason)")
        }
    }
}
