#ifndef DAYLIGHT_INPUT_H
#define DAYLIGHT_INPUT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define DL_INPUT_KEY_DOWN 1
#define DL_INPUT_KEY_UP 2
#define DL_INPUT_ABSOLUTE 3
#define DL_INPUT_RELATIVE 4
#define DL_INPUT_BUTTON_DOWN 5
#define DL_INPUT_BUTTON_UP 6
#define DL_INPUT_VERTICAL 7
#define DL_INPUT_HORIZONTAL 8
#define DL_INPUT_TEXT 9

// Where the characters of a text payload start. They run to its end.
#define DL_INPUT_TEXT_OFFSET 8

// Keys use Win32 virtual keys. Modifier bits are Shift 1, Control 2,
// Alt 4, Meta 8 and extended key 16. Flag 1 means non-normalized.
// Button codes are left 1, middle 2, right 3, X1 4 and X2 5.
// Absolute coordinates start at the top left and include both maxima.
// Relative motion uses signed x/y deltas. Scroll uses y vertically and
// x horizontally, with 120 units per notch and positive x to the right.
// Text is valid UTF-8 without control characters or key codes. The caller
// reads it from the payload.
typedef struct {
    uint8_t kind, code, modifiers, flags;
    int16_t x, y, max_x, max_y;
} DLInput;

// Borrow just the authenticated 0x0206 control payload for this call.
// Unused fields are zero. Invalid or unsupported input clears out and
// returns false. The caller remains responsible for input authorization.
bool dl_input_parse(const uint8_t *data, size_t count, DLInput *out);

#endif
