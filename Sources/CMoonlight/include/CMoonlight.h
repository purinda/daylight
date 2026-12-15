#pragma once

#if __has_include("../../../.build/daylight-deps/include/Limelight.h")
#include "../../../.build/daylight-deps/include/Limelight.h"
#else
#error "Run Scripts/prepare-dependencies.sh before building Daylight."
#endif

// Swift cannot import the function-like macros used in the audio constants.
static const int DL_AUDIO_STEREO = AUDIO_CONFIGURATION_STEREO;

AUDIO_RENDERER_CALLBACKS DLAudioCallbacks(void);

// Single-producer Opus decoder and single-consumer 48 kHz stereo PCM queue.
// Independent of the output device so the media path can be tested offline.
typedef struct DLPlayback DLPlayback;
DLPlayback *DLPlaybackCreate(const OPUS_MULTISTREAM_CONFIGURATION *config);
void DLPlaybackDestroy(DLPlayback *playback);
void DLPlaybackDecode(DLPlayback *playback, const unsigned char *packet, int length);
uint32_t DLPlaybackRead(DLPlayback *playback, int16_t *interleaved, uint32_t frames);
