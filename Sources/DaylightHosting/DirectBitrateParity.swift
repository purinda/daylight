import Foundation

/// The pictures one direct sender released over the last second, so that a
/// keyframe request can be traced to a lost picture that went out without
/// parity, and the target sized so that pictures like the largest recent
/// ones would keep it. Owned by the sender's queue. Times are uptime
/// nanoseconds.
struct DirectPictureLog {
    struct Picture: Equatable {
        /// The packetizer's frame number, which keyframe requests refer to.
        var frame: UInt32
        var bytes: Int
        var keyframe: Bool
        /// Whether the packetizer gave the picture parity.
        var parity: Bool
        /// The encoder's target when the picture was submitted.
        var kbps: Int
        /// The log's generation when the picture was submitted.
        var generation: Int
        var time: UInt64

        /// Bytes per kilobit a second of target, which predicts the size of
        /// a like picture at another target.
        var bytesPerKbps: Double { Double(bytes) / Double(max(1, kbps)) }
    }

    private struct Entry {
        var picture: Picture
        /// The datagrams the client's reports showed missing when the
        /// picture went out.
        var missingBefore: Int64
    }

    /// A request follows the loss it reports well within this, and pictures
    /// this recent show what the desktop produces now.
    static let span: UInt64 = 1_000_000_000

    /// Advances each time a lost picture without parity lowered the target,
    /// so pictures submitted before then prove nothing more.
    private(set) var generation = 0
    /// In the order the packetizer numbered them.
    private var entries = [Entry]()
    private var newestKeyframe: Picture?
    /// The datagrams the client's newest report shows it has not received.
    private var missing: Int64 = 0

    mutating func record(_ picture: Picture) {
        entries.append(Entry(picture: picture, missingBefore: missing))
        if picture.keyframe { newestKeyframe = picture }
        entries.removeAll { picture.time &- $0.picture.time >= Self.span }
    }

    /// Take a report's running totals. The sender numbers datagrams from
    /// zero, so every one through the client's highest sequence was sent. A
    /// late datagram counts as missing until it arrives.
    mutating func reported(highestSequence: UInt32, receivedDatagrams: UInt32) {
        missing = Int64(Int32(bitPattern: (highestSequence &+ 1) &- receivedDatagrams))
    }

    /// The client asked for a keyframe having seen pictures up to
    /// `newestFrame`, nil when it saw none. It decodes a whole keyframe at
    /// once, so it lost the newest keyframe it saw or a picture after it, or
    /// else its decoder refused one. When one of those pictures went out
    /// without parity, the client has reported datagrams missing since, and
    /// the picture was submitted since the target last dropped for such a
    /// loss, returns the largest bytes per kilobit a second of target among
    /// the last second's pictures and the newest keyframe, whose like
    /// answers the request. Otherwise nil.
    func lostWithoutParity(newestFrame: UInt32?, at now: UInt64) -> Double? {
        let recent = entries.filter { now &- $0.picture.time < Self.span }
        let seen = recent.filter { entry in
            newestFrame.map { Int32(bitPattern: $0 &- entry.picture.frame) >= 0 } ?? true
        }
        let undecoded = seen.lastIndex { $0.picture.keyframe }.map { seen[$0...] } ?? seen[...]
        guard undecoded.contains(where: {
            !$0.picture.parity && $0.picture.generation == generation && missing > $0.missingBefore
        }) else { return nil }
        return (recent.map(\.picture) + [newestKeyframe].compactMap { $0 }).map(\.bytesPerKbps).max()
    }

    /// The target dropped for a lost picture without parity. Pictures
    /// submitted until now prove nothing more.
    mutating func consume() {
        generation += 1
    }
}
