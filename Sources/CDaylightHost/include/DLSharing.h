#ifndef DAYLIGHT_SHARING_H
#define DAYLIGHT_SHARING_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct DLHost;
typedef struct DLSharing DLSharing;

// Each endpoint grants clipboard send (1), receive (2), file send (4)
// and receive (8) from its own perspective. Only matched directions apply.
// A host requires an authenticated 32-byte SHA-256 peer fingerprint and a
// live launch. A client passes both pointers as null. Bind once per launch.
DLSharing *dl_sharing_create(struct DLHost *host, const uint8_t *peer_sha256,
                             uint8_t local, uint8_t remote);

// Check effective local grants before reading or writing user data.
// A stale, revoked or unbound handle has no effective permissions.
uint8_t dl_sharing_permissions(struct DLHost *host, DLSharing *sharing);

// Serial calls on the same owner as host. Destroy each handle once before
// destroying its host. Pass null host for every client operation.
void dl_sharing_destroy(struct DLHost *host, DLSharing *sharing);

// Synchronous borrowed bytes. Copy before returning. Never re-enter either
// handle from this callback. Empty data can be null. Kind 0 is an outbound
// frame with the assigned ID. Kinds 1 through 9 are received events.
// Kind 11 means an in-flight message needs no action. Continue reading.
// Kind 12 is transfer progress (id, cumulative offset). A paused sender can
// continue when both this event and its last local send have completed.
typedef void (*DLSharingResult)(void *context, uint8_t kind, uint64_t id, uint64_t value,
                                const uint8_t *data, size_t count);

// Operation 0 receives one complete inner frame. Apply only after verifying
// the session and opening the encrypted channel. Close on receive failure.
// Send 1 text (value = change count), 2 offer (value = file size, data = name),
// 3 accept, 4 decline, 5 chunk (data = bytes), 6 finish, 7 committed,
// 8 cancel as sender, 9 cancel as receiver. Supply a transfer ID for 3..9.
// Send 5 returns value 1 if the sender must pause for peer progress.
// Receive 5 returns the chunk offset in value. Receive 6 means verified.
// Operation 12 reports completed file writes (id, cumulative offset). Call
// once for each 256 KiB boundary crossed. The protocol window is 512 KiB.
// Operation 10 records a successful remote pasteboard write (value = change
// count) without a callback. Pass zero for all unused numeric arguments.
bool dl_sharing_apply(struct DLHost *host, DLSharing *sharing, uint8_t operation,
                      uint64_t id, uint64_t value, const uint8_t *data, size_t count,
                      void *context, DLSharingResult result);

#endif
