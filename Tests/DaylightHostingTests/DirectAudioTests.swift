import AudioToolbox
import CDaylightHost
import CMoonlight
import XCTest
@testable import DaylightHosting

final class DirectAudioTests: XCTestCase {
    private static func big16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset]) << 8 | UInt16(data[data.startIndex + offset + 1])
    }

    private static func big32(_ data: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(data[data.startIndex + offset + $1]) }
    }

    func testOpusIsPaddedToTheParityStrideAndUnpadded() throws {
        let opus = Data((0..<120).map { UInt8($0) })
        let packet = try XCTUnwrap(DirectAudioPacket.data(opus, sequence: 0x1234, timestamp: 0x89ab_cdef))
        XCTAssertEqual(packet.count, DirectAudioPacket.dataLength)
        XCTAssertEqual(Array(packet.prefix(12)), [0x80, 97, 0x12, 0x34, 0x89, 0xab, 0xcd, 0xef, 0, 0, 0, 0])
        XCTAssertEqual(Array(packet.suffix(8)), Array(repeating: 8, count: 8))
        // A slice keeps its indices, as a datagram payload does.
        XCTAssertEqual(DirectAudioPacket.opus(fromPayload: packet.dropFirst(12)), opus)
        let longest = Data(repeating: 3, count: 127)
        let full = try XCTUnwrap(DirectAudioPacket.data(longest, sequence: 0, timestamp: 0))
        XCTAssertEqual(DirectAudioPacket.opus(fromPayload: full.dropFirst(12)), longest)

        XCTAssertNil(DirectAudioPacket.data(Data(), sequence: 0, timestamp: 0))
        XCTAssertNil(DirectAudioPacket.data(Data(count: 128), sequence: 0, timestamp: 0))
        let payload = Data(packet.dropFirst(12))
        var zero = payload
        zero[zero.count - 1] = 0
        var whole = payload
        whole[whole.count - 1] = 128
        var uneven = payload
        uneven[uneven.count - 3] = 7
        for invalid in [zero, whole, uneven, Data(payload.dropLast()), payload + Data([8])] {
            XCTAssertNil(DirectAudioPacket.opus(fromPayload: invalid))
        }
    }

    func testSenderProtectsEveryFourPacketsWithTheExistingParity() throws {
        let sender = try DirectAudioSender()
        let tones = DirectMediaToneSource()
        var packets = [Data]()
        for _ in 0..<12 { packets += try sender.next(from: tones) }
        XCTAssertEqual(tones.frames, 12 * DirectAudioPacket.frames)
        XCTAssertEqual(packets.count, 18)
        for block in 0..<3 {
            let data = packets[(block * 6)..<(block * 6 + 4)], parity = packets[(block * 6 + 4)..<(block * 6 + 6)]
            for (offset, packet) in data.enumerated() {
                let index = block * 4 + offset
                XCTAssertEqual(packet.count, DirectAudioPacket.dataLength)
                XCTAssertEqual(Array(packet.prefix(2)), [0x80, DirectAudioPacket.dataType])
                XCTAssertEqual(Self.big16(packet, 2), UInt16(index))
                XCTAssertEqual(Self.big32(packet, 4), UInt32(index * DirectAudioPacket.duration))
                XCTAssertEqual(DirectAudioPacket.opus(fromPayload: packet.dropFirst(12))?.count, 120)
            }
            var shards = [UInt8](repeating: 0, count: 6 * DirectAudioPacket.stride)
            for (row, packet) in data.enumerated() {
                shards.replaceSubrange((row * 128)..<((row + 1) * 128), with: packet.dropFirst(12))
            }
            XCTAssertTrue(dl_audio_fec_encode(&shards, shards.count))
            for (row, packet) in parity.enumerated() {
                XCTAssertEqual(packet.count, DirectAudioPacket.parityLength)
                XCTAssertEqual(Array(packet.prefix(2)), [0x80, DirectAudioPacket.parityType])
                // Parity reuses the next data sequence numbers. Receivers sort by type.
                XCTAssertEqual(Self.big16(packet, 2), UInt16(block * 4 + 4 + row))
                XCTAssertEqual(Array(packet[packet.startIndex + 12...packet.startIndex + 13]),
                               [UInt8(row), DirectAudioPacket.dataType])
                XCTAssertEqual(Self.big16(packet, 14), UInt16(block * 4))
                XCTAssertEqual(Self.big32(packet, 16), UInt32(block * 20))
                XCTAssertEqual(Data(packet.dropFirst(24)), Data(shards[((4 + row) * 128)..<((5 + row) * 128)]))
            }
        }

        // The client's decoder hears both tones once the encoder's lookahead passes.
        var config = OPUS_MULTISTREAM_CONFIGURATION(sampleRate: 48_000, channelCount: 2, streams: 1,
            coupledStreams: 1, samplesPerFrame: Int32(DirectAudioPacket.frames), mapping: (0, 1, 0, 0, 0, 0, 0, 0))
        let playback = try XCTUnwrap(DLPlaybackCreate(&config))
        defer { DLPlaybackDestroy(playback) }
        for packet in packets where packet[packet.startIndex + 1] == DirectAudioPacket.dataType {
            let opus = try XCTUnwrap(DirectAudioPacket.opus(fromPayload: packet.dropFirst(12)))
            opus.withUnsafeBytes { DLPlaybackDecode(playback, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count)) }
        }
        var samples = [Int16](repeating: 0, count: 480 * 2)
        XCTAssertEqual(DLPlaybackRead(playback, &samples, 480), 480)
        for channel in 0...1 {
            let wanted = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (1 + channel))
            let other = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (2 - channel))
            XCTAssertGreaterThan(wanted, 5000)
            XCTAssertGreaterThan(wanted, 5 * other)
        }
    }

    func testAudioKeepsItsCadenceThroughAKeyframeTrain() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let tap = DirectMediaTapLink(client)
        let source = DirectMediaToneSource(video: try DirectMediaNoiseSource(width: 1280, height: 720))
        let session = try DirectMediaTestSession(.test(start: 10_000, audio: true),
                                                 desktop: HostDesktop { _, _, _, _ in source },
                                                 host: host, client: tap)
        defer { session.stop() }
        try await session.start()
        try await eventually { session.decoder.accepted >= 30 }
        session.stop()
        let sent = session.sender.statistics
        let arrivals = tap.arrivals
        let audio = arrivals.filter { $0.channel == .audio && $0.payload[$0.payload.startIndex + 1] == 97 }
        let parity = arrivals.filter { $0.channel == .audio && $0.payload[$0.payload.startIndex + 1] == 127 }
        let keyframe = arrivals.filter { arrival in
            arrival.channel == .video && arrival.payload.withUnsafeBytes { DirectVideoSender.frame(of: $0) } == 1
        }
        // The first picture leaves as a paced train. Audio keeps its 5 ms cadence inside it.
        let start = try XCTUnwrap(keyframe.first?.time), end = try XCTUnwrap(keyframe.last?.time)
        let train = end - start
        let during = audio.filter { (start...end).contains($0.time) }.count
        print("Direct audio keyframeTrainMS=\(String(format: "%.1f", train / .milliseconds(1))) " +
              "keyframeDatagrams=\(keyframe.count) audioDuringTrain=\(during) audio=\(audio.count) " +
              "parity=\(parity.count)")
        XCTAssertGreaterThan(train, .milliseconds(20))
        XCTAssertGreaterThanOrEqual(during, Int(train / .milliseconds(DirectAudioPacket.duration)) - 2)
        let gaps = zip(audio.dropFirst(), audio).map { $0.time - $1.time }
        XCTAssertLessThanOrEqual(gaps.max() ?? .zero, .milliseconds(20))
        // Every data packet arrives once and in order, with parity for each completed block.
        let sequences = audio.map { Self.big16($0.payload, 2) }
        XCTAssertEqual(sequences, (0..<sequences.count).map { UInt16($0) })
        XCTAssertLessThanOrEqual(abs(parity.count / 2 - audio.count / 4), 1)
        XCTAssertLessThanOrEqual(audio.count, sent.audioPackets)
        XCTAssertGreaterThanOrEqual(audio.count, sent.audioPackets - 8)
        session.assertNoFailures()
    }

    // MARK: Receiving

    private static func opus(_ packet: Data) -> Data {
        DirectAudioPacket.opus(fromPayload: packet.dropFirst(DirectAudioPacket.rtpHeader))!
    }

    func testReceiverRefusesMalformedPacketsAndCountsLateOnes() throws {
        let sender = try DirectAudioSender()
        var packets = [Data]()
        for _ in 0..<12 { packets += try sender.next(from: nil) }
        let data = packets[0], parity = packets[4]
        func changed(_ packet: Data, _ index: Int, _ value: UInt8) -> Data {
            var copy = packet
            copy[index] = value
            return copy
        }
        let receiver = DirectAudioReceiver()
        for invalid in [Data(), Data(data.prefix(11)), changed(data, 0, 0x90), changed(data, 1, 96),
                        Data(data.dropLast()), data + Data([0]), changed(data, data.count - 1, 0),
                        changed(parity, 12, 2), changed(parity, 13, 96), changed(parity, 15, 1),
                        Data(parity.dropLast())] {
            XCTAssertThrowsError(try receiver.receive(invalid, at: 0))
        }
        XCTAssertEqual(receiver.statistics, .init())

        let levels = DirectAudioReceiver.Levels(quantum: 512)
        for packet in packets { try receiver.receive(packet, at: 0) }
        try receiver.receive(packets[1], at: 0)
        XCTAssertEqual(receiver.statistics.packets, 12)
        XCTAssertEqual(receiver.statistics.parity, 6)
        XCTAssertEqual(receiver.statistics.late, 1, "A duplicate is never played twice")
        let played = receiver.service(queued: 0, levels: levels, at: 0)
        let opus = packets.filter { $0[1] == DirectAudioPacket.dataType }.map(Self.opus)
        // The prefill, without the stale start of what was held.
        XCTAssertEqual(played, opus.suffix(levels.prefill).map(DirectAudioReceiver.Output.opus))
        XCTAssertEqual(receiver.statistics.dropped, 12 - levels.prefill)
        try receiver.receive(packets[0], at: 0)
        XCTAssertEqual(receiver.statistics.late, 2, "A packet already skipped is late")
    }

    func testLevelsKeepTheOutputFedBelowWherePlaybackDiscardsAudio() {
        for quantum in [64, 128, 256, 512, 557, 1024] {
            let levels = DirectAudioReceiver.Levels(quantum: quantum)
            // Every read within one 5 ms service interval and 1 ms of slack is covered.
            let reads = Int((6.0 * 48 / Double(quantum)).rounded(.up))
            XCTAssertGreaterThanOrEqual(levels.low, reads * quantum, "quantum \(quantum)")
            // The playback queue discards audio beyond a read plus 1,440 frames.
            XCTAssertLessThan(levels.high + DirectAudioPacket.frames - 1, quantum + 1440, "quantum \(quantum)")
            // Wherever in the output's cycle playback starts, the least
            // buffered settles within the steering band.
            let prefill = levels.prefill * DirectAudioPacket.frames, read = min(quantum, 1024)
            XCTAssertGreaterThanOrEqual(prefill - read - DirectAudioPacket.frames, levels.least, "quantum \(quantum)")
            XCTAssertGreaterThanOrEqual(levels.most, prefill + DirectAudioPacket.frames, "quantum \(quantum)")
            // Without wasting more than a packet on rounding.
            XCTAssertLessThan(prefill - read - DirectAudioPacket.frames, levels.least + DirectAudioPacket.frames)
        }
        // On common outputs, a late packet has about 12 ms after a read before it is concealed.
        for quantum in [256, 512, 557] {
            let levels = DirectAudioReceiver.Levels(quantum: quantum)
            XCTAssertGreaterThanOrEqual(levels.high - quantum - levels.low, 11 * 48, "quantum \(quantum)")
        }
        XCTAssertEqual(DirectAudioReceiver.Levels(quantum: 4096), DirectAudioReceiver.Levels(quantum: 1024))
    }

    /// The host, a path, the receiver and an output that reads a quantum at
    /// a time, in virtual time, with the real encoder, receiver and playback.
    private struct Simulation {
        var seconds = 5.0
        /// Host packets per 5 ms of output time. Above one, the host's clock runs fast.
        var hostRate = 1.0
        var quantum = 512
        /// From this many milliseconds of output time on, the output reads
        /// this many frames at a time instead, as after a change of device.
        var resize: (at: Double, quantum: Int)?
        /// Milliseconds of output time before its first read.
        var firstRead = 0.0
        /// Milliseconds from sending to arrival, by send order and send time.
        var delay: (Int, Double) -> Double = { _, _ in 20 }
        /// Whether the path loses a packet, by send order and send time.
        var lose: (Int, Double) -> Bool = { _, _ in false }
        /// Milliseconds to keep running after the last arrival.
        var tail = 10.0

        struct Result {
            var statistics = DirectAudioReceiver.Statistics()
            var lostData = 0
            /// The send order of every packet the path lost, parity included.
            var lost = [Int]()
            /// The Opus packet of each data packet sent, by sequence number.
            var sent = [Data]()
            /// What the receiver handed the output, in order.
            var outputs = [DirectAudioReceiver.Output]()
            /// When reads ran short after playback first began, in milliseconds.
            var shortReads = [Double]()
            var maximumQueued = 0
            /// The last 1,024 frames of full reads, enough to tell the tones apart.
            var recent = [Int16]()
            var levels = DirectAudioReceiver.Levels(quantum: 512)
        }

        func run() throws -> Result {
            let sender = try DirectAudioSender()
            let tones = DirectMediaToneSource()
            var arrivals = [(time: Double, order: Int, packet: Data)]()
            var result = Result(levels: .init(quantum: quantum))
            var order = 0
            for index in 0..<Int(seconds * 200 * hostRate) {
                let sent = Double(index) * Double(DirectAudioPacket.duration) / hostRate
                for packet in try sender.next(from: tones) {
                    defer { order += 1 }
                    if packet[1] == DirectAudioPacket.dataType {
                        result.sent.append(try XCTUnwrap(
                            DirectAudioPacket.opus(fromPayload: packet.dropFirst(DirectAudioPacket.rtpHeader))))
                    }
                    guard !lose(order, sent) else {
                        if packet[1] == DirectAudioPacket.dataType { result.lostData += 1 }
                        result.lost.append(order)
                        continue
                    }
                    arrivals.append((sent + delay(order, sent), order, packet))
                }
            }
            arrivals.sort { ($0.time, $0.order) < ($1.time, $1.order) }

            let receiver = DirectAudioReceiver()
            let playback = try XCTUnwrap(DirectAudioPlayback())
            let output = RecordingOutput(playback)
            var pcm = [Int16](repeating: 0, count: max(quantum, resize?.quantum ?? 0) * 2)
            var started = false
            let end = (arrivals.last?.time ?? 0) + tail
            var next = 0, tick = 0.0, read = firstRead
            func service(_ now: Double) {
                receiver.play(to: output, at: UInt64(now * 1_000_000))
                result.maximumQueued = max(result.maximumQueued, playback.queuedFrames)
            }
            while true {
                let arrival = next < arrivals.count ? arrivals[next].time : .infinity
                let now = min(arrival, tick, read)
                guard now <= end else { break }
                if now == arrival {
                    try receiver.receive(arrivals[next].packet, at: UInt64(now * 1_000_000))
                    next += 1
                    service(now)
                } else if now == tick {
                    tick += Double(DirectAudioPacket.duration)
                    service(now)
                } else {
                    let frames = resize.map { now >= $0.at ? $0.quantum : quantum } ?? quantum
                    read += Double(frames) / 48
                    let count = pcm.withUnsafeMutableBufferPointer {
                        playback.read(into: UnsafeMutableBufferPointer(rebasing: $0.prefix(frames * 2)))
                    }
                    if count == frames {
                        started = true
                        result.recent = Array((result.recent + pcm.prefix(frames * 2)).suffix(2048))
                    } else if started {
                        result.shortReads.append(now)
                    }
                }
            }
            result.statistics = receiver.statistics
            result.outputs = output.outputs
            return result
        }
    }

    /// Hands what the receiver plays to a playback queue and records it.
    private final class RecordingOutput: DirectAudioOutput {
        let playback: DirectAudioPlayback
        private(set) var outputs = [DirectAudioReceiver.Output]()

        init(_ playback: DirectAudioPlayback) { self.playback = playback }

        var queuedFrames: Int { playback.queuedFrames }
        var quantumFrames: Int { playback.quantumFrames }

        func play(_ opus: Data) {
            outputs.append(.opus(opus))
            playback.play(opus)
        }

        func conceal() {
            outputs.append(.conceal)
            playback.conceal()
        }

        func stop() {}
    }

    private func assertTones(_ samples: [Int16], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(samples.isEmpty, "Nothing played", file: file, line: line)
        guard !samples.isEmpty else { return }
        for channel in 0...1 {
            let wanted = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (1 + channel))
            let other = StereoSignal.magnitude(samples, channel: channel, frequency: 1000 * (2 - channel))
            XCTAssertGreaterThan(wanted, 5000, file: file, line: line)
            XCTAssertGreaterThan(wanted, 5 * other, file: file, line: line)
        }
    }

    func testSteadyPathPlaysEveryPacketWithoutRunningShort() throws {
        // Wherever the output's reads and the arrivals fall against the
        // service timer, steady audio is neither stretched nor skipped.
        for quantum in [64, 256, 480, 512, 557, 1024] {
            for (cycle, offset) in [(0.0, 0.0), (0.13, 2.7), (0.5, 4.9), (0.77, 1.3), (0.99, 3.1)] {
                let firstRead = cycle * Double(quantum) / 48
                let result = try Simulation(quantum: quantum, firstRead: firstRead,
                                            delay: { _, _ in 20 + offset }).run()
                let label = "quantum \(quantum) first read \(firstRead) ms arrivals \(offset) ms"
                XCTAssertEqual(result.shortReads, [], label)
                XCTAssertEqual(result.statistics, .init(packets: 1000, parity: 500, fills: 1), label)
                XCTAssertLessThan(result.maximumQueued, result.levels.high + DirectAudioPacket.frames, label)
                assertTones(result.recent)
            }
        }
    }

    func testAudioContinuesWhenTheOutputStartsReadingLessAtATime() throws {
        // An output that reads less at a time, such as the next device the
        // user picks, makes the playback queue discard whatever lies beyond
        // its read plus 1,440 frames. Unless the receiver sees what remains,
        // it waits for audio the queue no longer holds and the output falls
        // silent. Wherever in the old output's cycle the change comes:
        for phase in [0.0, 0.25, 0.5, 0.75] {
            let at = 2000 + phase * 1024 / 48
            let result = try Simulation(seconds: 4, quantum: 1024, resize: (at: at, quantum: 256)).run()
            let label = "reads fell from 1,024 to 256 frames at \(at) ms"
            XCTAssertEqual(result.shortReads, [], label)
            // Only the playback queue's own discard is lost. The receiver
            // neither conceals, skips nor refills.
            XCTAssertEqual(result.statistics, .init(packets: 800, parity: 400, fills: 1), label)
            assertTones(result.recent)
        }
    }

    func testJitterAndReorderingWithinTheWaitAreAbsorbed() throws {
        var random = SplitMix(seed: 7)
        // Up to 10 ms of jitter puts many packets behind later ones.
        let jitter = (0..<1500).map { _ in random.next() * 10 }
        let result = try Simulation(delay: { order, _ in 20 + jitter[order] }).run()
        XCTAssertEqual(result.shortReads, [])
        XCTAssertEqual(result.statistics.concealed, 0)
        XCTAssertEqual(result.statistics.late, 0)
        XCTAssertEqual(result.statistics.dropped, 0)
        XCTAssertLessThanOrEqual(result.statistics.stretched, 2, "10 ms of jitter needs at most two packets more")
        assertTones(result.recent)
    }

    func testLostPacketsAreRebuiltOrConcealedInTurn() throws {
        var random = SplitMix(seed: 11)
        let losses = (0..<1500).map { _ in random.next() < 0.03 }
        // Losses stay clear of the first and last 100 ms.
        let result = try Simulation(lose: { order, sent in losses[order] && (100..<4900).contains(sent) }).run()
        XCTAssertGreaterThan(result.lostData, 10)
        // Data packet 4j + k is the 6j + k-th sent, and parity i of block j
        // the 6j + 4 + i-th. Parity can rebuild a block that kept four of six.
        let lostInBlock = Dictionary(grouping: result.lost, by: { $0 / 6 }).mapValues(\.count)
        let rebuildable = result.lost.filter { $0 % 6 < 4 && lostInBlock[$0 / 6]! <= 2 }
        // Parity arrives with a block's last data packet, at most 10 ms
        // after any but its first, which a late packet always has.
        let assured = rebuildable.filter { $0 % 6 > 0 }
        XCTAssertGreaterThan(assured.count, 5)
        XCTAssertGreaterThanOrEqual(result.statistics.recovered, assured.count)
        XCTAssertLessThanOrEqual(result.statistics.recovered, rebuildable.count)
        XCTAssertEqual(result.statistics.recovered + result.statistics.concealed, result.lostData)
        XCTAssertEqual(result.statistics.late, 0)
        // A gap still to be concealed counts as buffered, so loss never steers.
        XCTAssertEqual(result.statistics.stretched, 0)
        XCTAssertEqual(result.statistics.dropped, 0)
        XCTAssertEqual(result.shortReads, [])
        assertTones(result.recent)
    }

    func testLostPacketsAreRebuiltFromParityInTheirTurn() throws {
        // Data packet 4j + k is the 6j + k-th sent, and parity i of block j
        // the 6j + 4 + i-th.
        func order(_ block: Int, _ packet: Int) -> Int { 6 * block + packet }
        // One data packet in each of 40 blocks, ten at each position, so
        // parity arrives 15, 10, 5 or 0 ms after the packet would have, at
        // varied points in the output's cycle.
        var lost = Set<Int>((0..<40).map { (n: Int) -> Int in order(20 + 5 * n, n % 4) })
        // Parity cannot rebuild two data packets and a parity packet, or a
        // data packet and both parity packets.
        for block in [230, 235] { lost.formUnion([order(block, 1), order(block, 2), order(block, 4)]) }
        for block in [240, 245] { lost.formUnion([order(block, 3), order(block, 4), order(block, 5)]) }
        let threeLost: [Int] = [230, 235].flatMap { (block: Int) -> [Int] in [4 * block + 1, 4 * block + 2] }
        let parityLost: [Int] = [240, 245].map { (block: Int) -> Int in 4 * block + 3 }
        let unrecoverable = Set<Int>(threeLost + parityLost)
        // The blocks whose first packet was lost: every fourth of the 40.
        let first = Set<Int>((0..<10).map { (n: Int) -> Int in 4 * (20 + 20 * n) })
        let result = try Simulation(seconds: 6, lose: { order, _ in lost.contains(order) }).run()
        XCTAssertEqual(result.lostData, 46)
        XCTAssertEqual(result.statistics.dropped, 0)
        XCTAssertEqual(result.statistics.stretched, 0)
        XCTAssertEqual(result.statistics.late, 0)
        XCTAssertEqual(result.statistics.fills, 1)
        XCTAssertEqual(result.shortReads, [])
        // Nothing was skipped or added, so the output's nth packet is the nth
        // sent. Rebuilt packets are identical to those lost.
        XCTAssertGreaterThan(result.outputs.count, 4 * 245 + 4)
        var recovered = 0
        for (sequence, output) in result.outputs.enumerated() {
            let original = DirectAudioReceiver.Output.opus(result.sent[sequence])
            if unrecoverable.contains(sequence) {
                XCTAssertEqual(output, .conceal, "packet \(sequence)")
            } else if first.contains(sequence) {
                // A block's first packet has parity 15 ms later, which a late
                // packet has only when the output holds enough at the time.
                XCTAssertTrue(output == original || output == .conceal, "packet \(sequence)")
                if output == original { recovered += 1 }
            } else {
                XCTAssertEqual(output, original, "packet \(sequence)")
                if lost.contains(order(sequence / 4, sequence % 4)) { recovered += 1 }
            }
        }
        XCTAssertGreaterThanOrEqual(recovered, 30)
        XCTAssertEqual(result.statistics.recovered, recovered)
        XCTAssertEqual(result.statistics.concealed, 46 - recovered)
        assertTones(result.recent)
    }

    func testStallDrainsTheOutputAndRefillsBeforeResuming() throws {
        // Nothing arrives for 200 ms.
        let result = try Simulation(lose: { _, sent in (2000..<2200).contains(sent) }).run()
        XCTAssertEqual(result.statistics.fills, 2)
        XCTAssertEqual(result.statistics.concealed, DirectAudioReceiver.concealLimit)
        XCTAssertEqual(result.statistics.late, 0)
        XCTAssertFalse(result.shortReads.isEmpty)
        XCTAssertTrue(result.shortReads.allSatisfy { (2020...2280).contains($0) }, "\(result.shortReads)")
        assertTones(result.recent)
    }

    func testDelaySpikeSkipsStaleAudioInsteadOfKeepingTheDelay() throws {
        // Packets sent during 120 ms queue behind a stall and arrive together.
        let result = try Simulation(delay: { _, sent in
            20 + ((2000..<2120).contains(sent) ? 2120 - sent : 0)
        }).run()
        XCTAssertEqual(result.statistics.fills, 2)
        XCTAssertEqual(result.statistics.concealed, DirectAudioReceiver.concealLimit)
        XCTAssertEqual(result.statistics.late, DirectAudioReceiver.concealLimit,
                       "Concealed packets that arrive later are not played")
        XCTAssertGreaterThan(result.statistics.dropped, 10)
        XCTAssertTrue(result.shortReads.allSatisfy { (2020...2180).contains($0) }, "\(result.shortReads)")
        XCTAssertLessThan(result.maximumQueued, result.levels.high + DirectAudioPacket.frames)
        assertTones(result.recent)
    }

    func testClockDriftIsAbsorbedAPacketAtATime() throws {
        // A host clock 0.2% slow leaves the output 5 ms short every 2.5 s.
        let slow = try Simulation(seconds: 20, hostRate: 0.998).run()
        XCTAssertEqual(slow.shortReads, [])
        XCTAssertEqual(slow.statistics.concealed, 0)
        XCTAssertEqual(slow.statistics.dropped, 0)
        XCTAssertTrue((3...9).contains(slow.statistics.stretched), "\(slow.statistics)")
        // A stretch waits until the output has room for it.
        XCTAssertLessThan(slow.maximumQueued, slow.levels.high + DirectAudioPacket.frames)
        // A host clock 0.2% fast fills it as quickly.
        let fast = try Simulation(seconds: 20, hostRate: 1.002).run()
        XCTAssertEqual(fast.shortReads, [])
        XCTAssertEqual(fast.statistics.concealed, 0)
        XCTAssertEqual(fast.statistics.stretched, 0)
        XCTAssertTrue((3...9).contains(fast.statistics.dropped), "\(fast.statistics)")
        XCTAssertLessThan(fast.maximumQueued, fast.levels.high + DirectAudioPacket.frames)
    }

    // MARK: Playing

    func testPlaybackCountsWhatTheRenderCallbackTakes() throws {
        let playback = try XCTUnwrap(DirectAudioPlayback())
        XCTAssertEqual(playback.queuedFrames, 0)
        XCTAssertEqual(playback.quantumFrames, 0, "Unknown until the first read")
        var pcm = [Int16](repeating: 7, count: 600 * 2)
        var flags = AudioUnitRenderActionFlags()
        var time = AudioTimeStamp()
        func render(_ frames: UInt32, capacity: Int? = nil) -> OSStatus {
            pcm.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(capacity ?? raw.count), mData: raw.baseAddress))
                return renderDirectAudio(playback.context, &flags, &time, 0, frames, &list)
            }
        }
        // Silence until the playback queue holds its preroll.
        XCTAssertEqual(render(512), noErr)
        XCTAssertTrue(flags.contains(.unitRenderAction_OutputIsSilence))
        XCTAssertTrue(pcm.prefix(1024).allSatisfy { $0 == 0 })
        XCTAssertEqual(playback.quantumFrames, 512)

        let sender = try DirectAudioSender()
        let tones = DirectMediaToneSource()
        for _ in 0..<8 {
            for packet in try sender.next(from: tones) where packet[1] == DirectAudioPacket.dataType {
                playback.play(Self.opus(packet))
            }
        }
        XCTAssertEqual(playback.queuedFrames, 8 * DirectAudioPacket.frames)
        flags = []
        XCTAssertEqual(render(480), noErr)
        XCTAssertFalse(flags.contains(.unitRenderAction_OutputIsSilence))
        XCTAssertEqual(playback.queuedFrames, 8 * DirectAudioPacket.frames - 480)
        XCTAssertEqual(playback.quantumFrames, 480)
        playback.conceal()
        XCTAssertEqual(playback.queuedFrames, 9 * DirectAudioPacket.frames - 480)

        // A buffer smaller than the request is refused and nothing is taken.
        XCTAssertEqual(render(512, capacity: 512 * 4 - 1), kAudio_ParamError)
        XCTAssertEqual(playback.queuedFrames, 9 * DirectAudioPacket.frames - 480)
        XCTAssertEqual(render(600), noErr)
        XCTAssertEqual(playback.queuedFrames, 9 * DirectAudioPacket.frames - 1080)
    }

    func testPlaybackCountsNoAudioTheQueueRefusesOrDiscards() throws {
        let playback = try XCTUnwrap(DirectAudioPlayback())
        // The queue holds 4,096 frames and refuses a packet that would overflow it.
        for _ in 0..<18 { playback.conceal() }
        XCTAssertEqual(playback.queuedFrames, 17 * DirectAudioPacket.frames)
        // A read that finds more than itself plus 1,440 frames keeps only
        // the newest 480 beyond what it takes.
        var pcm = [Int16](repeating: 0, count: 256 * 2)
        XCTAssertEqual(pcm.withUnsafeMutableBufferPointer { playback.read(into: $0) }, 256)
        XCTAssertEqual(playback.queuedFrames, 480)
        XCTAssertEqual(playback.quantumFrames, 256)
    }

    func testPlaybackWaitsForTheOutputsFirstRead() throws {
        let sender = try DirectAudioSender()
        let receiver = DirectAudioReceiver()
        let playback = try XCTUnwrap(DirectAudioPlayback())
        for _ in 0..<12 {
            for packet in try sender.next(from: nil) { try receiver.receive(packet, at: 0) }
        }
        // How much the output takes at a time decides how much to hand it.
        receiver.play(to: playback, at: 0)
        XCTAssertEqual(playback.queuedFrames, 0)
        XCTAssertEqual(receiver.statistics.fills, 0)

        var pcm = [Int16](repeating: 0, count: 256 * 2)
        XCTAssertEqual(pcm.withUnsafeMutableBufferPointer { playback.read(into: $0) }, 0)
        receiver.play(to: playback, at: 0)
        let levels = DirectAudioReceiver.Levels(quantum: 256)
        XCTAssertEqual(receiver.statistics.fills, 1)
        XCTAssertEqual(receiver.statistics.dropped, 12 - levels.prefill)
        // The output gets up to its high level and the rest of the prefill waits.
        XCTAssertGreaterThanOrEqual(playback.queuedFrames, levels.high)
        XCTAssertLessThan(playback.queuedFrames, levels.high + DirectAudioPacket.frames)
    }

    func testSessionPlaysAudioThroughAnImpairedPath() async throws {
        let impaired = DirectMediaTestLink.Path(loss: 0.02, reorder: 0.02, delay: .milliseconds(15))
        let (host, client) = DirectMediaTestLink.pair(toClient: impaired)
        let (factory, opened) = DirectAudioTestDevice.factory()
        let source = DirectMediaToneSource(video: try DirectMediaNoiseSource(width: 640, height: 360))
        let session = try DirectMediaTestSession(.test(width: 640, height: 360, start: 2_000, audio: true),
                                                 desktop: HostDesktop { _, _, _, _ in source },
                                                 host: host, client: client, audio: factory)
        defer { session.stop() }
        try await session.start()
        try await Task.sleep(for: .seconds(2))
        session.stop()
        let device = try XCTUnwrap(opened.withLock { $0 })
        let counts = device.counts, received = session.receiver.statistics
        print("Direct audio session played=\(counts.played) concealed=\(counts.concealed) " +
              "recovered=\(received.recoveredAudio) " +
              "stretched=\(received.stretchedAudio) reads=\(counts.reads) shortReads=\(counts.shortReads) " +
              "late=\(received.lateAudio) " +
              "dropped=\(received.droppedAudio) fills=\(received.audioFills) " +
              "pathDropped=\(host.counters.dropped)")
        XCTAssertGreaterThan(received.audioPackets, 300)
        // Every packet accepted or rebuilt was played, skipped or still held at the end.
        XCTAssertTrue((0...16).contains(received.audioPackets + received.recoveredAudio - counts.played
                                            - received.droppedAudio), "\(received)")
        XCTAssertGreaterThan(received.concealedAudio + received.recoveredAudio, 0,
                             "Two percent of packets were lost")
        XCTAssertEqual(counts.concealed, received.concealedAudio + received.stretchedAudio)
        XCTAssertEqual(received.audioFills, 1)
        XCTAssertEqual(counts.shortReads, 0)
        assertTones(device.lastRead)
        session.assertNoFailures()
    }

    func testAudioALaunchDidNotAllowIsInvalid() async throws {
        let (host, client) = DirectMediaTestLink.pair()
        let decoder = DirectMediaTestDecoder()
        let toHost = DirectMediaTestControl(), failures = DirectMediaTestFailures()
        let sender = try DirectMediaSender(configuration: .test(audio: true), desktop: .synthetic, link: host,
                                           sendControl: { _ in }, failed: failures.record)
        let receiver = try DirectMediaReceiver(configuration: .test(audio: false), link: client,
                                               video: decoder.submit, sendControl: toHost.send,
                                               failed: failures.record)
        toHost.connect { sender.receiveControl($0) }
        defer {
            sender.stop()
            receiver.stop()
        }
        receiver.start()
        try await sender.start()
        try await eventually { receiver.statistics.invalid >= 20 && decoder.accepted > 0 }
        XCTAssertEqual(receiver.statistics.audioPackets, 0)
        XCTAssertGreaterThan(decoder.accepted, 0, "Video still plays")
        XCTAssertTrue(failures.errors.isEmpty)
    }
}
