import CDaylightHost
import Foundation

/// Turns one direct desktop's audio packets into a steady stream for an
/// output that plays 48 kHz stereo and takes a quantum of frames per read.
///
/// Packets go back in order into the output's queue, which is kept below
/// the level where the playback queue would discard audio. The rest wait
/// here. A missing packet is awaited until it is evidently late and the
/// output could otherwise run short. It is then rebuilt from its block's
/// parity if four of the block's six packets have arrived, and concealed
/// otherwise. Twice a second the
/// least audio buffered over the last interval steers the delay: too little
/// adds a packet of concealment, too much skips a packet. Jitter therefore
/// grows the buffer, and drift between the host's and the output's clocks
/// neither runs it dry nor lets it grow, while steady audio is never
/// adjusted. After a stall the output drains, and playback resumes once
/// enough audio has arrived. It does the same when the output starts
/// reading so much more at a time that the audio queued for it could never
/// cover a read. Owned by the client's receive queue. Times are uptime
/// nanoseconds.
final class DirectAudioReceiver {
    enum Failure: Error { case malformed }

    enum Output: Equatable {
        case opus(Data)
        /// Play one packet of loss concealment.
        case conceal
    }

    struct Statistics: Equatable, Sendable {
        /// Opus packets accepted, parity excluded.
        var packets = 0
        var parity = 0
        /// Packets concealed because they were lost or too late.
        var concealed = 0
        /// Packets rebuilt from parity because they were lost or too late.
        var recovered = 0
        /// Packets of concealment added to grow the buffer.
        var stretched = 0
        /// Packets that arrived after their turn or more than once.
        var late = 0
        /// Packets discarded to keep the delay bounded.
        var dropped = 0
        /// Times playback started or resumed after the output drained.
        var fills = 0
    }

    /// Levels in 48 kHz frames for an output that takes `quantum` frames
    /// per read. Audio is serviced at least every packet interval.
    struct Levels: Equatable, Sendable {
        /// The largest read planned for, about 85 ms. The playback queue has
        /// room for its high level and a packet. A larger read is planned
        /// for as this one, and runs short.
        static let maximumQuantum = 4096

        /// Conceal an evidently late packet once fewer frames are queued.
        let low: Int
        /// Hand packets over only while fewer frames are queued.
        let high: Int
        /// Grow the buffer when the least buffered falls below this.
        let least: Int
        /// Packets to hold before playback starts or resumes.
        let prefill: Int
        /// Shrink the buffer when the least buffered stays above this.
        let most: Int
        /// Held packets beyond which the oldest are dropped at once. Just
        /// before a read, steady audio buffers up to `most` and the read, of
        /// which the output's queue takes up to its high level and the rest
        /// is held. This allows 35 ms more, and never less than 80 ms.
        let backlog: Int

        /// Every read that can fall between two services, with 1 ms of
        /// timer slack, must find its frames queued. The playback queue
        /// discards audio beyond a read plus 1,440 frames, so the high level
        /// plus one packet stays below that. Just after a read, 1,176 frames
        /// remain, enough to await a late packet for about 12 ms on common
        /// outputs. Once playback starts, the least buffered settles up to
        /// a read and a packet below the prefill, or up to a packet above
        /// it, by where in the output's cycle it started. The prefill keeps
        /// all of that at or above the lower steering level, and the upper
        /// one lies above it, so steady audio is never adjusted. The delay
        /// therefore grows with the read: the least buffered settles between
        /// 24 and 45 ms for 512 frames, and between 98 and 195 ms for 4,096.
        init(quantum: Int) {
            let packet = DirectAudioPacket.frames, quantum = min(max(quantum, 1), Self.maximumQuantum)
            low = (288 + quantum - 1) / quantum * quantum + 48
            high = quantum + 1176
            least = low + 576
            prefill = (least + quantum + 2 * packet - 1) / packet
            most = (prefill + 1) * packet
            backlog = max(16, (most + quantum - high) / packet + 7)
        }
    }

    /// Concealed packets in a row before playback stops for a stall.
    static let concealLimit = 4
    /// With nothing held after it, a missing packet is late once nothing
    /// has arrived for two packet intervals.
    static let lateAfter: UInt64 = 10_000_000
    static let adjustInterval: UInt64 = 500_000_000
    /// After a stall, wait this long once enough audio is held to resume,
    /// so that the rest of a burst arrives and its stale part is skipped.
    static let settle: UInt64 = 2_000_000
    /// Sequence numbers ahead of playback that may be held, 320 ms. A
    /// packet further ahead restarts playback from it.
    static let window = 64

    private(set) var statistics = Statistics()
    /// Padded payloads by sequence number.
    private var held = [UInt16: Data]()
    private var next: UInt16?
    private var filling = true
    private var concealedInRow = 0
    private var lastArrival: UInt64?
    private var readySince: UInt64?
    /// The least audio buffered since the interval began, and the start.
    private var interval: (start: UInt64, least: Int)?
    /// Whether to add a packet of concealment once the output has room.
    private var stretch = false
    /// The levels of the last service.
    private var planned: Levels?
    /// The padded payloads of each parity block not yet played through,
    /// four data then two parity, by the block's first sequence number.
    private var blocks = [UInt16: [Data?]]()

    /// Accept the payload of one audio datagram.
    func receive(_ packet: Data, at now: UInt64) throws {
        guard packet.count >= DirectAudioPacket.rtpHeader, packet[packet.startIndex] == 0x80 else {
            throw Failure.malformed
        }
        switch packet[packet.startIndex + 1] {
        case DirectAudioPacket.dataType:
            let payload = packet.dropFirst(DirectAudioPacket.rtpHeader)
            guard packet.count == DirectAudioPacket.dataLength,
                  DirectAudioPacket.opus(fromPayload: payload) != nil else { throw Failure.malformed }
            let sequence = Self.big16(packet, 2)
            store(Data(payload), sequence: sequence)
            remember(Data(payload), shard: Int(sequence % 4), block: sequence & ~3)
        case DirectAudioPacket.parityType:
            guard packet.count == DirectAudioPacket.parityLength, packet[packet.startIndex + 12] < 2,
                  packet[packet.startIndex + 13] == DirectAudioPacket.dataType,
                  Self.big16(packet, 14) % 4 == 0 else { throw Failure.malformed }
            statistics.parity += 1
            remember(Data(packet.dropFirst(DirectAudioPacket.rtpHeader + DirectAudioPacket.fecHeader)),
                     shard: 4 + Int(packet[packet.startIndex + 12]), block: Self.big16(packet, 14))
        default:
            throw Failure.malformed
        }
        lastArrival = now
    }

    /// Hand `output` what is due. Playback waits for the output's first
    /// read, which shows how much it takes at a time.
    func play(to output: any DirectAudioOutput, at now: UInt64) {
        let quantum = output.quantumFrames
        guard quantum > 0 else { return }
        for item in service(queued: output.queuedFrames, levels: Levels(quantum: quantum), at: now) {
            switch item {
            case .opus(let packet): output.play(packet)
            case .conceal: output.conceal()
            }
        }
    }

    /// What to play now, given the frames the output has not yet played.
    func service(queued: Int, levels: Levels, at now: UInt64) -> [Output] {
        defer { planned = levels }
        guard next != nil else { return [] }
        if !filling, let planned, levels.low > planned.high {
            // The output now needs more queued before each service than
            // the last levels ever let it hold. Rather than run short read
            // after read while the buffer grows a packet at a time, let it
            // drain and resume at the new prefill.
            filling = true
            interval = nil
        }
        if filling {
            guard startPlayback(levels, at: now) else { return [] }
        } else {
            steer(levels, queued: queued, at: now)
        }
        var output = [Output]()
        var queued = queued
        release: while queued < levels.high {
            if stretch {
                stretch = false
                output.append(.conceal)
                statistics.stretched += 1
            } else if let opus = take() {
                output.append(.opus(opus))
                concealedInRow = 0
                advance()
            } else {
                guard queued < levels.low, isLate(at: now) else { break release }
                if let opus = rebuild() {
                    output.append(.opus(opus))
                    statistics.recovered += 1
                    concealedInRow = 0
                    advance()
                } else {
                    guard concealedInRow < Self.concealLimit else {
                        // A stall rather than a loss. Let the output drain.
                        filling = true
                        interval = nil
                        break release
                    }
                    output.append(.conceal)
                    statistics.concealed += 1
                    concealedInRow += 1
                    advance()
                }
            }
            queued += DirectAudioPacket.frames
        }
        return output
    }

    private func offset(_ sequence: UInt16) -> Int {
        guard let next else { return 0 }
        return Int(Int16(bitPattern: sequence &- next))
    }

    private func store(_ payload: Data, sequence: UInt16) {
        if next == nil { next = sequence }
        let ahead = offset(sequence)
        if ahead < 0 || held[sequence] != nil {
            statistics.late += 1
            return
        }
        if ahead >= Self.window {
            // Playback fell far behind the stream. Start again from here.
            held.removeAll()
            blocks.removeAll()
            next = sequence
            filling = true
            interval = nil
        }
        held[sequence] = payload
        statistics.packets += 1
    }

    /// Packets from the next to play through the newest held, gaps
    /// included, since each gap is filled by its packet or concealment.
    private var span: Int {
        held.keys.map(offset).max().map { $0 + 1 } ?? 0
    }

    /// A packet held after the missing one shows it is out of order or
    /// lost. Without one, a silent path shows a stall.
    private func isLate(at now: UInt64) -> Bool {
        if held.keys.contains(where: { offset($0) > 0 }) { return true }
        return lastArrival.map { now &- $0 >= Self.lateAfter } ?? true
    }

    /// Resume from the earliest held packet once enough has arrived, but
    /// skip audio that would hold the delay above the prefill.
    private func startPlayback(_ levels: Levels, at now: UInt64) -> Bool {
        let offsets = held.keys.map(offset)
        guard let earliest = offsets.min(), let newest = offsets.max(),
              newest - earliest + 1 >= levels.prefill else {
            readySince = nil
            return false
        }
        // Audio resuming after a stall often arrives in a burst. Let it
        // finish arriving, so that its stale part is skipped.
        if statistics.fills > 0 {
            let ready = readySince ?? now
            readySince = ready
            guard now &- ready >= Self.settle else { return false }
        }
        for _ in 0..<max(earliest, newest - levels.prefill + 1) { skip() }
        readySince = nil
        filling = false
        concealedInRow = 0
        stretch = false
        interval = (now, .max)
        statistics.fills += 1
        return true
    }

    /// Steer the delay by the least audio buffered over each interval,
    /// measured before this service hands anything over.
    private func steer(_ levels: Levels, queued: Int, at now: UInt64) {
        while held.count > levels.backlog { skip() }
        guard var interval else { return }
        interval.least = min(interval.least, queued + span * DirectAudioPacket.frames)
        if now &- interval.start >= Self.adjustInterval {
            if interval.least < levels.least {
                stretch = true
            } else if interval.least > levels.most {
                skip()
            }
            interval = (now, .max)
        }
        self.interval = interval
    }

    private func skip() {
        if held.removeValue(forKey: next!) != nil { statistics.dropped += 1 }
        advance()
    }

    private func take() -> Data? {
        guard let next, let payload = held.removeValue(forKey: next) else { return nil }
        return DirectAudioPacket.opus(fromPayload: payload)
    }

    /// Keep a packet of a parity block that is still to be played through,
    /// late packets included, so that a missing one can be rebuilt.
    private func remember(_ payload: Data, shard: Int, block: UInt16) {
        guard next != nil, offset(block &+ 3) >= 0, offset(block) < Self.window else { return }
        blocks[block, default: Array(repeating: nil, count: 6)][shard] = payload
    }

    /// The next packet rebuilt from its block, once four of the block's six
    /// packets have arrived. The block keeps every data packet rebuilt.
    private func rebuild() -> Data? {
        guard let next, var shards = blocks[next & ~3] else { return nil }
        let index = Int(next % 4), stride = DirectAudioPacket.stride
        if shards[index] == nil {
            guard shards.filter({ $0 != nil }).count >= 4 else { return nil }
            var block = [UInt8](repeating: 0, count: shards.count * stride)
            for (shard, payload) in shards.enumerated() {
                if let payload { block.replaceSubrange(shard * stride..<(shard + 1) * stride, with: payload) }
            }
            let missing = shards.map { $0 == nil ? UInt8(1) : 0 }
            guard dl_audio_fec_reconstruct(&block, block.count, missing, missing.count) else { return nil }
            for shard in 0..<4 where shards[shard] == nil {
                shards[shard] = Data(block[shard * stride..<(shard + 1) * stride])
            }
            blocks[next & ~3] = shards
        }
        return shards[index].flatMap(DirectAudioPacket.opus(fromPayload:))
    }

    private func advance() {
        next = next.map { $0 &+ 1 }
        // A block played through can no longer help.
        if let next, next % 4 == 0 { blocks[next &- 4] = nil }
    }

    private static func big16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset]) << 8 | UInt16(data[data.startIndex + offset + 1])
    }
}
