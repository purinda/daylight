#ifndef DAYLIGHT_CONTACTS_GUARD_H
#define DAYLIGHT_CONTACTS_GUARD_H

#include <stdbool.h>

// Whether this test process is kept from opening the user's Contacts.
bool contacts_guard_active(void);

#endif
