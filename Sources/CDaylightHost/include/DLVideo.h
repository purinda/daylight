#ifndef DAYLIGHT_VIDEO_H
#define DAYLIGHT_VIDEO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct DLVideo DLVideo;

// One packetizer per stream. Supply the packet size from RTSP ANNOUNCE.
DLVideo *dl_video_create(uint32_t packet_size);
// The callback must remain valid for the packetizer lifetime. Each call
// borrows one contiguous block of clear data and writable parity shards.
DLVideo *dl_video_create_fec(uint32_t packet_size,
                             bool (*encode)(uint8_t *shards, size_t length, uint32_t data_count,
                                            uint32_t parity_count, uint32_t stride));
void dl_video_destroy(DLVideo *video);

// Pass this callback to dl_video_create_fec. Stride includes the 16-byte
// RTP header. Each data shard must be zero-padded to the complete stride.
bool dl_fec_encode(uint8_t *shards, size_t length, uint32_t data_count,
                   uint32_t parity_count, uint32_t stride);

// Serial, synchronous calls only. Begin with an Annex B SPS/PPS/IDR access
// unit. Each callback borrows one complete clear RTP packet only until it
// returns. Do not re-enter or destroy this handle from the callback.
// A false callback stops this access unit. Resume with a fresh IDR.
bool dl_video_packetize(DLVideo *video, const uint8_t *access_unit, size_t length,
                        bool keyframe, uint32_t timestamp90k, void *context,
                        bool (*emit)(void *, const uint8_t *rtp, size_t length, uint32_t frame));

#endif
