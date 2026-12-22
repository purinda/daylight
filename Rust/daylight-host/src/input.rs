//! Decode a single authenticated GameStream input payload (control type
//! 0x0206). Session authorization and native event delivery stay in the host.

use std::{slice, str};

#[repr(u8)]
#[derive(Clone, Copy, Default, Eq, PartialEq)]
pub enum InputKind {
    #[default]
    None = 0,
    KeyDown = 1,
    KeyUp = 2,
    Absolute = 3,
    Relative = 4,
    ButtonDown = 5,
    ButtonUp = 6,
    Vertical = 7,
    Horizontal = 8,
    Text = 9,
}

/// Matches DLInput.h. Input data is deliberately excluded from debug logs.
#[repr(C)]
#[derive(Default, Eq, PartialEq)]
pub struct InputEvent {
    pub kind: InputKind,
    pub code: u8,
    pub modifiers: u8,
    pub flags: u8,
    pub x: i16,
    pub y: i16,
    pub max_x: i16,
    pub max_y: i16,
}

const KEY_DOWN: u32 = 0x03;
const KEY_UP: u32 = 0x04;
const ABSOLUTE: u32 = 0x05;
const RELATIVE: u32 = 0x07;
const BUTTON_DOWN: u32 = 0x08;
const BUTTON_UP: u32 = 0x09;
const VERTICAL: u32 = 0x0a;
const HORIZONTAL: u32 = 0x5500_0001;
const TEXT: u32 = 0x17;
/// The most the direct connection carries. Only text is longer than 18.
const SIZES: std::ops::RangeInclusive<usize> = 9..=256;

/// Text types characters and never stands for a key. AppKit gives arrows
/// and function keys the private characters from U+F700.
fn is_typed(character: char) -> bool {
    !character.is_control() && !('\u{f700}'..='\u{f7ff}').contains(&character)
}

impl InputEvent {
    /// Unsupported input (including the startup haptics request) and
    /// malformed packets never produce an event.
    pub fn parse(data: &[u8]) -> Option<Self> {
        if !SIZES.contains(&data.len()) {
            return None;
        }
        // The length excludes itself. The discriminator is little-endian
        // even though lengths and pointer fields are big-endian.
        let size = u32::from_be_bytes(data[..4].try_into().ok()?);
        if size as usize != data.len() - 4 {
            return None;
        }
        let magic = u32::from_le_bytes(data[4..8].try_into().ok()?);
        let body = &data[8..];
        let word = |i: usize| i16::from_be_bytes([body[i], body[i + 1]]);
        let mut event = Self::default();
        event.kind = match (magic, body.len()) {
            (KEY_DOWN | KEY_UP, 6) => {
                // Daylight sends VK | 0x8000. Some clients send plain VK.
                let &[
                    flags @ 0..=1,
                    code @ 1..=254,
                    0 | 0x80,
                    modifiers @ 0..=31,
                    0,
                    0,
                ] = body
                else {
                    return None;
                };
                event.flags = flags;
                event.code = code;
                event.modifiers = modifiers;
                if magic == KEY_DOWN {
                    InputKind::KeyDown
                } else {
                    InputKind::KeyUp
                }
            }
            (ABSOLUTE, 10) => {
                // The client has already subtracted one from each extent.
                event.x = word(0);
                event.y = word(2);
                event.max_x = word(6);
                event.max_y = word(8);
                if word(4) != 0
                    || event.max_x <= 0
                    || event.max_y <= 0
                    || !(0..=event.max_x).contains(&event.x)
                    || !(0..=event.max_y).contains(&event.y)
                {
                    return None;
                }
                InputKind::Absolute
            }
            (RELATIVE, 4) => {
                event.x = word(0);
                event.y = word(2);
                if event.x == 0 && event.y == 0 {
                    return None;
                }
                InputKind::Relative
            }
            (BUTTON_DOWN | BUTTON_UP, 1) if (1..=5).contains(&body[0]) => {
                event.code = body[0];
                if magic == BUTTON_DOWN {
                    InputKind::ButtonDown
                } else {
                    InputKind::ButtonUp
                }
            }
            (VERTICAL, 6) if word(0) != 0 && word(0) == word(2) && word(4) == 0 => {
                event.y = word(0);
                InputKind::Vertical
            }
            (HORIZONTAL, 2) if word(0) != 0 => {
                event.x = word(0);
                InputKind::Horizontal
            }
            (TEXT, 1..) if str::from_utf8(body).is_ok_and(|text| text.chars().all(is_typed)) => {
                InputKind::Text
            }
            _ => return None,
        };
        Some(event)
    }
}

/// # Safety
/// Supply null or a writable, aligned DLInput output. For counts in 9..=256,
/// data must be null or readable for count bytes. Other counts are rejected
/// before reading data. Both pointers are borrowed for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_input_parse(
    data: *const u8,
    count: usize,
    out: *mut InputEvent,
) -> bool {
    if out.is_null() {
        return false;
    }
    let event = if data.is_null() || !SIZES.contains(&count) {
        None
    } else {
        // SAFETY: The caller lends the bounded buffer until parsing ends.
        InputEvent::parse(unsafe { slice::from_raw_parts(data, count) })
    };
    let valid = event.is_some();
    // SAFETY: The caller owns a writable slot, possibly uninitialized.
    unsafe { out.write(event.unwrap_or_default()) };
    valid
}
