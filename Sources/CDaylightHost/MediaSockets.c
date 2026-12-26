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
    in_addr_t peer_ip;
    in_port_t control_port;
    MediaChannel video;
    MediaChannel audio;
};

// A private adapter must never fall back to a public or wildcard bind,
// including when called directly across the C boundary.
static bool private_ipv4(uint32_t ip) {
    return ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8;
}

bool dl_media_local_valid(uint32_t local, uint32_t mask) {
    const uint32_t hosts = ~mask;
    // A contiguous subnet with at least two usable host addresses.
    if (!mask || hosts < 3 || (hosts & (hosts + 1)) != 0) return false;
    return private_ipv4(local) && (local & hosts) != 0 && (local & hosts) != hosts;
}

bool dl_media_route_valid(DLMediaRoute route) {
    if (route.interface_index == 0) return false;
    const uint32_t local = route.local_ipv4, peer = route.peer_ipv4;
    if (local == INADDR_LOOPBACK) return peer == INADDR_LOOPBACK;
    if (!dl_media_local_valid(local, route.netmask) || local == peer) return false;

    // The controller can be routed. Our own mask only tells us about the
    // network and broadcast addresses on the selected local link.
    const uint32_t first = peer >> 24;
    if (first == 0 || first == 127 || first >= 224) return false;
    const uint32_t mask = route.netmask, hosts = ~mask;
    return (local & mask) != (peer & mask) || ((peer & hosts) != 0 && (peer & hosts) != hosts);
}

static bool pin_interface(int fd, DLMediaRoute route) {
    return setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &route.interface_index, sizeof(route.interface_index)) == 0;
}

static struct sockaddr_in local_address(DLMediaRoute route) {
    return (struct sockaddr_in){
        .sin_len = sizeof(struct sockaddr_in),
        .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(route.local_ipv4)
    };
}

static bool open_channel(DLMediaRoute route, MediaChannel *ch, const char *token, uint16_t *port) {
    struct sockaddr_in addr = local_address(route);
    socklen_t size = sizeof(addr);
    memcpy(ch->token, token, sizeof(ch->token));
    ch->fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (ch->fd < 0 || !pin_interface(ch->fd, route) || fcntl(ch->fd, F_SETFL, O_NONBLOCK) == -1 ||
        bind(ch->fd, (struct sockaddr *)&addr, size) ||
        getsockname(ch->fd, (struct sockaddr *)&addr, &size)) return false;
    *port = ntohs(addr.sin_port);
    return *port != 0 && size == sizeof(addr) && addr.sin_family == AF_INET &&
           addr.sin_addr.s_addr == htonl(route.local_ipv4);
}

void dl_media_destroy(DLMedia *media) {
    if (!media) return;
    if (media->control) enet_host_destroy(media->control);
    if (media->video.fd >= 0) close(media->video.fd);
    if (media->audio.fd >= 0) close(media->audio.fd);
    free(media);
}

// The single ENet peer has an application-owned data slot, including
// before CONNECT. Filter datagrams before ENet can allocate the slot,
// reply to an unselected machine or change an established peer address.
static int ENET_CALLBACK filter_control(ENetHost *host, ENetEvent *event) {
    (void)event;
    const DLMedia *media = host->peers[0].data;
    const ENetAddress *from = &host->receivedPeerAddress;
    struct sockaddr_in src;
    if (!media || from->addressLength != sizeof(src)) return 1;
    memcpy(&src, &from->address, sizeof(src));
    if (src.sin_family != AF_INET || src.sin_addr.s_addr != media->peer_ip || !src.sin_port) return 1;
    return media->control_port && src.sin_port != media->control_port;
}

DLMedia *dl_media_create(DLMediaRoute route, const char *audio_token, const char *video_token,
                         uint32_t connect_token, DLMediaPorts *ports) {
    if (!dl_media_route_valid(route) || !ports || !audio_token || !video_token ||
        strlen(audio_token) != 16 || strlen(video_token) != 16 || !connect_token) return NULL;
    DLMedia *media = calloc(1, sizeof(*media));
    if (!media) return NULL;
    media->video.fd = media->audio.fd = -1;
    media->connect_token = connect_token;
    media->peer_ip = htonl(route.peer_ipv4);
    ENetAddress address = {0};
    struct sockaddr_in addr = local_address(route);
    address.addressLength = sizeof(addr);
    memcpy(&address.address, &addr, sizeof(addr));
    // The pinned Moonlight fork has its own address ABI. Keep it encapsulated.
    media->control = enet_host_create(AF_INET, &address, 1, 48, 0, 0);
    if (!media->control || !pin_interface(media->control->socket, route) ||
        !open_channel(route, &media->audio, audio_token, &ports->audio) ||
        !open_channel(route, &media->video, video_token, &ports->video)) {
        dl_media_destroy(media);
        return NULL;
    }
    media->control->peers[0].data = media;
    media->control->intercept = filter_control;
    media->control->maximumPacketSize = 16 * 1024;
    media->control->maximumWaitingData = 256 * 1024;
    memcpy(&addr, &media->control->address.address, sizeof(addr));
    ports->control = ntohs(addr.sin_port);
    if (!ports->control || addr.sin_addr.s_addr != htonl(route.local_ipv4)) {
        dl_media_destroy(media);
        return NULL;
    }
    return media;
}

static void poll_probe(MediaChannel *ch, in_addr_t peer_ip) {
    // The extra byte prevents a longer datagram being treated as a valid ping.
    uint8_t packet[21];
    for (int i = 0; i < 8; ++i) {
        struct sockaddr_in src = {0};
        socklen_t length = sizeof(src);
        ssize_t n = recvfrom(ch->fd, packet, sizeof(packet), 0, (struct sockaddr *)&src, &length);
        if (n < 0) return;
        if (!ch->target.sin_port && n == 20 && src.sin_family == AF_INET &&
            length == sizeof(src) && src.sin_port && src.sin_addr.s_addr == peer_ip &&
            timingsafe_bcmp(ch->token, packet, sizeof(ch->token)) == 0) {
            ch->target = src;
        }
    }
}

int dl_media_poll(DLMedia *media, uint8_t *control, size_t capacity) {
    if (!media || !control) return -1;
    poll_probe(&media->video, media->peer_ip);
    poll_probe(&media->audio, media->peer_ip);
    ENetEvent event;
    for (int i = 0; i < 16; ++i) {
        int result = enet_host_service(media->control, &event, 0);
        if (result <= 0) return result;
        switch (event.type) {
            case ENET_EVENT_TYPE_CONNECT:
                if (event.data == media->connect_token && !media->peer) {
                    struct sockaddr_in source;
                    memcpy(&source, &event.peer->address.address, sizeof(source));
                    media->control_port = source.sin_port;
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

bool dl_media_terminate(DLMedia *media, const uint8_t *record, size_t size) {
    if (!media || !media->peer || !record || !size || size > 1024) return false;
    ENetPacket *packet = enet_packet_create(record, size, ENET_PACKET_FLAG_RELIABLE);
    if (!packet) return false;
    // ENet owns the packet only after a successful enqueue. Channel zero
    // is the generic GameStream control channel.
    if (enet_peer_send(media->peer, 0, packet) < 0) {
        enet_packet_destroy(packet);
        return false;
    }
    enet_host_flush(media->control);
    return true;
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
enum { stereo_bitrate = 192000, compact_bitrate = 64000 };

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

bool dl_opus_set_compact(DLOpusEncoder *encoder, bool compact) {
    if (!encoder) return false;
    const int rate = compact ? compact_bitrate : stereo_bitrate;
    // At 40 bytes per 5 ms, full-band allocation can starve one stereo channel.
    // Limit the compact stream to 8 kHz audio without changing the sample clock.
    const int band = compact ? OPUS_BANDWIDTH_WIDEBAND : OPUS_BANDWIDTH_FULLBAND;
    return opus_encoder_ctl(encoder, OPUS_SET_MAX_BANDWIDTH(band)) == OPUS_OK &&
           opus_encoder_ctl(encoder, OPUS_SET_BITRATE(rate)) == OPUS_OK &&
           opus_encoder_ctl(encoder, OPUS_SET_VBR(compact ? 1 : 0)) == OPUS_OK;
}

static int encode_stereo(DLOpusEncoder *encoder, const float *pcm, size_t samples,
                         uint8_t *packet, size_t capacity, bool compact) {
    if (!encoder || !pcm || !packet || (samples != 480 && samples != 960)) return OPUS_BAD_ARG;
    const int frames = (int)samples / 2;
    const int bytes = (compact ? compact_bitrate : stereo_bitrate) * frames / (48000 * 8);
    if (capacity < (size_t)bytes) return OPUS_BUFFER_TOO_SMALL;
    for (size_t i = 0; i < samples; ++i) {
        if (!isfinite(pcm[i])) return OPUS_BAD_ARG;
    }
    int count = opus_encode_float(encoder, pcm, frames, packet, bytes);
    if (count < 0 || compact) return count;
    return count == bytes ? count : OPUS_INTERNAL_ERROR;
}

int dl_opus_encode(DLOpusEncoder *encoder, const float *pcm, size_t samples,
                   uint8_t *packet, size_t capacity) {
    return encode_stereo(encoder, pcm, samples, packet, capacity, false);
}

int dl_opus_encode_compact(DLOpusEncoder *encoder, const float *pcm, size_t samples,
                           uint8_t *packet, size_t capacity) {
    if (samples != 480) return OPUS_BAD_ARG;
    return encode_stereo(encoder, pcm, samples, packet, capacity, true);
}
