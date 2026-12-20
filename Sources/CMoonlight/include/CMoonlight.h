#pragma once

#if __has_include("../../../.build/daylight-deps/include/Limelight.h")
#include "../../../.build/daylight-deps/include/Limelight.h"
#else
#error "Run Scripts/prepare-dependencies.sh before building Daylight."
#endif

// Swift cannot import the function-like macros used in the audio constants.
static const int DL_AUDIO_STEREO = AUDIO_CONFIGURATION_STEREO;

AUDIO_RENDERER_CALLBACKS DLAudioCallbacks(void);

// StreamSession registers the core's queue function only while the stream is
// running. A captured view must use the same session number for its lifetime.
typedef int (*DLTextSender)(const char *text, unsigned int length);
void DLSetTextSender(DLTextSender sender);
uint64_t DLCurrentTextSession(void);
bool DLQueueText(uint64_t session, const char *bytes, unsigned int length);

// Hold the active session through one synchronous key press/release pair.
// The block may only enqueue input. Never wait or call into stream lifecycle.
bool DLWithTextSession(uint64_t session, void (^ __attribute__((noescape)) enqueueKeys)(void));

// Single-producer Opus decoder and single-consumer 48 kHz stereo PCM queue.
// Independent of the output device so the media path can be tested offline.
typedef struct DLPlayback DLPlayback;
// Holds 4,096 frames, as the LAN stream always has.
DLPlayback *DLPlaybackCreate(const OPUS_MULTISTREAM_CONFIGURATION *config);
// Holds `capacity` frames: a power of two from 1,024 to 16,384, about 341 ms.
// Any other capacity, or an unsupported configuration, returns NULL.
enum { DLPlaybackMinimumCapacity = 1024, DLPlaybackMaximumCapacity = 16384 };
DLPlayback *DLPlaybackCreateWithCapacity(const OPUS_MULTISTREAM_CONFIGURATION *config, uint32_t capacity);
void DLPlaybackDestroy(DLPlayback *playback);
void DLPlaybackDecode(DLPlayback *playback, const unsigned char *packet, int length);
uint32_t DLPlaybackRead(DLPlayback *playback, int16_t *interleaved, uint32_t frames);
// Frames decoded and not yet read or discarded by a read. Exact on the
// producer's thread, apart from a read that completes during the call.
uint32_t DLPlaybackQueuedFrames(DLPlayback *playback);
