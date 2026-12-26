#ifndef DL_MEDIA_H
#define DL_MEDIA_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// All numbers are host order. Bind only to one interface and local address.
// The allowed peer must still present the independent tokens for each socket.
typedef struct {
    uint32_t interface_index;
    uint32_t local_ipv4;
    uint32_t peer_ipv4;
    uint32_t netmask;
} DLMediaRoute;

// The listener can validate its local binding before there is a controller.
// A media route also requires a single, non-wildcard remote address.
bool dl_media_local_valid(uint32_t local_ipv4, uint32_t netmask);
bool dl_media_route_valid(DLMediaRoute route);

// All operations belong to one serial queue.
typedef struct DLMedia DLMedia;
typedef struct {
    uint16_t audio;
    uint16_t video;
    uint16_t control;
} DLMediaPorts;

DLMedia *dl_media_create(DLMediaRoute route, const char *audio_token, const char *video_token,
                         uint32_t connect_token, DLMediaPorts *ports);
void dl_media_destroy(DLMedia *media);
// A positive return is one control message. Zero means idle, -1 closed.
int dl_media_poll(DLMedia *media, uint8_t *control, size_t capacity);
// Flush one sealed host termination notice without waiting for an ACK.
bool dl_media_terminate(DLMedia *media, const uint8_t *record, size_t size);
bool dl_media_ready(const DLMedia *media, bool video);
bool dl_media_send(DLMedia *media, bool video, const uint8_t *bytes, size_t size);

// Feed complete, encrypted audio RTP packets before network transmission.
// Returns 0 until all four packets arrive, -1 on error, or the length
// of each of two adjacent parity datagrams. Provide 560 bytes of output.
typedef struct DLAudioRecovery DLAudioRecovery;
DLAudioRecovery *dl_audio_recovery_create(uint32_t duration_ms,
                                          bool (*encode)(uint8_t *shards, size_t length));
int32_t dl_audio_recovery_push(DLAudioRecovery *recovery, const uint8_t *packet, size_t length,
                               uint8_t *output, size_t capacity);
void dl_audio_recovery_destroy(DLAudioRecovery *recovery);
bool dl_audio_fec_encode(uint8_t *shards, size_t length);
// Rebuild in place the lost data shards of one block laid out as for
// dl_audio_fec_encode. `missing` holds 1 for each lost shard of the six and
// 0 for each received one. Parity shards are left as they are. More than
// two lost shards, or an invalid block or map, is refused unchanged.
bool dl_audio_fec_reconstruct(uint8_t *shards, size_t length,
                              const uint8_t *missing, size_t missing_length);

// One encoder per stream. Each call consumes 480 or 960 interleaved
// Float32 values (5 or 10 ms of 48 kHz stereo) and returns a byte count.
typedef struct OpusEncoder DLOpusEncoder;
DLOpusEncoder *dl_opus_create(void);
void dl_opus_destroy(DLOpusEncoder *encoder);
// Diagnostic mode uses the same encoder and the same 5 ms stereo frames.
bool dl_opus_set_compact(DLOpusEncoder *encoder, bool compact);
int dl_opus_encode_compact(DLOpusEncoder *encoder, const float *pcm, size_t samples,
                           uint8_t *packet, size_t capacity);
int dl_opus_encode(DLOpusEncoder *encoder, const float *pcm, size_t samples,
                   uint8_t *packet, size_t capacity);


#endif
