#include "CMoonlight.h"

static void discardLog(const char *format, ...) {}

// The core falls back to stdout. Set this once before any pairing or stream
// operation, since changing the global callback during use is unsafe.
__attribute__((constructor))
static void configureLogging(void) {
    LiSetLoggingCallback(discardLog);
}
