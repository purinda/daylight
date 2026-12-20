import Foundation

/// What reaches the client, measured for its reports to the host: the
/// newest sequence, distinct datagrams and their bytes, and the standing
/// queue on the path.
///
/// A datagram's one-way delay is its arrival time less the host's clock
/// when the pacer released it. The clocks' offset is unknown but constant,
/// so only differences between delays count. The standing queue is how far
/// the least delay of a report interval sits above the least of the last
/// ten seconds. Owned by the client's receive queue. Times are uptime
/// nanoseconds.
struct DirectMediaFeedback {
    /// The client reports this often, in nanoseconds, so the host sees a
    /// queue build within two reports.
    static let reportInterval: UInt64 = 100_000_000
    /// Recent sequence numbers remembered to recognise duplicates. Older
    /// ones are too late to count.
    static let window = 1024
    static let baselineSeconds: UInt64 = 10

    /// Unwrapped sequence numbers, so comparisons never wrap.
    private var highest: Int64?
    private var seen = [Int64](repeating: .min, count: window)
    private var datagrams: UInt32 = 0
    private var bytes: UInt32 = 0
    /// The first datagram's delay, so later ones fit in microseconds either side.
    private var reference: UInt32?
    /// The least delay in each recent second.
    private var minima = [(second: UInt64, least: Int64)]()
    private var intervalLeast: Int64?
    private var lastReport: UInt64

    init(at now: UInt64) {
        lastReport = now
    }

    /// Whether any datagram arrived since the last report.
    var active: Bool { intervalLeast != nil }

    mutating func received(sequence: UInt32, sent: UInt32, length: Int, at now: UInt64) {
        let unwrapped = highest.map { $0 + Int64(Int32(bitPattern: sequence &- UInt32(truncatingIfNeeded: $0))) }
            ?? Int64(sequence)
        if let highest, unwrapped <= highest - Int64(Self.window) { return }
        let slot = Int(unwrapped & Int64(Self.window - 1))
        guard seen[slot] != unwrapped else { return }
        seen[slot] = unwrapped
        highest = max(highest ?? unwrapped, unwrapped)
        datagrams &+= 1
        bytes &+= UInt32(truncatingIfNeeded: length)

        let raw = UInt32(truncatingIfNeeded: now / 1000) &- sent
        let reference = self.reference ?? raw
        self.reference = reference
        let delay = Int64(Int32(bitPattern: raw &- reference))
        intervalLeast = min(intervalLeast ?? delay, delay)
        let second = now / 1_000_000_000
        if let last = minima.last, last.second == second {
            minima[minima.count - 1].least = min(last.least, delay)
        } else {
            minima.removeAll { $0.second + Self.baselineSeconds <= second }
            minima.append((second, delay))
        }
    }

    /// Cumulative counters for the host, plus the queue over the interval
    /// since the last report.
    mutating func report(skippedPictures: Int, recoveredPackets: Int, concealedAudio: Int,
                         at now: UInt64) -> DirectReceiverReport {
        let interval = now &- lastReport
        lastReport = now
        var queue: Int64 = 0
        if let intervalLeast, let baseline = minima.map(\.least).min() {
            queue = max(0, intervalLeast - baseline)
        }
        intervalLeast = nil
        return DirectReceiverReport(
            highestSequence: UInt32(truncatingIfNeeded: highest ?? 0), receivedDatagrams: datagrams,
            receivedBytes: bytes, queueDelayMilliseconds: Int((queue + 500) / 1000),
            intervalMilliseconds: Int(interval / 1_000_000),
            skippedPictures: UInt32(truncatingIfNeeded: skippedPictures),
            recoveredPackets: UInt32(truncatingIfNeeded: recoveredPackets),
            concealedAudio: UInt32(truncatingIfNeeded: concealedAudio))
    }
}
