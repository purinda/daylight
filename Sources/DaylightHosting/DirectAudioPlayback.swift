import AudioToolbox
import CMoonlight
import Foundation
import os

/// Where a direct desktop's audio plays. Only the client's receive queue
/// calls it, after the first audio packet arrives.
protocol DirectAudioOutput: AnyObject {
    /// 48 kHz frames handed over and not yet played.
    var queuedFrames: Int { get }
    /// The frames the output asked for at its last read, zero until it
    /// first reads.
    var quantumFrames: Int { get }
    /// Decode one 5 ms Opus packet.
    func play(_ opus: Data)
    /// Conceal one lost 5 ms packet.
    func conceal()
    /// Idempotent. Nothing plays afterwards.
    func stop()
}

/// Nil when no output can start. The desktop then continues without sound.
typealias DirectAudioOutputFactory = @Sendable () -> (any DirectAudioOutput)?

/// Decodes direct audio into the client's single-reader stereo queue and
/// counts what its reader takes, so the receiver knows exactly how much
/// audio is waiting to play. A real-time thread reads it through `context`.
final class DirectAudioPlayback: DirectAudioOutput {
    /// Shared with the reading thread through a raw pointer. That thread
    /// never allocates, blocks or retains anything here.
    struct Shared {
        let playback: OpaquePointer
        let lock: UnsafeMutablePointer<os_unfair_lock>
        /// Guarded by the lock.
        var consumed: UInt64 = 0
        var quantum: UInt32 = 0
        /// Owned by the reading thread until it can take the lock.
        var unpublished: UInt64 = 0
    }

    private let shared: UnsafeMutablePointer<Shared>
    /// Frames decoded, owned by the writing queue.
    private var decoded: UInt64 = 0

    init?() {
        var config = OPUS_MULTISTREAM_CONFIGURATION(
            sampleRate: 48_000, channelCount: 2, streams: 1, coupledStreams: 1,
            samplesPerFrame: Int32(DirectAudioPacket.frames), mapping: (0, 1, 0, 0, 0, 0, 0, 0))
        guard let playback = DLPlaybackCreate(&config) else { return nil }
        let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        shared = .allocate(capacity: 1)
        shared.initialize(to: Shared(playback: playback, lock: lock))
    }

    /// The reader must have stopped for good.
    deinit {
        DLPlaybackDestroy(shared.pointee.playback)
        shared.pointee.lock.deinitialize(count: 1)
        shared.pointee.lock.deallocate()
        shared.deinitialize(count: 1)
        shared.deallocate()
    }

    /// For a render callback, valid for the lifetime of this object.
    var context: UnsafeMutableRawPointer { UnsafeMutableRawPointer(shared) }

    /// Exact while the playback queue keeps all it is handed. The queue
    /// discards audio when a read finds more than the read plus 1,440
    /// frames waiting. The receiver's levels rule that out unless reads
    /// shrink by more than 24 frames between services, as when the user
    /// switches to an output that reads less at a time. The count then
    /// stays too high.
    var queuedFrames: Int {
        os_unfair_lock_lock(shared.pointee.lock)
        let consumed = shared.pointee.consumed
        os_unfair_lock_unlock(shared.pointee.lock)
        return max(0, Int(truncatingIfNeeded: decoded &- consumed))
    }

    var quantumFrames: Int {
        os_unfair_lock_lock(shared.pointee.lock)
        let quantum = shared.pointee.quantum
        os_unfair_lock_unlock(shared.pointee.lock)
        return Int(quantum)
    }

    func play(_ opus: Data) {
        opus.withUnsafeBytes { bytes in
            DLPlaybackDecode(shared.pointee.playback, bytes.bindMemory(to: UInt8.self).baseAddress,
                             Int32(bytes.count))
        }
        // Undecodable packets are concealed instead, so every call adds a
        // packet. The receiver keeps the queue far below its capacity.
        decoded &+= UInt64(DirectAudioPacket.frames)
    }

    func conceal() {
        DLPlaybackDecode(shared.pointee.playback, nil, 0)
        decoded &+= UInt64(DirectAudioPacket.frames)
    }

    func stop() {}

    /// Read as an output device would, from the one reading thread.
    func read(into pcm: UnsafeMutableBufferPointer<Int16>) -> Int {
        guard let base = pcm.baseAddress else { return 0 }
        return Int(Self.read(shared, base, UInt32(pcm.count / 2)))
    }

    /// Fills `frames` interleaved stereo frames, padding with silence, and
    /// returns how many were audio. Safe on a real-time thread: no
    /// allocation, no reference counting, and the lock is only ever tried.
    static func read(_ shared: UnsafeMutablePointer<Shared>, _ pcm: UnsafeMutablePointer<Int16>,
                     _ frames: UInt32) -> UInt32 {
        let count = DLPlaybackRead(shared.pointee.playback, pcm, frames)
        shared.pointee.unpublished &+= UInt64(count)
        if os_unfair_lock_trylock(shared.pointee.lock) {
            shared.pointee.consumed &+= shared.pointee.unpublished
            shared.pointee.quantum = frames
            shared.pointee.unpublished = 0
            os_unfair_lock_unlock(shared.pointee.lock)
        }
        return count
    }
}

/// Plays direct audio on the system's default output, following the user's
/// choice of device as it changes.
final class DirectAudioDevice: DirectAudioOutput {
    static let open: DirectAudioOutputFactory = { DirectAudioDevice() }

    private let playback: DirectAudioPlayback
    private var unit: AudioUnit?

    init?() {
        guard let playback = DirectAudioPlayback() else { return nil }
        self.playback = playback
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
            mBitsPerChannel: 16, mReserved: 0)
        var callback = AURenderCallbackStruct(inputProc: renderDirectAudio, inputProcRefCon: playback.context)
        var created: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &created) == noErr, let created else { return nil }
        unit = created
        guard AudioUnitSetProperty(created, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format,
                                   UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr,
              AudioUnitSetProperty(created, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(created) == noErr, AudioOutputUnitStart(created) == noErr else {
            stop()
            return nil
        }
    }

    deinit { stop() }

    var queuedFrames: Int { playback.queuedFrames }
    var quantumFrames: Int { playback.quantumFrames }
    func play(_ opus: Data) { playback.play(opus) }
    func conceal() { playback.conceal() }

    /// Disposing of the unit waits for a render in progress, so the
    /// playback queue outlives its last reader.
    func stop() {
        guard let unit else { return }
        self.unit = nil
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }
}

/// The output unit's real-time render callback for a DirectAudioPlayback context.
let renderDirectAudio: AURenderCallback = { context, flags, _, _, frames, list in
    guard let list else { return kAudio_ParamError }
    let buffers = UnsafeMutableAudioBufferListPointer(list)
    guard buffers.count == 1, let data = buffers[0].mData,
          UInt64(frames) * 4 <= UInt64(buffers[0].mDataByteSize) else { return kAudio_ParamError }
    let shared = context.assumingMemoryBound(to: DirectAudioPlayback.Shared.self)
    if DirectAudioPlayback.read(shared, data.assumingMemoryBound(to: Int16.self), frames) == 0 {
        flags.pointee.insert(.unitRenderAction_OutputIsSilence)
    }
    return noErr
}
