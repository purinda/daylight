#include "DLMedia.h"
#include <arpa/inet.h>
#include <enet/enet.h>
#include <fcntl.h>
#include <math.h>
#include <opus.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

typedef struct {
    int fd;
    uint8_t token[16];
    struct sockaddr_in target;
} MediaChannel;

struct DLMedia {
    ENetHost *control;
    ENetPeer *peer;
    uint32_t connect_token;
    MediaChannel video;
    MediaChannel audio;
};

static struct sockaddr_in local_address(void) {
    return (struct sockaddr_in){
        .sin_len = sizeof(struct sockaddr_in),
        .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK)
    };
}

static bool open_channel(MediaChannel *ch, const char *token, uint16_t *port) {
    struct sockaddr_in addr = local_address();
    socklen_t size = sizeof(addr);
    memcpy(ch->token, token, sizeof(ch->token));
    ch->fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (ch->fd < 0 || fcntl(ch->fd, F_SETFL, O_NONBLOCK) == -1 ||
        bind(ch->fd, (struct sockaddr *)&addr, size) ||
        getsockname(ch->fd, (struct sockaddr *)&addr, &size)) return false;
    *port = ntohs(addr.sin_port);
    return *port != 0;
}

void dl_media_destroy(DLMedia *media) {
    if (!media) return;
    if (media->control) enet_host_destroy(media->control);
    if (media->video.fd >= 0) close(media->video.fd);
    if (media->audio.fd >= 0) close(media->audio.fd);
    free(media);
}

DLMedia *dl_media_create(const char *audio_token, const char *video_token,
                         uint32_t connect_token, DLMediaPorts *ports) {
    if (!ports || !audio_token || !video_token || strlen(audio_token) != 16 ||
        strlen(video_token) != 16 || !connect_token) return NULL;
    DLMedia *media = calloc(1, sizeof(*media));
    if (!media) return NULL;
    media->video.fd = media->audio.fd = -1;
    media->connect_token = connect_token;
    ENetAddress address = {0};
    struct sockaddr_in addr = local_address();
    address.addressLength = sizeof(addr);
    memcpy(&address.address, &addr, sizeof(addr));
    // The pinned Moonlight fork has its own address ABI. Keep it encapsulated.
    media->control = enet_host_create(AF_INET, &address, 1, 48, 0, 0);
    if (!media->control || !open_channel(&media->audio, audio_token, &ports->audio) ||
        !open_channel(&media->video, video_token, &ports->video)) {
        dl_media_destroy(media);
        return NULL;
    }
    media->control->maximumPacketSize = 16 * 1024;
    media->control->maximumWaitingData = 256 * 1024;
    memcpy(&addr, &media->control->address.address, sizeof(addr));
    ports->control = ntohs(addr.sin_port);
    if (!ports->control) {
        dl_media_destroy(media);
        return NULL;
    }
    return media;
}

static void poll_probe(MediaChannel *ch) {
    // The extra byte prevents a longer datagram being treated as a valid ping.
    uint8_t packet[21];
    for (int i = 0; i < 8; ++i) {
        struct sockaddr_in src = {0};
        socklen_t length = sizeof(src);
        ssize_t n = recvfrom(ch->fd, packet, sizeof(packet), 0, (struct sockaddr *)&src, &length);
        if (n < 0) return;
        if (!ch->target.sin_port && n == 20 && src.sin_family == AF_INET &&
            src.sin_addr.s_addr == htonl(INADDR_LOOPBACK) &&
            timingsafe_bcmp(ch->token, packet, sizeof(ch->token)) == 0) {
            ch->target = src;
        }
    }
}

int dl_media_poll(DLMedia *media, uint8_t *control, size_t capacity) {
    if (!media || !control) return -1;
    poll_probe(&media->video);
    poll_probe(&media->audio);
    ENetEvent event;
    for (int i = 0; i < 16; ++i) {
        int result = enet_host_service(media->control, &event, 0);
        if (result <= 0) return result;
        switch (event.type) {
            case ENET_EVENT_TYPE_CONNECT:
                if (event.data == media->connect_token && !media->peer) {
                    media->peer = event.peer;
                } else {
                    enet_peer_reset(event.peer);
                }
                break;
            case ENET_EVENT_TYPE_RECEIVE: {
                size_t n = event.packet->dataLength;
                bool valid = event.peer == media->peer && n > 0 && n <= capacity;
                if (valid) memcpy(control, event.packet->data, n);
                enet_packet_destroy(event.packet);
                if (valid) return (int)n;
                break;
            }
            case ENET_EVENT_TYPE_DISCONNECT:
                if (event.peer == media->peer) {
                    media->peer = NULL;
                    return -1;
                }
                break;
            default: break;
        }
    }
    return 0;
}

bool dl_media_ready(const DLMedia *media, bool video) {
    return media && media->peer && (video ? media->video.target.sin_port : media->audio.target.sin_port);
}

bool dl_media_send(DLMedia *media, bool video, const uint8_t *bytes, size_t size) {
    if (!dl_media_ready(media, video) || !bytes || !size || size > 2048) return false;
    MediaChannel *ch = video ? &media->video : &media->audio;
    return sendto(ch->fd, bytes, size, 0, (struct sockaddr *)&ch->target,
                  sizeof(ch->target)) == (ssize_t)size;
}

// The receiver groups packets into equal-sized audio recovery blocks.
// Keep the payload size constant across silence and changing content.
enum { stereo_bitrate = 192000 };

DLOpusEncoder *dl_opus_create(void) {
    int error;
    OpusEncoder *encoder = opus_encoder_create(48000, 2, OPUS_APPLICATION_RESTRICTED_LOWDELAY, &error);
    if (!encoder) return NULL;
    if (opus_encoder_ctl(encoder, OPUS_SET_BITRATE(stereo_bitrate)) != OPUS_OK ||
        opus_encoder_ctl(encoder, OPUS_SET_VBR(0)) != OPUS_OK ||
        opus_encoder_ctl(encoder, OPUS_SET_FORCE_CHANNELS(2)) != OPUS_OK) {
        opus_encoder_destroy(encoder);
        return NULL;
    }
    return encoder;
}

void dl_opus_destroy(DLOpusEncoder *encoder) {
    if (encoder) opus_encoder_destroy(encoder);
}

int dl_opus_encode(DLOpusEncoder *encoder, const float *pcm, size_t samples,
                   uint8_t *packet, size_t capacity) {
    if (!encoder || !pcm || !packet || (samples != 480 && samples != 960)) return OPUS_BAD_ARG;
    const int frames = (int)samples / 2;
    const int bytes = stereo_bitrate * frames / (48000 * 8);
    if (capacity < (size_t)bytes) return OPUS_BUFFER_TOO_SMALL;
    for (size_t i = 0; i < samples; ++i) {
        if (!isfinite(pcm[i])) return OPUS_BAD_ARG;
    }
    int count = opus_encode_float(encoder, pcm, frames, packet, bytes);
    if (count < 0) return count;
    return count == bytes ? count : OPUS_INTERNAL_ERROR;
}
