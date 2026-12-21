#include "ContactsGuard.h"
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdlib.h>

// XCTest lists every Objective-C class to find the test cases, which makes
// the runtime set up each class in every loaded system framework. One in
// ContactsUICore, which AuthenticationServices loads for Sign in with
// Apple, messages CNContactStore as it is set up. That class's first use
// opens the user's address book in the background, even when no test runs.
//
// Daylight never uses Contacts, so its test processes drop that first-use
// step. This runs as the test bundle loads, before XCTest lists the
// classes. The app doesn't include this target.
static void skip_first_use(id self, SEL command) {}

static Method first_use(void) {
    Class store = objc_getClass("CNContactStore");
    if (!store) return NULL;
    // Copying the list doesn't message the class, which would open Contacts.
    unsigned int count = 0;
    Method *methods = class_copyMethodList(object_getClass((id)store), &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel_registerName("initialize")) found = methods[i];
    }
    free(methods);
    return found;
}

__attribute__((constructor)) static void install(void) {
    Method method = first_use();
    if (method) method_setImplementation(method, (IMP)skip_first_use);
}

bool contacts_guard_active(void) {
    Method method = first_use();
    return !method || method_getImplementation(method) == (IMP)skip_first_use;
}
