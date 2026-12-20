#ifndef DAYLIGHT_VIDEO_H
#define DAYLIGHT_VIDEO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct DLVideo DLVideo;
typedef bool (*DLVideoFEC)(uint8_t *shards, size_t length, uint32_t data_count,
                           uint32_t parity_count, uint32_t stride);

// One packetizer per stream. Supply the packet size from RTSP ANNOUNCE.
DLVideo *dl_video_create(uint32_t packet_size);
// The callback must remain valid for the packetizer lifetime. Each call
// borrows one contiguous block of clear data and writable parity shards.
DLVideo *dl_video_create_fec(uint32_t packet_size, DLVideoFEC encode);
// ANNOUNCE bitStreamFormat 0 selects H.264 and 1 selects HEVC.
// The two original constructors are H.264 only.
DLVideo *dl_video_create_fec_for_format(uint32_t packet_size, uint32_t bitstream_format,
                                       DLVideoFEC encode);
void dl_video_destroy(DLVideo *video);

// Check the first shard's Annex B prefix against the negotiated format.
bool dl_video_valid_prefix(const uint8_t *prefix, size_t length, bool keyframe, uint32_t bitstream_format);

// Pass this callback to dl_video_create_fec. Stride includes the 16-byte
// RTP header. Each data shard must be zero-padded to the complete stride.
bool dl_fec_encode(uint8_t *shards, size_t length, uint32_t data_count,
                   uint32_t parity_count, uint32_t stride);

// Same layout as dl_fec_encode. Recover missing data packets in place,
// leaving parity untouched. Supply a separate, read-only byte per shard
// (data then parity), with 1 for missing and 0 for present.
bool dl_fec_reconstruct(uint8_t *shards, size_t length, uint32_t data_count,
                        uint32_t parity_count, uint32_t stride,
                        const uint8_t *missing, size_t missing_length);

// Serial, synchronous calls only. Begin with Annex B SPS/PPS/IDR, preceded
// by VPS for HEVC. Each callback borrows one complete clear RTP packet until it
// returns. Do not re-enter or destroy this handle from the callback.
// A false callback stops this access unit. Resume with a fresh IDR.
bool dl_video_packetize(DLVideo *video, const uint8_t *access_unit, size_t length,
                        bool keyframe, uint32_t timestamp90k, void *context,
                        bool (*emit)(void *, const uint8_t *rtp, size_t length, uint32_t frame));

#endif
