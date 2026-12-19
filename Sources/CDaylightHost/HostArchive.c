#include "CDaylightHost.h"
// SwiftPM tracks C includes but does not track changes to a linked archive.
// The preparation script changes this header when the Rust output changes.
#include "../../.build/daylight-host/archive.h"
_Static_assert(sizeof(DAYLIGHT_HOST_ARCHIVE_SHA256) == 65, "Missing Rust archive digest");
