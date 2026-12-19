#ifndef DAYLIGHT_HOST_H
#define DAYLIGHT_HOST_H
#include "DLInput.h"
#include "DLMedia.h"
#include "DLVideo.h"
#include "DLSharing.h"

#include <stdbool.h>
#include <stdint.h>

// A single owner must serialise all access, including destruction.
typedef struct DLHost DLHost;

#define DL_HOST_STOPPED 0
#define DL_HOST_AVAILABLE 1
#define DL_HOST_IN_SESSION 2

DLHost *daylight_host_create(void);
bool daylight_host_start(DLHost *host);
uint8_t daylight_host_status(const DLHost *host);
void daylight_host_stop(DLHost *host);
// Consumes the handle. Stop and destroy both tolerate null.
void daylight_host_destroy(DLHost *host);

// All arguments are borrowed for the call. ID is 16 UUID bytes in network order.
bool daylight_host_configure(DLHost *host, const uint8_t *id, const char *name, uint16_t https_port);

// Only pass a SHA-256 fingerprint after the TLS adapter authenticated the
// paired certificate. A null peer always represents an anonymous request.
typedef struct {
    const uint8_t *peer;
    const char *path;
    const char *app_id;
    const char *mode;
    const char *key;
    const char *key_id;
    uint16_t loopback_rtsp_port;
} DLControlRequest;

// Only a successful launch or resume fills these fields. Keep in memory only.
typedef struct {
    uint16_t width, height, fps;
    uint8_t key[16], iv[16];
} DLStreamLaunch;

// Free a non-null returned XML string once with daylight_host_free_response.
char *daylight_host_control(DLHost *host, const DLControlRequest *request, DLStreamLaunch *launch);
void daylight_host_free_response(char *response);
bool daylight_host_revoke(DLHost *host, const uint8_t *peer);

// Swift lends these strings for one call. Keep each pointer inside that scope.
static inline char *DLHostRespond(DLHost *host, const uint8_t *peer, const char *path,
                                  const char *app_id, const char *mode, const char *key,
                                  const char *key_id, uint16_t loopback_rtsp_port,
                                  DLStreamLaunch *launch) {
    DLControlRequest request = {peer, path, app_id, mode, key, key_id, loopback_rtsp_port};
    return daylight_host_control(host, &request, launch);
}

#endif
