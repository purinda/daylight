#include "CMoonlight.h"
#include "../../.build/daylight-deps/include/opus_multistream.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// Normally only 10-30 ms are queued. The LAN stream leaves room for a large
// device render quantum with 4,096 frames.
enum { lanCapacity = 4096, preroll = 480, channels = 2, frameBytes = 4 };

struct DLPlayback {
    OpusMSDecoder *decoder;
    int packetFrames;
    // A power of two, so masking indexes also work across uint32_t rollover.
    uint32_t capacity;
    atomic_uint written;
    atomic_uint read;
    bool playing;
    int16_t pcm[]; // capacity * channels
};

DLPlayback *DLPlaybackCreate(const OPUS_MULTISTREAM_CONFIGURATION *config) {
    return DLPlaybackCreateWithCapacity(config, lanCapacity);
}

DLPlayback *DLPlaybackCreateWithCapacity(const OPUS_MULTISTREAM_CONFIGURATION *config, uint32_t capacity) {
    if (capacity < DLPlaybackMinimumCapacity || capacity > DLPlaybackMaximumCapacity ||
        (capacity & (capacity - 1)) != 0) return NULL;
    if (!config || config->sampleRate != 48000 || config->channelCount != channels ||
        config->streams != 1 || config->coupledStreams != 1 ||
        (config->samplesPerFrame != 240 && config->samplesPerFrame != 480)) return NULL;

    DLPlayback *p = calloc(1, sizeof(*p) + (size_t)capacity * channels * sizeof(int16_t));
    if (!p) return NULL;
    p->capacity = capacity;
    p->decoder = opus_multistream_decoder_create(config->sampleRate, config->channelCount,
        config->streams, config->coupledStreams, config->mapping, NULL);
    if (!p->decoder) {
        free(p);
        return NULL;
    }
    p->packetFrames = config->samplesPerFrame;
    atomic_init(&p->read, 0);
    atomic_init(&p->written, 0);
    return p;
}

void DLPlaybackDestroy(DLPlayback *p) {
    if (!p) return;
    opus_multistream_decoder_destroy(p->decoder);
    free(p);
}

void DLPlaybackDecode(DLPlayback *p, const unsigned char *packet, int length) {
    if (!p || length < 0 || (!packet && length)) return;
    // A NULL, 0 packet is an explicit request for Opus loss concealment.
    int16_t decoded[480 * channels];
    int frames = opus_multistream_decode(p->decoder, packet, length, decoded, p->packetFrames, 0);
    if (frames < 0 && length > 0) {
        frames = opus_multistream_decode(p->decoder, NULL, 0, decoded, p->packetFrames, 0);
    }
    if (frames <= 0) return;
    uint32_t w = atomic_load_explicit(&p->written, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&p->read, memory_order_acquire);
    uint32_t capacity = p->capacity;
    if (w - r + frames > capacity) return; // Never overwrite a reader in flight.
    uint32_t slot = w & (capacity - 1);
    uint32_t first = (uint32_t)frames < capacity - slot ? (uint32_t)frames : capacity - slot;
    memcpy(p->pcm + slot * channels, decoded, first * frameBytes);
    memcpy(p->pcm, decoded + first * channels, (frames - first) * frameBytes);
    atomic_store_explicit(&p->written, w + frames, memory_order_release);
}

// Real-time thread. Only this consumer can discard stale decoded audio.
uint32_t DLPlaybackRead(DLPlayback *p, int16_t *out, uint32_t frames) {
    if (!out || frames > UINT32_MAX / frameBytes) return 0;
    if (!p) {
        memset(out, 0, frames * frameBytes);
        return 0;
    }
    uint32_t r = atomic_load_explicit(&p->read, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&p->written, memory_order_acquire);
    uint32_t available = w - r;
    if (!p->playing && available < preroll) {
        memset(out, 0, frames * frameBytes);
        return 0;
    }
    if (available > frames + 3 * preroll) {
        available = frames + preroll;
        r = w - available;
    }
    uint32_t count = frames < available ? frames : available;
    uint32_t capacity = p->capacity;
    uint32_t slot = r & (capacity - 1);
    uint32_t first = count < capacity - slot ? count : capacity - slot;
    memcpy(out, p->pcm + slot * channels, first * frameBytes);
    memcpy(out + first * channels, p->pcm, (count - first) * frameBytes);
    memset(out + count * channels, 0, (frames - count) * frameBytes);
    p->playing = count == frames;
    atomic_store_explicit(&p->read, r + count, memory_order_release);
    return count;
}

uint32_t DLPlaybackQueuedFrames(DLPlayback *p) {
    if (!p) return 0;
    // Load read first. Neither index moves backwards and written never
    // trails read, so the 32-bit difference cannot wrap below zero.
    uint32_t r = atomic_load_explicit(&p->read, memory_order_acquire);
    uint32_t w = atomic_load_explicit(&p->written, memory_order_acquire);
    return w - r;
}

static OSStatus render(void *context, AudioUnitRenderActionFlags *flags,
                       const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                       AudioBufferList *buffers) {
    if (!buffers || buffers->mNumberBuffers != 1 || !buffers->mBuffers[0].mData ||
        frames > buffers->mBuffers[0].mDataByteSize / frameBytes) return kAudio_ParamError;
    if (!DLPlaybackRead(context, buffers->mBuffers[0].mData, frames)) {
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    return noErr;
}

// The core has one stream and no context parameter on its audio sample callback.
// Init runs before the first sample. Cleanup runs after the decoder thread joins.
static DLPlayback *playback;
static AudioUnit output;

static void cleanup(void) {
    if (output) {
        AudioUnitUninitialize(output);
        AudioComponentInstanceDispose(output);
        output = NULL;
    }
    DLPlaybackDestroy(playback);
    playback = NULL;
}

static int initialize(int mode, POPUS_MULTISTREAM_CONFIGURATION config, void *context, int flags) {
    playback = DLPlaybackCreate(config);
    if (!playback) return 0;
    AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_DefaultOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    AudioStreamBasicDescription format = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = frameBytes, .mFramesPerPacket = 1, .mBytesPerFrame = frameBytes,
        .mChannelsPerFrame = channels, .mBitsPerChannel = 16
    };
    AURenderCallbackStruct callback = {render, playback};
    if (!component || AudioComponentInstanceNew(component, &output) != noErr ||
        AudioUnitSetProperty(output, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                             0, &format, sizeof(format)) != noErr ||
        AudioUnitSetProperty(output, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                             0, &callback, sizeof(callback)) != noErr ||
        AudioUnitInitialize(output) != noErr) {
        cleanup(); // An unavailable output must not abort the desktop session.
    }
    return 0;
}

static void start(void) {
    if (output && AudioOutputUnitStart(output) != noErr) cleanup();
}

static void stop(void) {
    if (output) AudioOutputUnitStop(output);
}

static void decode(char *data, int length) {
    DLPlaybackDecode(playback, (const unsigned char *)data, length);
}

AUDIO_RENDERER_CALLBACKS DLAudioCallbacks(void) {
    return (AUDIO_RENDERER_CALLBACKS){
        .init = initialize, .start = start, .stop = stop, .cleanup = cleanup,
        .decodeAndPlaySample = decode
    };
}
