import CoreMedia
import CoreVideo
import Foundation
import Network
import os
import XCTest
@testable import DaylightDesktop
@testable import DaylightHosting

/// Two in-memory datagram endpoints joined by a simulated path in each
/// direction. A seeded generator makes loss, bursts, reordering and
/// duplication repeatable. An optional bottleneck queues datagrams at a
/// fixed rate and drops arrivals beyond its queue limit.
final class DirectMediaTestLink: DirectDatagramLink, @unchecked Sendable {
    struct Path {
        var loss = 0.0
        /// Chance that a datagram starts a run of consecutive losses.
        var burst = 0.0
        var burstLength = 2...4
        /// Chance that a datagram is held back behind up to three later ones.
        var reorder = 0.0
        var duplicate = 0.0
        /// Drop a datagram when this returns true, before any random choice.
        var drop: (@Sendable (DirectMediaDatagram) -> Bool)?
        var bottleneckKbps: Int?
        var queueLimit = Duration.milliseconds(60)
        var delay = Duration.zero
        var seed: UInt64 = 0x5eed
    }

    struct Counters: Equatable {
        /// Datagrams handed to sendDatagram, counted before any impairment.
        var submitted = 0
        var sent = 0
        var dropped = 0
        var delivered = 0
        var duplicated = 0
        var reordered = 0
    }

    let maximumDatagramLength = DirectTransport.maximumDatagramSize
    private let network = DispatchQueue(label: "test.direct.link.path")
    private let callbacks = DispatchQueue(label: "test.direct.link.callbacks")
    private let state = OSAllocatedUnfairLock(initialState: State())
    private weak var peer: DirectMediaTestLink?

    private struct State {
        var path = Path()
        var random = SplitMix(seed: 0)
        var burstRemaining = 0
        var held = [(countdown: Int, data: Data)]()
        var departure: ContinuousClock.Instant?
        var inbox = [Data]()
        var waiting: (@Sendable (Data?, NWError?) -> Void)?
        var closed = false
        var counters = Counters()
    }

    static func pair(toClient: Path = Path(), toHost: Path = Path()) -> (host: DirectMediaTestLink,
                                                                         client: DirectMediaTestLink) {
        let host = DirectMediaTestLink(path: toClient), client = DirectMediaTestLink(path: toHost)
        host.peer = client
        client.peer = host
        return (host, client)
    }

    private init(path: Path) {
        state.withLock {
            $0.path = path
            $0.random = SplitMix(seed: path.seed)
        }
    }

    var counters: Counters { state.withLock { $0.counters } }

    /// Change the outbound path while traffic flows.
    func update(_ change: @escaping @Sendable (inout Path) -> Void) {
        state.withLock { change(&$0.path) }
    }

    func close() {
        let waiting = state.withLock { state -> (@Sendable (Data?, NWError?) -> Void)? in
            state.closed = true
            defer { state.waiting = nil }
            return state.waiting
        }
        if let waiting { callbacks.async { waiting(nil, .posix(.ECANCELED)) } }
    }

    func sendDatagram(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void) {
        guard (1...maximumDatagramLength).contains(data.count) else {
            return callbacks.async { completion(.posix(.EMSGSIZE)) }
        }
        let closed = state.withLock { state -> Bool in
            state.counters.submitted += 1
            return state.closed
        }
        guard !closed else { return callbacks.async { completion(.posix(.ECANCELED)) } }
        network.async { [self] in route(data) }
        callbacks.async { completion(nil) }
    }

    func receiveDatagram(_ completion: @escaping @Sendable (Data?, NWError?) -> Void) {
        let ready = state.withLock { state -> Result<Data, NWError>? in
            if state.closed { return .failure(.posix(.ECANCELED)) }
            guard state.inbox.isEmpty else { return .success(state.inbox.removeFirst()) }
            precondition(state.waiting == nil, "Only one receive may be outstanding")
            state.waiting = completion
            return nil
        }
        switch ready {
        case .success(let data): callbacks.async { completion(data, nil) }
        case .failure(let error): callbacks.async { completion(nil, error) }
        case nil: break
        }
    }

    private func accept(_ data: Data) {
        let waiting = state.withLock { state -> (@Sendable (Data?, NWError?) -> Void)? in
            guard !state.closed else { return nil }
            state.counters.delivered += 1
            guard let waiting = state.waiting else {
                state.inbox.append(data)
                return nil
            }
            state.waiting = nil
            return waiting
        }
        if let waiting { callbacks.async { waiting(data, nil) } }
    }

    /// Runs on the path queue in transmission order.
    private func route(_ data: Data) {
        let parsed = try? DirectMediaDatagram(data)
        let (outgoing, departure, delay) = state.withLock { state -> ([Data], ContinuousClock.Instant?, Duration) in
            state.counters.sent += 1
            var outgoing = [Data]()
            // Release held datagrams whose turn has come, behind this one.
            state.held = state.held.map { ($0.countdown - 1, $0.data) }
            let path = state.path
            var dropped = false
            if let parsed, path.drop?(parsed) == true {
                dropped = true
            } else if state.burstRemaining > 0 {
                state.burstRemaining -= 1
                dropped = true
            } else if state.random.next() < path.burst {
                state.burstRemaining = Int(state.random.next() * Double(path.burstLength.count)) +
                    path.burstLength.lowerBound - 1
                dropped = true
            } else if state.random.next() < path.loss {
                dropped = true
            }
            if dropped {
                state.counters.dropped += 1
            } else if state.random.next() < path.reorder {
                state.counters.reordered += 1
                state.held.append((Int(state.random.next() * 3) + 1, data))
            } else {
                outgoing.append(data)
                if state.random.next() < path.duplicate {
                    state.counters.duplicated += 1
                    outgoing.append(data)
                }
            }
            outgoing += state.held.filter { $0.countdown <= 0 }.map(\.data)
            state.held.removeAll { $0.countdown <= 0 }
            guard let kbps = path.bottleneckKbps, !outgoing.isEmpty else { return (outgoing, nil, path.delay) }
            // Serialise through the bottleneck. Tail-drop beyond the queue limit.
            let now = ContinuousClock.now
            var next = max(now, state.departure ?? now)
            var admitted = [Data]()
            for packet in outgoing {
                if next - now > path.queueLimit {
                    state.counters.dropped += 1
                    continue
                }
                next += .nanoseconds(Int64(packet.count) * 8_000_000 / Int64(kbps))
                admitted.append(packet)
            }
            state.departure = next
            return (admitted, next, path.delay)
        }
        guard !outgoing.isEmpty, let peer else { return }
        let arrival = (departure ?? .now) + delay
        if arrival <= .now {
            for packet in outgoing { peer.accept(packet) }
        } else {
            let wait = ContinuousClock.now.duration(to: arrival)
            let nanoseconds = Int(wait.components.seconds) * 1_000_000_000 +
                Int(wait.components.attoseconds / 1_000_000_000)
            network.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) {
                for packet in outgoing { peer.accept(packet) }
            }
        }
    }
}

/// A small deterministic generator for repeatable impairments.
struct SplitMix {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func bits() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// A uniform value in 0..<1.
    mutating func next() -> Double { Double(bits() >> 11) / Double(1 << 53) }
}

/// Cycles through a few frames of faint grey noise, so no picture predicts
/// the next and the encoder spends its whole bitrate, as a busy desktop can.
/// Sixteen grey levels leave the rate control room to meet its target, where
/// full-range noise would not compress at all. Nothing is drawn per frame.
final class DirectMediaNoiseSource: HostMediaSource, @unchecked Sendable {
    private let frames: [CVPixelBuffer]
    private let next = OSAllocatedUnfairLock(initialState: 0)

    init(width: Int, height: Int, count: Int = 4) throws {
        var random = SplitMix(seed: 0x6e6f_6973_65)
        frames = try (0..<count).map { _ in
            let pixels = try HostVideoEncoder.testPattern(width: width, height: height)
            guard CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else {
                throw HostVideoEncoder.Failure.invalidFrame
            }
            defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
            guard let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else {
                throw HostVideoEncoder.Failure.invalidFrame
            }
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) * height
            let words = luma.bindMemory(to: UInt64.self, capacity: bytes / 8)
            // Luma from 112 to 127 in every byte. Chroma stays neutral.
            for index in 0..<(bytes / 8) { words[index] = random.bits() & 0x0f0f_0f0f_0f0f_0f0f | 0x7070_7070_7070_7070 }
            return pixels
        }
    }

    func start() async throws {}
    var hasVideo: Bool { true }

    func latestVideo() -> CVPixelBuffer? {
        frames[next.withLock { index in
            defer { index = (index + 1) % frames.count }
            return index
        }]
    }

    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { buffer.update(repeating: 0) }
    func stop() {}
}

/// Records what the client hands to its decoder and decodes it in hardware.
final class DirectMediaTestDecoder: @unchecked Sendable {
    struct Offer {
        let bytes: Data
        let accepted: Bool
    }

    let decoder = VideoDecoder()
    private let record: Bool
    private let state = OSAllocatedUnfairLock(initialState: (offers: [Offer](), accepted: 0, refused: 0))
    /// Refuse this many upcoming pictures, as a decoder that lost its state would.
    let refuseNext = OSAllocatedUnfairLock(initialState: 0)

    /// Long measurements keep counts only, not every picture.
    init(record: Bool = true) { self.record = record }

    var accepted: Int { state.withLock { $0.accepted } }
    var refused: Int { state.withLock { $0.refused } }
    var offered: Int { state.withLock { $0.accepted + $0.refused } }
    /// Every picture offered, in order, when recording.
    var offers: [Offer] { state.withLock { $0.offers } }

    var submit: @Sendable (Data, CMVideoCodecType) -> Bool {
        { [self] data, codec in
            let refuse = refuseNext.withLock { count in
                defer { count = max(0, count - 1) }
                return count > 0
            }
            let ok = !refuse && decoder.submit(data, codec: codec)
            state.withLock {
                if record { $0.offers.append(Offer(bytes: data, accepted: ok)) }
                if ok { $0.accepted += 1 } else { $0.refused += 1 }
            }
            return ok
        }
    }

    deinit { decoder.shutdown() }

    /// Whether an Annex B picture contains a random access slice. Parameter
    /// sets and the first slice lead each picture, and payloads never
    /// contain a start code, so scanning the opening bytes suffices.
    static func isKeyframe(_ picture: Data, codec: HostVideoCodec) -> Bool {
        let bytes = [UInt8](picture.prefix(1024))
        var index = 0
        while index + 3 < bytes.count {
            guard bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 else {
                index += 1
                continue
            }
            let header = bytes[index + 3]
            if codec == .h264 ? header & 31 == 5 : (19...21).contains(header >> 1 & 63) { return true }
            index += 3
        }
        return false
    }
}

/// One steady tone on each side, beside another source's video. Unless told
/// otherwise they are 1 kHz on the left and 2 kHz on the right, which complete
/// whole cycles every 5 ms.
final class DirectMediaToneSource: HostMediaSource, @unchecked Sendable {
    private let video: HostMediaSource?
    /// The tone on each side, in hertz.
    private let left, right: Int
    private let drained = OSAllocatedUnfairLock(initialState: 0)

    init(video: HostMediaSource? = nil, left: Int = 1_000, right: Int = 2_000) {
        self.video = video
        self.left = left
        self.right = right
    }

    /// Interleaved sample pairs handed to the encoder so far.
    var frames: Int { drained.withLock { $0 } }

    func start() async throws { try await video?.start() }
    var hasVideo: Bool { video?.hasVideo ?? false }
    func latestVideo() -> CVPixelBuffer? { video?.latestVideo() }

    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) {
        let frames = buffer.count / 2
        let start = drained.withLock { drained in
            defer { drained += frames }
            return drained
        }
        for i in 0..<frames {
            // Whole cycles of any whole frequency fit in a second.
            let second = Double((start + i) % 48_000) / 48_000
            buffer[2 * i] = Float(0.5 * sin(2 * .pi * Double(left) * second))
            buffer[2 * i + 1] = Float(0.5 * sin(2 * .pi * Double(right) * second))
        }
    }

    func stop() { video?.stop() }
}

/// Forwards to another link and records when each media datagram is
/// handed to it and when each arrives.
final class DirectMediaTapLink: DirectDatagramLink, @unchecked Sendable {
    struct Arrival {
        let time: ContinuousClock.Instant
        let channel: DirectMediaDatagram.Channel
        let payload: Data
    }

    private let base: any DirectDatagramLink
    private let state = OSAllocatedUnfairLock(initialState: [Arrival]())
    private let sent = OSAllocatedUnfairLock(initialState: [Arrival]())

    init(_ base: any DirectDatagramLink) { self.base = base }

    var arrivals: [Arrival] { state.withLock { $0 } }
    var handed: [Arrival] { sent.withLock { $0 } }
    var maximumDatagramLength: Int { base.maximumDatagramLength }

    func sendDatagram(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void) {
        if let datagram = try? DirectMediaDatagram(data) {
            let handed = Arrival(time: .now, channel: datagram.channel, payload: Data(datagram.payload))
            sent.withLock { $0.append(handed) }
        }
        base.sendDatagram(data, completion: completion)
    }

    func receiveDatagram(_ completion: @escaping @Sendable (Data?, NWError?) -> Void) {
        base.receiveDatagram { [state] data, error in
            if let data, let datagram = try? DirectMediaDatagram(data) {
                let arrival = Arrival(time: .now, channel: datagram.channel, payload: Data(datagram.payload))
                state.withLock { $0.append(arrival) }
            }
            completion(data, error)
        }
    }
}

/// An output device simulated in real time: a reader takes a quantum of
/// frames from a real playback queue every quantum interval, as a render
/// callback would, and records reads that ran short once playback began.
final class DirectAudioTestDevice: DirectAudioOutput, @unchecked Sendable {
    struct Counts: Equatable {
        var played = 0
        var concealed = 0
        var reads = 0
        /// Reads that found less audio than requested after the first full read.
        var shortReads = 0
        var audioFrames = 0
    }

    let quantum: Int
    private let playback: DirectAudioPlayback
    private let reader = DispatchQueue(label: "test.direct.audio.device", qos: .userInteractive)
    private let timer: DispatchSourceTimer
    private let state = OSAllocatedUnfairLock(initialState: (counts: Counts(), started: false, last: [Int16]()))

    /// The factory a receiver opens, and the device it opened.
    static func factory(quantum: Int = 512) -> (DirectAudioOutputFactory, OSAllocatedUnfairLock<DirectAudioTestDevice?>) {
        let opened = OSAllocatedUnfairLock<DirectAudioTestDevice?>(initialState: nil)
        let factory: DirectAudioOutputFactory = {
            let device = DirectAudioTestDevice(quantum: quantum)
            opened.withLock { $0 = device }
            return device
        }
        return (factory, opened)
    }

    init?(quantum: Int = 512) {
        guard let playback = DirectAudioPlayback() else { return nil }
        self.quantum = quantum
        self.playback = playback
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: reader)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(quantum * 1_000_000_000 / 48_000),
                       leeway: .microseconds(100))
        timer.setEventHandler { [playback, state] in
            var pcm = [Int16](repeating: 0, count: quantum * 2)
            let count = pcm.withUnsafeMutableBufferPointer { playback.read(into: $0) }
            let samples = pcm
            state.withLock { state in
                state.counts.reads += 1
                state.counts.audioFrames += count
                if count == quantum {
                    state.started = true
                    state.last = samples
                } else if state.started {
                    state.counts.shortReads += 1
                }
            }
        }
        timer.resume()
    }

    var counts: Counts { state.withLock { $0.counts } }
    /// The newest full read, interleaved.
    var lastRead: [Int16] { state.withLock { $0.last } }

    var queuedFrames: Int { playback.queuedFrames }
    var quantumFrames: Int { playback.quantumFrames }

    func play(_ opus: Data) {
        playback.play(opus)
        state.withLock { $0.counts.played += 1 }
    }

    func conceal() {
        playback.conceal()
        state.withLock { $0.counts.concealed += 1 }
    }

    func stop() {
        timer.cancel()
        reader.sync {}
    }

    deinit { stop() }
}

/// Runs at once but offers no picture until the test opens it, as a
/// display that has not drawn yet.
final class DirectMediaGatedSource: HostMediaSource, @unchecked Sendable {
    private let base: HostMediaSource
    private let opened = OSAllocatedUnfairLock(initialState: false)

    init(_ base: HostMediaSource) { self.base = base }

    func open() { opened.withLock { $0 = true } }

    func start() async throws { try await base.start() }
    var hasVideo: Bool { opened.withLock { $0 } && base.hasVideo }
    func latestVideo() -> CVPixelBuffer? { opened.withLock { $0 } ? base.latestVideo() : nil }
    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { base.drainStereo(into: buffer) }
    func stop() { base.stop() }
}

/// A desktop source whose start waits until the sender stops it.
final class DirectMediaStalledSource: HostMediaSource, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(
        initialState: (starts: 0, stops: 0, waiting: CheckedContinuation<Void, Error>?.none))

    var starts: Int { state.withLock { $0.starts } }
    var stops: Int { state.withLock { $0.stops } }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let stopped = state.withLock { state -> Bool in
                state.starts += 1
                guard state.stops == 0 else { return true }
                state.waiting = continuation
                return false
            }
            if stopped { continuation.resume(throwing: CancellationError()) }
        }
    }

    var hasVideo: Bool { false }
    func latestVideo() -> CVPixelBuffer? { nil }
    func drainStereo(into buffer: UnsafeMutableBufferPointer<Float>) { buffer.update(repeating: 0) }

    func stop() {
        let waiting = state.withLock { state -> CheckedContinuation<Void, Error>? in
            state.stops += 1
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume(throwing: CancellationError())
    }
}

/// One host and one client joined by the given datagram links. Media
/// control goes straight to the other endpoint, as the control stream will
/// carry it in a session.
final class DirectMediaTestSession {
    let sender: DirectMediaSender
    let receiver: DirectMediaReceiver
    let decoder: DirectMediaTestDecoder
    let toHost: DirectMediaTestControl
    let toClient: DirectMediaTestControl
    let hostFailures: DirectMediaTestFailures
    let clientFailures: DirectMediaTestFailures

    typealias Control = @Sendable (Data) -> Void
    typealias Failure = @Sendable (Error) -> Void

    convenience init(_ configuration: DirectMediaConfiguration, desktop: HostDesktop = .synthetic,
                     host: any DirectDatagramLink, client: any DirectDatagramLink,
                     decoder: DirectMediaTestDecoder = DirectMediaTestDecoder(),
                     audio: DirectAudioOutputFactory? = nil) throws {
        try self.init(decoder: decoder) { sendControl, failed in
            try DirectMediaSender(configuration: configuration, desktop: desktop, link: host,
                                  sendControl: sendControl, failed: failed)
        } receiver: { video, sendControl, failed in
            try DirectMediaReceiver(configuration: configuration, link: client, video: video, audio: audio,
                                    sendControl: sendControl, failed: failed)
        }
    }

    /// Through the factories the direct host and client sessions use. Keep
    /// audio off here: the client's factory plays on the real output device.
    convenience init(_ configuration: DirectMediaConfiguration, desktop: HostDesktop = .synthetic,
                     host: DirectTransport, client: DirectTransport,
                     decoder: DirectMediaTestDecoder = DirectMediaTestDecoder()) throws {
        try self.init(decoder: decoder) { sendControl, failed in
            try XCTUnwrap(DirectMediaSender.make(configuration, desktop, host, false, sendControl, failed)
                as? DirectMediaSender)
        } receiver: { video, sendControl, failed in
            try XCTUnwrap(DirectMediaReceiver.make(configuration, client, video, sendControl, failed)
                as? DirectMediaReceiver)
        }
    }

    private init(decoder: DirectMediaTestDecoder,
                 sender makeSender: (@escaping Control, @escaping Failure) throws -> DirectMediaSender,
                 receiver makeReceiver: (@escaping DirectMediaDelivery.Decode, @escaping Control,
                                         @escaping Failure) throws -> DirectMediaReceiver) throws {
        let toHost = DirectMediaTestControl(), toClient = DirectMediaTestControl()
        let hostFailures = DirectMediaTestFailures(), clientFailures = DirectMediaTestFailures()
        let sender = try makeSender(toClient.send, hostFailures.record)
        let receiver = try makeReceiver(decoder.submit, toHost.send, clientFailures.record)
        toHost.connect { [weak sender] in sender?.receiveControl($0) }
        toClient.connect { [weak receiver] in receiver?.receiveControl($0) }
        self.sender = sender
        self.receiver = receiver
        self.decoder = decoder
        self.toHost = toHost
        self.toClient = toClient
        self.hostFailures = hostFailures
        self.clientFailures = clientFailures
    }

    func start() async throws {
        receiver.start()
        try await sender.start()
    }

    func stop() {
        sender.stop()
        receiver.stop()
    }

    func assertNoFailures(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(hostFailures.errors.isEmpty, "Host failed: \(hostFailures.errors)", file: file, line: line)
        XCTAssertTrue(clientFailures.errors.isEmpty, "Client failed: \(clientFailures.errors)",
                      file: file, line: line)
    }
}

/// Collects one endpoint's media control messages for the other endpoint.
final class DirectMediaTestControl: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [DirectMediaControl]())
    private let deliver = OSAllocatedUnfairLock<(@Sendable (Data) -> Void)?>(initialState: nil)

    var messages: [DirectMediaControl] { state.withLock { $0 } }

    var keyframeRequests: [DirectMediaControl] {
        messages.filter { if case .keyframeRequest = $0 { true } else { false } }
    }

    var reports: [DirectReceiverReport] {
        messages.compactMap { if case .report(let report) = $0 { report } else { nil } }
    }

    var bitrates: [Int] {
        messages.compactMap { if case .bitrate(let kbps) = $0 { kbps } else { nil } }
    }

    func connect(_ deliver: @escaping @Sendable (Data) -> Void) {
        self.deliver.withLock { $0 = deliver }
    }

    var send: @Sendable (Data) -> Void {
        { [self] data in
            XCTAssertLessThanOrEqual(data.count, DirectControlFrame.maximumMedia)
            if let message = DirectMediaControl(wire: data) { state.withLock { $0.append(message) } }
            deliver.withLock { $0 }?(data)
        }
    }
}

/// A synthetic host for one receiver, without capture or an encoder: H.264
/// pictures through the real packetizer and audio from the real audio
/// sender, each datagram stamped with the next sequence number as the pacer
/// would stamp it. Sends may come from several threads and keep one order.
final class DirectMediaTestFeed: @unchecked Sendable {
    /// Parameter sets and the start of an IDR slice.
    static let keyframe = Data([0, 0, 0, 1, 0x67, 0, 0, 0, 1, 0x68, 0, 0, 0, 1, 0x65])
    static let delta = Data([0, 0, 0, 1, 0x41, 0x9a])

    private let link: any DirectDatagramLink
    private let lock = NSLock()
    private let video: DirectVideoSender
    private let audio: DirectAudioSender
    private var sequence: UInt32 = 0
    private var ticks: UInt32 = 0
    private var timers = [DispatchSourceTimer]()
    private let timerQueue = DispatchQueue(label: "test.direct.feed")

    init(_ link: any DirectDatagramLink) throws {
        self.link = link
        video = try DirectVideoSender(codec: .h264)
        audio = try DirectAudioSender()
    }

    /// Send every datagram of one picture and return its frame number.
    @discardableResult
    func picture(keyframe: Bool, bytes: Int = 2_000) throws -> UInt32 {
        try lock.withLock {
            let prefix = keyframe ? Self.keyframe : Self.delta
            let packets = try video.packets(prefix + Data(repeating: 0x5a, count: max(0, bytes - prefix.count)),
                                            keyframe: keyframe, ticks: ticks)
            ticks &+= 1500
            for packet in packets { send(.video, packet) }
            return try XCTUnwrap(packets.first?.withUnsafeBytes { DirectVideoSender.frame(of: $0) })
        }
    }

    /// Send one 5 ms audio packet, then its block's parity after every fourth.
    func audioPacket() throws {
        try lock.withLock {
            for packet in try audio.next(from: nil) { send(.audio, packet) }
        }
    }

    /// Call `body` every `interval` until `stop`, as a host's clock would.
    func every(_ interval: DispatchTimeInterval, _ body: @escaping @Sendable (DirectMediaTestFeed) throws -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            do { try body(self) } catch { XCTFail("The feed could not send: \(error)") }
        }
        lock.withLock { timers.append(timer) }
        timer.resume()
    }

    /// Cancel every timer. Nothing is sent after this returns.
    func stop() {
        let stopping = lock.withLock { () -> [DispatchSourceTimer] in
            defer { timers.removeAll() }
            return timers
        }
        for timer in stopping { timer.cancel() }
        timerQueue.sync {}
    }

    deinit {
        for timer in timers { timer.cancel() }
    }

    private func send(_ channel: DirectMediaDatagram.Channel, _ payload: Data) {
        var datagram = DirectMediaDatagram.unsent(channel, payload)
        DirectMediaDatagram.stamp(&datagram, sequence: sequence, sent: 0)
        sequence &+= 1
        link.sendDatagram(datagram) { _ in }
    }
}

/// Records failures without retaining either endpoint.
final class DirectMediaTestFailures: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [Error]())
    var errors: [Error] { state.withLock { $0 } }
    var record: @Sendable (Error) -> Void { { [self] error in state.withLock { $0.append(error) } } }
}

extension DirectMediaConfiguration {
    static func test(width: Int = 1280, height: Int = 720, fps: Int = 60, codec: HostVideoCodec = .h264,
                     start: Int = 10_000, maximum: Int? = nil, audio: Bool = false) -> Self {
        DirectMediaConfiguration(width: width, height: height, fps: fps, codec: codec, startBitrateKbps: start,
                                 maximumBitrateKbps: maximum ?? start, audio: audio)!
    }
}

/// Poll a condition without blocking the caller's executor.
func eventually(timeout: Duration = .seconds(5), _ message: String = "Condition not met",
                file: StaticString = #filePath, line: UInt = #line,
                _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            XCTFail(message, file: file, line: line)
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}
