import AppKit
import CDaylightHost
import DaylightClipboard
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
/// With `DAYLIGHT_OTHER_CLIENT_INTERNET=1`, `host.json` also gives the
/// loopback STUN server's `stunPort`. After pairing, the client publishes
/// one signed `invitation` and this host writes its signed `acceptance`.
/// Both are raw wire bytes written atomically. The files stand in for the
/// directory. The two routers translate ports and require outbound traffic.
///
/// With `DAYLIGHT_BENCHMARK=1`, profile.json configures the loopback
/// routers. A measuring/armed handshake starts the timed network events.
/// With `traceRate: true`, the final media.json includes the sender's
/// cumulative counters at arming and every 250 ms thereafter.
/// The fixture never records input, taps a real screen or hosts off loopback.
///
/// In a dedicated reference build, DAYLIGHT_REFERENCE_STREAM=1 exercises
/// the app's restricted host policy on loopback. Its trace is field-host.json.
///
/// With `DAYLIGHT_OTHER_CLIENT_SHARING=1`, the client sends a copy and
/// file first. This test writes `sharing-received` after checking both
/// and `sharing-sent` once the return file is acknowledged. Both markers
/// are empty. All text and file contents travel on the sharing stream.
/// DAYLIGHT_OTHER_CLIENT_DESTINATION=iPhone or iPad also checks the
/// folder advertised by a current client after it saves the return file.
///
/// The made-up desktop has a pointer for a client that asks where it is. It
/// starts in the middle of the picture, moves a point for each step of a
/// relative event, stops at the edges, and goes where an absolute one says.
///
/// Every key, picture and event is synthetic. No display, input device,
/// general pasteboard, Keychain or other network is touched.
@MainActor
final class OtherClientTests: LoopbackTestCase {
    private struct Meeting: Encodable {
        let id: UUID
        let port, wakePort: UInt16
        let stunPort: UInt16?
    }

    private struct Media: Encodable {
        let desktops, bitrateKbps, pictures, heldBack, reports, keyframeRequests, sendErrors: Int
        var cpuPercent: Double?
        var peakRSSBytes: Int?
        var referenceTicks: [Int]?
        var rateSamples: [RateSample]?
        #if DAYLIGHT_HOST_METRICS
        var recovery: DirectRecoveryTrace?
        var quic: [BenchmarkQUIC.Sample]?
        var quicPID: Int?
        #endif
        #if DEBUG || DAYLIGHT_HOST_METRICS
        var surfaceMS: DirectHostMetrics.Distribution?
        #endif
    }

    private struct BenchmarkOptions: Decodable {
        enum Arm: String, Decodable {
            case baseline, A, B, AB, audio, keyframe, probe, combined
            case buffer, emergency, both
            var paceFromDelivery: Bool { self == .A || self == .AB || self == .probe || self == .combined }
            var compactAudio: Bool { self == .audio || self == .combined }
            var smallKeyframes: Bool { self == .keyframe || self == .combined }
            var waitForProgress: Bool { self == .B || self == .AB }
            var bufferGuard: Bool { self == .buffer || self == .both }
            var emergencyBudget: Bool { self == .emergency || self == .both }
        }
        let traceRate: Bool?
        let experiment: Arm?
    }

    private struct RateSample: Encodable {
        let elapsedMs, targetKbps, pictures, heldBack, keyframeRequests, keyframes, forcedKeyframes: Int
        #if DAYLIGHT_HOST_METRICS
        var datagrams = 0, bytes = 0, sendErrors = 0, localPending = 0
        #endif
    }

    private struct RateTrace {
        private let armed: ContinuousClock.Instant
        private var nextMs = 0
        private(set) var samples = [RateSample]()

        init(armed: ContinuousClock.Instant) { self.armed = armed }

        // Keep polling jitter out of the schedule. After a delayed poll, record
        // only the current observation, never backfill missed samples.
        mutating func sample(at now: ContinuousClock.Instant,
                             _ read: @autoclosure () -> DirectMediaSender.Statistics?) {
            let elapsed = Int(armed.duration(to: now) / .milliseconds(1))
            guard elapsed >= nextMs, let sender = read() else { return }
            nextMs = (elapsed / 250 + 1) * 250
            samples.append(RateSample(elapsedMs: elapsed, targetKbps: sender.bitrateKbps,
                                      pictures: sender.pictures, heldBack: sender.skippedTicks,
                                      keyframeRequests: sender.keyframeRequests, keyframes: sender.keyframes,
                                      forcedKeyframes: sender.forcedKeyframes))
            #if DAYLIGHT_HOST_METRICS
            let i = samples.count - 1
            samples[i].datagrams = sender.datagrams
            samples[i].bytes = sender.bytes
            samples[i].sendErrors = sender.sendErrors
            samples[i].localPending = sender.localPending
            #endif
        }
    }

    func testBenchmarkArmSelectsOnlyRequestedPolicies() throws {
        for (name, a, b) in [("baseline", false, false), ("A", true, false), ("B", false, true), ("AB", true, true),
                             ("audio", false, false), ("keyframe", false, false), ("probe", true, false),
                             ("combined", true, false), ("buffer", false, false), ("emergency", false, false),
                             ("both", false, false)] {
            let arm = try XCTUnwrap(BenchmarkOptions.Arm(rawValue: name))
            XCTAssertEqual(arm.paceFromDelivery, a)
            XCTAssertEqual(arm.waitForProgress, b)
            XCTAssertEqual(arm.compactAudio, name == "audio" || name == "combined")
            XCTAssertEqual(arm.smallKeyframes, name == "keyframe" || name == "combined")
            XCTAssertEqual(arm.bufferGuard, name == "buffer" || name == "both")
            XCTAssertEqual(arm.emergencyBudget, name == "emergency" || name == "both")
        }
        XCTAssertNil(BenchmarkOptions.Arm(rawValue: "invalid"))
    }

    #if DAYLIGHT_HOST_METRICS
    func testBenchmarkTraceRetainsDiscardedHandoffsAndCountsEncodedBudgets() {
        let rates = DirectRecoveryTrace.Rates(targetKbps: 500, pacingKbps: 500, queuedBytes: 0,
                                              capacityKbps: nil, releasedKbps: nil, receivedKbps: nil)
        var trace = DirectRecoveryTrace(start: 0, traceDelivery: true, bufferGuard: true, emergencyBudget: true)
        // One block with two data packets per keyframe.
        var packets = DirectRecoveryTrace.Packets()
        var header = [UInt32](repeating: 0, count: 8)
        for index in 0..<2 {
            header[7] = (UInt32(2) << 22 | UInt32(index) << 12).littleEndian
            header.withUnsafeBytes { packets.observe($0) }
        }
        trace.queued(1, bytes: 1500, first: 1, last: 2, rates: rates, at: 0, packets: packets)
        trace.queued(2, bytes: 1500, first: 3, last: 4, rates: rates, at: 0, packets: packets)
        trace.released(video: 1, bytes: 900, sequence: 1, at: 0)
        trace.transition(.guardPause, at: 1, rates: rates)
        trace.discardPending(3)
        trace.transition(.guardResume, at: 2, rates: rates)
        trace.queued(3, bytes: 1500, first: 2, last: 3, rates: rates, at: 3, packets: packets)
        trace.released(video: 2, bytes: 900, sequence: 2, at: 4)
        trace.released(video: 3, bytes: 600, sequence: 3, at: 5)
        XCTAssertEqual(trace.delivery?.map(\.released), [1, 0, 2])
        XCTAssertEqual(trace.events.filter { $0.kind == .last }.compactMap(\.picture), [3])
        XCTAssertEqual(trace.discardedVideoPackets, 3)
        XCTAssertEqual(trace.guardPauses, 1)
        XCTAssertEqual(trace.guardResumes, 1)

        trace.transition(.emergencyEnter, at: 6, rates: rates)
        trace.budgeted(picture: 4, keyframe: true, bytes: 1201, budget: 1200, kbps: 400, at: 7)
        trace.budgeted(picture: 5, keyframe: false, bytes: 1300, budget: 900, kbps: 500, at: 8)
        trace.budgeted(picture: 6, keyframe: true, bytes: 1500, budget: 1500, kbps: 500, at: 9)
        trace.transition(.emergencyExit, at: 10, rates: rates)
        XCTAssertEqual(trace.emergencyEntries, 1)
        XCTAssertEqual(trace.emergencyExits, 1)
        XCTAssertEqual(trace.budgetedFrames, 3)
        XCTAssertEqual(trace.budgetedKeyframes, 2)
        XCTAssertEqual(trace.oversizeKeyframes, 1)
        XCTAssertEqual(trace.minimumVideoKbps, 400)
        XCTAssertEqual(trace.minimumFrameBudgetBytes, 900)
        let budgets = trace.events.filter { $0.kind == .budgetedKeyframe }
        XCTAssertEqual(budgets.compactMap(\.picture), [4, 6])
        XCTAssertEqual(budgets.compactMap(\.bytes), [1200, 1500])
        XCTAssertFalse(trace.truncated)
    }
    #endif

    func testRateTraceKeepsDeadlinesAndSkipsMissedPolls() {
        let start = ContinuousClock.now
        var trace = RateTrace(armed: start)
        var sent = DirectMediaSender.Statistics()
        sent.bitrateKbps = 5_000
        trace.sample(at: start, sent)
        sent.bitrateKbps = 1_000
        #if DAYLIGHT_HOST_METRICS
        sent.datagrams = 5
        sent.bytes = 400
        sent.localPending = 2
        #endif
        for ms in [249, 256, 500, 1_008, 1_009] {
            trace.sample(at: start + .milliseconds(ms), sent)
        }
        XCTAssertEqual(trace.samples.map(\.elapsedMs), [0, 256, 500, 1_008])
        XCTAssertEqual(trace.samples.map(\.targetKbps), [5_000, 1_000, 1_000, 1_000])
        #if DAYLIGHT_HOST_METRICS
        XCTAssertEqual(trace.samples.map(\.localPending), [0, 2, 2, 2])
        XCTAssertEqual(trace.samples.last?.datagrams, 5)
        XCTAssertEqual(trace.samples.last?.bytes, 400)
        #endif
    }

    /// Exercise the Mac's automatic clipboard observer and download handling
    /// with a private pasteboard and a fresh directory inside the meeting.
    @MainActor
    private final class SharingCheck {
        enum Stage { case waiting, receiving, copying, sending, complete }
        enum Failure: Error { case missingPermissions, wrongClipboard, wrongFile, transferFailed }

        private let directory: URL
        private let folder: URL
        private let pasteboard: NSPasteboard
        private let board: SharingPasteboard
        private let model: HostSharingModel
        private(set) var stage = Stage.waiting

        init(in directory: URL) throws {
            self.directory = directory
            folder = directory.appending(component: "Mac-fixtures", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            pasteboard = NSPasteboard.withUniqueName()
            board = SharingPasteboard(pasteboard)
            model = HostSharingModel(board: board, downloads: folder)
        }

        func stop() {
            model.detach()
            pasteboard.releaseGlobally()
        }

        func advance(_ run: HostRun) async throws {
            if case .error = model.notice { throw Failure.transferFailed }
            switch stage {
            case .waiting:
                guard let session = run.sharing() else { return }
                model.attach(session)
                guard model.permissions == HostAccess.all.sharing else { throw Failure.missingPermissions }
                stage = .receiving
            case .receiving:
                guard let file = model.incoming, file.state != .active else { return }
                guard file.state == .saved, let download = file.download,
                      download.savedName == "From-iOS.bin", file.size == 262_145,
                      try Data(contentsOf: download.folder.appending(component: "From-iOS.bin"))
                        == Data(repeating: 0x5a, count: 262_145) else { throw Failure.wrongFile }
                guard board.isRemoteCopy, try await board.read().1.utf8.elementsEqual("Hello from iOS 🌏".utf8)
                else { throw Failure.wrongClipboard }
                try Data().write(to: directory.appending(component: "sharing-received"), options: .withoutOverwriting)
                _ = try board.write("Hello from Mac ☀️", ifUnchanged: board.changeCount)
                stage = .copying
            case .copying:
                guard model.notice == .textSent else { return }
                let source = folder.appending(component: "From-Mac.bin")
                try Data(repeating: 0xc3, count: 262_147).write(to: source, options: .withoutOverwriting)
                model.sendFile(source)
                stage = .sending
            case .sending:
                guard let file = model.outgoing, file.state != .active else { return }
                guard file.state == .sent else { throw Failure.transferFailed }
                if let device = ProcessInfo.processInfo.environment["DAYLIGHT_OTHER_CLIENT_DESTINATION"] {
                    switch device {
                    case "iPhone": XCTAssertEqual(file.sentDestinations, [.iPhoneReceived])
                    case "iPad": XCTAssertEqual(file.sentDestinations, [.iPadReceived])
                    default: XCTFail("Expected iPhone or iPad for the destination check")
                    }
                }
                try Data().write(to: directory.appending(component: "sharing-sent"), options: .withoutOverwriting)
                stage = .complete
            case .complete: break
            }
        }
    }

    /// Writes down what a client does, in place of doing it.
    private final class WrittenInput: HostInputSink, @unchecked Sendable {
        let isAuthorized = true
        private let file: FileHandle?
        private let lock = NSLock()
        /// Where the pointer is, as a fraction of the picture.
        private var pointer = CGPoint(x: 0.5, y: 0.5)
        private var picture = CGSize(width: 1, height: 1)

        init(_ url: URL?) throws {
            guard let url else { file = nil; return }
            FileManager.default.createFile(atPath: url.path, contents: nil)
            file = try FileHandle(forWritingTo: url)
        }

        func handle(_ event: DLInput) {
            if file != nil {
                let fields = [event.kind, event.code, event.modifiers, event.flags].map(Int.init)
                    + [event.x, event.y, event.max_x, event.max_y].map(Int.init)
                write(fields.map(String.init).joined(separator: " "))
            }
            lock.withLock {
                switch Int32(event.kind) {
                case DL_INPUT_RELATIVE:
                    pointer.x += CGFloat(event.x) / picture.width
                    pointer.y += CGFloat(event.y) / picture.height
                case DL_INPUT_ABSOLUTE where event.max_x > 0 && event.max_y > 0:
                    pointer = CGPoint(x: CGFloat(event.x) / CGFloat(event.max_x),
                                      y: CGFloat(event.y) / CGFloat(event.max_y))
                default: return
                }
                pointer = CGPoint(x: min(max(pointer.x, 0), 1), y: min(max(pointer.y, 0), 1))
            }
        }

        func type(_ text: String) { write("text " + text) }

        func releaseAll() { write("release") }

        func place(width: Int, height: Int) -> HostPointerPlace {
            lock.withLock {
                picture = CGSize(width: width, height: height)
                return HostPointerPlace(pointer, on: CGSize(width: 1, height: 1), in: CGSize(width: 1, height: 1))
            }
        }

        private func write(_ line: String) {
            lock.withLock { file?.write(Data((line + "\n").utf8)) }
        }
    }

    func testHostsForAClientInAnotherProcess() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["DAYLIGHT_OTHER_CLIENT"] else {
            throw XCTSkip("Runs when a client's tests ask for it")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let seconds = environment["DAYLIGHT_OTHER_CLIENT_SECONDS"].flatMap(Int.init) ?? 60
        let field = environment["DAYLIGHT_REFERENCE_STREAM"] == "1"
        let benchmarking = environment["DAYLIGHT_BENCHMARK"] == "1"
        let checkSharing = environment["DAYLIGHT_OTHER_CLIENT_SHARING"] == "1"
        guard !field || (!benchmarking && !checkSharing) else { throw HostRuntime.Failure.invalidConfiguration }
        #if !DAYLIGHT_REFERENCE_STREAM
        guard !field else { throw HostRuntime.Failure.invalidConfiguration }
        #endif
        let sharing = checkSharing ? try SharingCheck(in: directory) : nil
        defer { sharing?.stop() }
        let profile = benchmarking ? try Data(contentsOf: directory.appending(component: "profile.json")) : nil
        let reference = try profile.flatMap { try BenchmarkReference.from(profile: $0) }
        let options = try profile.map { try JSONDecoder().decode(BenchmarkOptions.self, from: $0) }
        let arm = options?.experiment ?? .baseline
        let traceRate = options?.traceRate == true
        let input = try WrittenInput(benchmarking || field ? nil : directory.appendingPathComponent("input"))
        let media = DirectMediaTaps()
        let preparation = BenchmarkDesktop.Preparation()
        let host = try XCTUnwrap(EmbeddedHost(workspace: NotificationCenter(),
                                              store: HostIdentityStore(storage: MemoryHostIdentityStorage())))
        defer {
            host.stop()
            #if DEBUG || DAYLIGHT_HOST_METRICS
            if benchmarking { DirectHostMetrics.flush() }
            #endif
        }
        let studio = HostDisplayChoice(id: 71, title: "Studio")
        let laptop = HostDisplayChoice(id: 48, title: "Laptop")
        let screens = HostDisplays(choices: [laptop, studio], first: studio)
        let standard = HostRuntime.SavedHosting(inputReady: true, directMedia: media.host) { access in
            screens.desktop { id in
                let factory: HostInputFactory?
                if access.input { factory = { _, _ in input } } else { factory = nil }
                let open: HostDesktop.Open = { width, height, fps, fail in
                    if benchmarking {
                        return try BenchmarkDesktop(width: width, height: height, preparation: preparation,
                                                    fps: fps, reference: reference)
                    }
                    if id == laptop.id { return try HostDesktop.synthetic.open(width, height, fps, fail) }
                    return try DirectMediaNoiseSource(width: width, height: height)
                }
                let cursor = HostCursorSource(open: open) {
                    { width, height, _ in
                        let size = id == laptop.id ? CGSize(width: 1440, height: 900) : CGSize(width: width, height: height)
                        return HostCursor(place: input.place(width: width, height: height), display: size)
                    }
                }
                return HostDesktop(input: factory, pointer: { input.place(width: $0, height: $1) }, cursor: cursor, open: open)
            }
        }
        #if DAYLIGHT_REFERENCE_STREAM
        let fieldOutput = directory.appending(component: "field-host.json")
        let settings = field ? HostRuntime.SavedHosting.referenceHost(output: fieldOutput) : standard
        #else
        let settings = standard
        #endif
        let run = try await host.start(name: "Harbor", on: .loopback, streaming: true, sharing: !field,
                                       allowHEVC: true, savedHosting: settings)
        let internet: LoopbackInternet?
        if let profile {
            internet = try LoopbackInternet(benchmark: BenchmarkLink(profile: profile))
        } else {
            internet = environment["DAYLIGHT_OTHER_CLIENT_INTERNET"] == "1" ? try LoopbackInternet() : nil
        }
        let meeting = Meeting(id: run.id, port: run.port, wakePort: try XCTUnwrap(run.wakePort),
                              stunPort: internet?.stun.port)
        try JSONEncoder().encode(meeting).write(to: directory.appendingPathComponent("host.json"), options: .atomic)

        let pin = directory.appendingPathComponent("pin"), done = directory.appendingPathComponent("done")
        let invitation = directory.appending(component: "invitation")
        let end = ContinuousClock.now + .seconds(seconds)
        var isApproved = false
        var servedInternetLink = false
        var started: BenchmarkUsage?
        var rateTrace: RateTrace?
        #if DAYLIGHT_HOST_METRICS
        var quic: BenchmarkQUIC?
        #endif
        var nextReport = ContinuousClock.now
        let measuring = directory.appending(component: "measuring")
        func report(final: Bool) throws {
            let sent = media.sender?.statistics
            var state = Media(desktops: media.count, bitrateKbps: sent?.bitrateKbps ?? 0,
                              pictures: sent?.pictures ?? 0, heldBack: sent?.skippedTicks ?? 0,
                              reports: sent?.reports ?? 0, keyframeRequests: sent?.keyframeRequests ?? 0,
                              sendErrors: sent?.sendErrors ?? 0)
            if final {
                state.referenceTicks = reference?.ticks
                rateTrace?.sample(at: .now, sent)
                state.rateSamples = rateTrace?.samples
                #if DAYLIGHT_HOST_METRICS
                state.recovery = media.sender?.recoveryTrace()
                if let quic {
                    state.quic = quic.measurements()
                    state.quicPID = Int(ProcessInfo.processInfo.processIdentifier)
                }
                #endif
            }
            if final, let started {
                let last = try BenchmarkUsage()
                state.cpuPercent = last.cpuPercent(since: started)
                state.peakRSSBytes = last.peakRSSBytes
                #if DEBUG || DAYLIGHT_HOST_METRICS
                state.surfaceMS = preparation.distribution
                #endif
            }
            try JSONEncoder().encode(state).write(to: directory.appendingPathComponent("media.json"), options: .atomic)
        }
        while ContinuousClock.now < end, !FileManager.default.fileExists(atPath: done.path) {
            // As the Mac's owner does with Pair & Allow, once the client asks.
            if !isApproved, let digits = try? String(contentsOf: pin, encoding: .utf8),
               let request = run.pendingPairing() {
                try run.decidePairing(request.id, digits)
                isApproved = true
            }
            if let internet, isApproved, !servedInternetLink, FileManager.default.fileExists(atPath: invitation.path) {
                // Check the paired signer, host, timestamp, replay and access
                // in the same admission path used for a directory delivery.
                let caller = try run.acceptInvitation(Data(contentsOf: invitation))
                let remaining = ContinuousClock.now.duration(to: end)
                let link = try await DirectSession.accept(caller.invitation, on: run, peer: caller.peer,
                                                          stun: internet.stun, timeout: min(.seconds(20), remaining)) {
                    try $0.write(to: directory.appending(component: "acceptance"), options: .atomic)
                }
                try run.serveDirect(link, caller.peer)
                #if DAYLIGHT_HOST_METRICS
                if traceRate, environment["DAYLIGHT_BENCHMARK_MTU"] == "1500" {
                    quic = BenchmarkQUIC(link.transport)
                }
                #endif
                servedInternetLink = true
            }
            try await sharing?.advance(run)
            if benchmarking, let internet, started == nil, FileManager.default.fileExists(atPath: measuring.path) {
                started = try BenchmarkUsage()
                internet.startBenchmark()
                if traceRate {
                    #if DAYLIGHT_HOST_METRICS
                    media.sender?.startRecoveryTrace(paceFromDelivery: arm.paceFromDelivery,
                                                     waitForProgress: arm.waitForProgress,
                                                     compactAudio: arm.compactAudio, smallKeyframes: arm.smallKeyframes,
                                                     probeDeliveryCapacity: arm == .probe,
                                                     traceDelivery: environment["DAYLIGHT_BENCHMARK_CLIENT_TRACE"] == "1",
                                                     bufferGuard: arm.bufferGuard, emergencyBudget: arm.emergencyBudget)
                    #endif
                    let armed = ContinuousClock.now
                    rateTrace = RateTrace(armed: armed)
                    rateTrace?.sample(at: armed, media.sender?.statistics)
                }
                try Data().write(to: directory.appending(component: "armed"), options: .withoutOverwriting)
            }
            rateTrace?.sample(at: .now, media.sender?.statistics)
            #if DAYLIGHT_HOST_METRICS
            if let elapsed = rateTrace?.samples.last?.elapsedMs { quic?.sample(elapsedMs: elapsed) }
            #endif
            if !benchmarking || ContinuousClock.now >= nextReport {
                try report(final: false)
                nextReport = .now + .milliseconds(500)
            }
            let interval = benchmarking ? 8 : (isApproved ? 500 : 50)
            try await Task.sleep(for: .milliseconds(interval))
        }
        if benchmarking {
            try report(final: true)
            let counters = try XCTUnwrap(internet?.benchmarkReport())
            try counters.write(to: directory.appending(component: "network.json"), options: .atomic)
        }
        #if DAYLIGHT_REFERENCE_STREAM
        if field {
            XCTAssertNil(run.sharing())
            host.stop()
            XCTAssertTrue(FileManager.default.fileExists(atPath: fieldOutput.path), "Missing field trace")
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(component: "input").path))
        }
        #endif
        XCTAssertTrue(isApproved, "No client came")
        if let internet {
            XCTAssertTrue(servedInternetLink, "The host did not serve an authenticated Internet link")
            XCTAssertEqual(internet.devices, 2, "Both ends must discover their translated port")
        }
        if let sharing { XCTAssertEqual(sharing.stage, .complete, "Sharing did not complete in both directions") }
    }
}
