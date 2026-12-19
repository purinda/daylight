#ifndef DAYLIGHT_HOST_H
#define DAYLIGHT_HOST_H

#include <stdbool.h>
#include <stdint.h>

// A single owner must serialise all access, including destruction.
// No calls start network listeners or capture services at this stage.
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

#endif
