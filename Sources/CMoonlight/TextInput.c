#include "CMoonlight.h"
#include <pthread.h>

// The Moonlight input queue is process-global. Serialize the session check
// and the short copy into that queue with termination and stop. The sender
// must not wait for network I/O or reenter stream lifecycle callbacks.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static DLTextSender enqueue;
static uint64_t generation;

void DLSetTextSender(DLTextSender sender) {
    pthread_mutex_lock(&lock);
    if (sender) generation++;
    enqueue = sender;
    pthread_mutex_unlock(&lock);
}

uint64_t DLCurrentTextSession(void) {
    pthread_mutex_lock(&lock);
    uint64_t current = enqueue ? generation : 0;
    pthread_mutex_unlock(&lock);
    return current;
}

bool DLWithTextSession(uint64_t session, void (^ __attribute__((noescape)) enqueueKeys)(void)) {
    pthread_mutex_lock(&lock);
    bool active = enqueue && generation == session && enqueueKeys;
    if (active) enqueueKeys();
    pthread_mutex_unlock(&lock);
    return active;
}

bool DLQueueText(uint64_t session, const char *bytes, unsigned int length) {
    if (!session || !bytes || !length || length > 32768) return false;
    pthread_mutex_lock(&lock);
    bool accepted = session == generation && enqueue && enqueue(bytes, length) == 0;
    pthread_mutex_unlock(&lock);
    return accepted;
}
