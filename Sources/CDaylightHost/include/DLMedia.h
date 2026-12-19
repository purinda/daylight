#ifndef DL_MEDIA_H
#define DL_MEDIA_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// All operations belong to one serial queue. Every socket binds only to
// 127.0.0.1. A media target is pinned after the negotiated 16-byte probe.
typedef struct DLMedia DLMedia;
typedef struct {
    uint16_t audio;
    uint16_t video;
    uint16_t control;
} DLMediaPorts;

DLMedia *dl_media_create(const char *audio_token, const char *video_token,
                         uint32_t connect_token, DLMediaPorts *ports);
void dl_media_destroy(DLMedia *media);
// A positive return is one control message. Zero means idle, -1 closed.
int dl_media_poll(DLMedia *media, uint8_t *control, size_t capacity);
bool dl_media_ready(const DLMedia *media, bool video);
bool dl_media_send(DLMedia *media, bool video, const uint8_t *bytes, size_t size);
int dl_opus_silence(uint32_t duration_ms, uint8_t *packet, int capacity);

#endif
