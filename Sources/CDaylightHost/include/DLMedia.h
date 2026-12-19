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
bool dl_media_ready(const DLMedia *media, bool video);
bool dl_media_send(DLMedia *media, bool video, const uint8_t *bytes, size_t size);

// One encoder per stream. Each call consumes 480 or 960 interleaved
// Float32 values (5 or 10 ms of 48 kHz stereo) and returns a byte count.
typedef struct OpusEncoder DLOpusEncoder;
DLOpusEncoder *dl_opus_create(void);
void dl_opus_destroy(DLOpusEncoder *encoder);
int dl_opus_encode(DLOpusEncoder *encoder, const float *pcm, size_t samples,
                   uint8_t *packet, size_t capacity);


#endif
