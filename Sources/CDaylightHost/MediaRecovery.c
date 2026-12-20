#include "DLMedia.h"
#include "DLVideo.h"
#include <nanors/rs.h>
#include <string.h>

_Static_assert(RS8_USE_GAMESTREAM == 1, "GameStream requires the nanors GameStream matrix");
_Static_assert(RS8_DATA_SHARDS_MAX == 255, "Unexpected nanors shard limit");

// Both Moonlight client queues call reed_solomon_init() directly. Initialise
// nanors' shared lookup table before any client or host threads can race its
// unsynchronised first use. The table is read-only after initialisation.
__attribute__((constructor))
static void dl_init_media_recovery(void) {
    reed_solomon_init();
}

// Encoding and recovery use the same contiguous packet layout. Only the
// encoder calls this helper without a missing-shard map.
static bool dl_video_fec(uint8_t *shards, size_t length, uint32_t data_count,
                         uint32_t parity_count, uint32_t stride,
                         const uint8_t *missing, size_t missing_length) {
    // Validate before addition and pointer arithmetic. The negotiated
    // 512...1408 byte packet size excludes the 16-byte RTP header.
    if (!shards || !data_count || !parity_count || data_count >= RS8_DATA_SHARDS_MAX ||
        parity_count > RS8_DATA_SHARDS_MAX - data_count ||
        stride < 512 + 16 || stride > 1408 + 16 || stride % 16 != 0) return false;
    const uint32_t total = data_count + parity_count;
    if (length != (size_t)total * stride) return false;

    uint8_t marks[RS8_DATA_SHARDS_MAX];
    if (missing) {
        if (missing_length != total) return false;
        // Keep the caller's map immutable, including when buffers overlap.
        if ((uintptr_t)missing - (uintptr_t)shards < length ||
            (uintptr_t)shards - (uintptr_t)missing < missing_length) return false;
        uint32_t lost = 0;
        for (uint32_t i = 0; i < total; ++i) {
            if (missing[i] > 1) return false;
            marks[i] = missing[i];
            lost += marks[i];
        }
        if (lost > parity_count) return false;
        if (!lost) return true;
    }

    uint8_t *rows[RS8_DATA_SHARDS_MAX];
    for (uint32_t i = 0; i < total; ++i) rows[i] = shards + (size_t)i * stride;

    // Each operation has its own matrix and never shares mutable codec
    // state with the local client or another streaming session.
    reed_solomon *codec = reed_solomon_new((int)data_count, (int)parity_count);
    if (!codec) return false;
    int result = missing
        ? reed_solomon_reconstruct(codec, rows, marks, (int)total, (int)stride)
        : reed_solomon_encode(codec, rows, (int)total, (int)stride);
    reed_solomon_release(codec);
    return result == 0;
}

bool dl_fec_encode(uint8_t *shards, size_t length, uint32_t data_count,
                   uint32_t parity_count, uint32_t stride) {
    return dl_video_fec(shards, length, data_count, parity_count, stride, NULL, 0);
}

bool dl_fec_reconstruct(uint8_t *shards, size_t length, uint32_t data_count,
                        uint32_t parity_count, uint32_t stride,
                        const uint8_t *missing, size_t missing_length) {
    return missing && dl_video_fec(shards, length, data_count, parity_count, stride,
                                   missing, missing_length);
}

// GameStream audio uses a fixed 4+2 matrix distinct from the video
// coefficients. The pinned Moonlight RTP audio queue expects these rows.
enum { audio_data = 4, audio_parity = 2, audio_total = audio_data + audio_parity };
static const uint8_t audio_coefficients[audio_parity * audio_data] = {
    0x77, 0x40, 0x38, 0x0e,
    0xc7, 0xa7, 0x0d, 0x6c
};

// Encoding and recovery use the same layout: four data shards, then two
// parity shards, of 128 or 256 bytes each. Only the encoder calls this
// helper without a missing-shard map.
static bool dl_audio_fec(uint8_t *shards, size_t length,
                         const uint8_t *missing, size_t missing_length) {
    if (!shards || (length != audio_total * 128 && length != audio_total * 256)) return false;
    uint8_t marks[audio_total];
    if (missing) {
        if (missing_length != audio_total) return false;
        // Keep the caller's map immutable, including when buffers overlap.
        if ((uintptr_t)missing - (uintptr_t)shards < length ||
            (uintptr_t)shards - (uintptr_t)missing < missing_length) return false;
        uint32_t lost = 0;
        for (uint32_t i = 0; i < audio_total; ++i) {
            if (missing[i] > 1) return false;
            marks[i] = missing[i];
            lost += marks[i];
        }
        if (lost > audio_parity) return false;
        if (!lost) return true;
    }
    const size_t stride = length / audio_total;
    uint8_t *rows[audio_total];
    for (size_t i = 0; i < audio_total; ++i) rows[i] = shards + i * stride;

    // Small per-block storage keeps mutable codec state local without
    // introducing heap allocations on the real-time audio path.
    _Alignas(reed_solomon) uint8_t storage[reed_solomon_bufsize(audio_data, audio_parity)];
    reed_solomon *codec = reed_solomon_new_static(storage, sizeof(storage), audio_data, audio_parity);
    if (!codec) return false;
    memcpy(codec->p, audio_coefficients, sizeof(audio_coefficients));
    int result = missing
        ? reed_solomon_reconstruct(codec, rows, marks, audio_total, (int)stride)
        : reed_solomon_encode(codec, rows, audio_total, (int)stride);
    return result == 0;
}

bool dl_audio_fec_encode(uint8_t *shards, size_t length) {
    return dl_audio_fec(shards, length, NULL, 0);
}

bool dl_audio_fec_reconstruct(uint8_t *shards, size_t length,
                              const uint8_t *missing, size_t missing_length) {
    return missing && dl_audio_fec(shards, length, missing, missing_length);
}
