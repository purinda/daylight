import CDaylightHost
import Foundation
import XCTest
@testable import DaylightHosting

/// Hosts a made-up desktop on loopback for a client that shares no code with
/// this package, such as the kit behind Daylight for iPhone and iPad. That
/// client's own tests run in another process. The two meet in the empty
/// directory that `DAYLIGHT_OTHER_CLIENT` names, and without it this does
/// nothing:
///
///     host.json   from here: the host's ID and its ports
///     pin         from the client: the PIN it pairs with
///     input       from here: each event as it comes, one to a line, "text"
///                 before what is typed as text, or "release" when
///                 everything held is let go
///     media.json  from here, twice a second: what the host sends
///     done        from the client, to end this. It ends by itself after
///                 `DAYLIGHT_OTHER_CLIENT_SECONDS`, or a minute.
///
/// Every key, picture and event is synthetic. No display, input device,
/// Keychain or other network is touched.
@MainActor
final class OtherClientTests: LoopbackTestCase {
    private struct Meeting: Encodable {
        let id: UUID
        let port, wakePort: UInt16
    }

    private struct Media: Encodable {
        let desktops, bitrateKbps, pictures, heldBack, reports, keyframeRequests, sendErrors: Int
    }

    /// Writes down what a client does, in place of doing it.
    private final class WrittenInput: HostInputSink, @unchecked Sendable {
        let isAuthorized = true
        private let file: FileHandle
        private let lock = NSLock()

        init(_ url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            file = try FileHandle(forWritingTo: url)
        }

        func handle(_ event: DLInput) {
            let fields = [event.kind, event.code, event.modifiers, event.flags].map(Int.init)
                + [event.x, event.y, event.max_x, event.max_y].map(Int.init)
            write(fields.map(String.init).joined(separator: " "))
        }

        func type(_ text: String) { write("text " + text) }

        func releaseAll() { write("release") }

        private func write(_ line: String) {
            lock.withLock { file.write(Data((line + "\n").utf8)) }
        }
    }

    func testHostsForAClientInAnotherProcess() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["DAYLIGHT_OTHER_CLIENT"] else {
            throw XCTSkip("Runs when a client's tests ask for it")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let seconds = environment["DAYLIGHT_OTHER_CLIENT_SECONDS"].flatMap(Int.init) ?? 60
        let input = try WrittenInput(directory.appendingPathComponent("input"))
        let media = DirectMediaTaps()
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        defer { host.stop() }
        let settings = HostRuntime.SavedHosting(inputReady: true, directMedia: media.host) { access in
            let factory: HostInputFactory?
            if access.input { factory = { _, _ in input } } else { factory = nil }
            return HostDesktop(input: factory, open: { width, height, _, _ in
                try DirectMediaNoiseSource(width: width, height: height)
            })
        }
        let run = try await host.start(name: "Harbor", on: .loopback, streaming: true, sharing: true,
                                       allowHEVC: true, savedHosting: settings)
        let meeting = Meeting(id: run.id, port: run.port, wakePort: try XCTUnwrap(run.wakePort))
        try JSONEncoder().encode(meeting).write(to: directory.appendingPathComponent("host.json"), options: .atomic)

        let pin = directory.appendingPathComponent("pin"), done = directory.appendingPathComponent("done")
        let end = ContinuousClock.now + .seconds(seconds)
        var isApproved = false
        while ContinuousClock.now < end, !FileManager.default.fileExists(atPath: done.path) {
            // As the Mac's owner does with Pair & Allow, once the client asks.
            if !isApproved, let digits = try? String(contentsOf: pin, encoding: .utf8),
               let request = run.pendingPairing() {
                try run.decidePairing(request.id, digits)
                isApproved = true
            }
            let sent = media.sender?.statistics
            let state = Media(desktops: media.count, bitrateKbps: sent?.bitrateKbps ?? 0,
                              pictures: sent?.pictures ?? 0, heldBack: sent?.skippedTicks ?? 0,
                              reports: sent?.reports ?? 0, keyframeRequests: sent?.keyframeRequests ?? 0,
                              sendErrors: sent?.sendErrors ?? 0)
            try JSONEncoder().encode(state).write(to: directory.appendingPathComponent("media.json"), options: .atomic)
            try await Task.sleep(for: .milliseconds(isApproved ? 500 : 50))
        }
        XCTAssertTrue(isApproved, "No client came")
    }
}
