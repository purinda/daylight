#include "DLVideo.h"
#include <nanors/rs.h>

_Static_assert(RS8_USE_GAMESTREAM == 1, "GameStream requires the nanors GameStream matrix");
_Static_assert(RS8_DATA_SHARDS_MAX == 255, "Unexpected nanors shard limit");

// Both Moonlight client queues call reed_solomon_init() directly. Initialise
// nanors' shared lookup table before any client or host threads can race its
// unsynchronised first use. The table is read-only after initialisation.
__attribute__((constructor))
static void dl_init_video_recovery(void) {
    reed_solomon_init();
}

bool dl_fec_encode(uint8_t *shards, size_t length, uint32_t data_count,
                   uint32_t parity_count, uint32_t stride) {
    // Validate before addition and pointer arithmetic. The negotiated
    // 512...1408 byte packet size excludes the 16-byte RTP header.
    if (!shards || !data_count || !parity_count || data_count >= RS8_DATA_SHARDS_MAX ||
        parity_count > RS8_DATA_SHARDS_MAX - data_count ||
        stride < 512 + 16 || stride > 1408 + 16 || stride % 16 != 0) return false;
    const uint32_t total = data_count + parity_count;
    if (length != (size_t)total * stride) return false;

    uint8_t *rows[RS8_DATA_SHARDS_MAX];
    for (uint32_t i = 0; i < total; ++i) rows[i] = shards + (size_t)i * stride;

    // Each operation has its own matrix and never shares mutable codec
    // state with the local client or another streaming session.
    reed_solomon *codec = reed_solomon_new((int)data_count, (int)parity_count);
    if (!codec) return false;
    int result = reed_solomon_encode(codec, rows, (int)total, (int)stride);
    reed_solomon_release(codec);
    return result == 0;
}
