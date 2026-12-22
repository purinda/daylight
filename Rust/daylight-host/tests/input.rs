use daylight_host::input::{InputEvent, InputKind, dl_input_parse};
use std::{mem::offset_of, ptr};

// Synthetic inner payloads, without the control packet header.
const KEY: [u8; 14] = [0, 0, 0, 10, 3, 0, 0, 0, 0, 0x0d, 0x80, 0x11, 0, 0];
const ABSOLUTE: [u8; 18] = [
    0, 0, 0, 14, 5, 0, 0, 0, 0x0e, 0xff, 8, 0x6f, 0, 0, 0x0e, 0xff, 8, 0x6f,
];
const RELATIVE: [u8; 12] = [0, 0, 0, 8, 7, 0, 0, 0, 0x80, 0, 0x7f, 0xff];
const BUTTON: [u8; 9] = [0, 0, 0, 5, 8, 0, 0, 0, 1];
const VERTICAL: [u8; 14] = [0, 0, 0, 10, 10, 0, 0, 0, 0xff, 0x88, 0xff, 0x88, 0, 0];
const HORIZONTAL: [u8; 10] = [0, 0, 0, 6, 1, 0, 0, 0x55, 0, 3];

#[test]
fn keys_keep_extended_and_normalization_flags_separate_from_vk() {
    let key = InputEvent::parse(&KEY).unwrap();
    assert!(key.kind == InputKind::KeyDown);
    assert_eq!((key.code, key.modifiers, key.flags), (0x0d, 0x11, 0));
    let mut plain = KEY;
    plain[4] = 4;
    plain[8..12].copy_from_slice(&[1, 0xa3, 0, 0x1f]);
    let key = InputEvent::parse(&plain).unwrap();
    assert!(key.kind == InputKind::KeyUp);
    assert_eq!((key.code, key.modifiers, key.flags), (0xa3, 0x1f, 1));
}

#[test]
fn pointer_preserves_both_edges_and_signed_deltas() {
    let edge = InputEvent::parse(&ABSOLUTE).unwrap();
    assert!(edge.kind == InputKind::Absolute);
    assert_eq!((edge.x, edge.y), (3839, 2159));
    assert_eq!((edge.max_x, edge.max_y), (3839, 2159));
    let mut origin = ABSOLUTE;
    origin[8..12].fill(0);
    let top_left = InputEvent::parse(&origin).unwrap();
    assert_eq!((top_left.x, top_left.y), (0, 0));

    let delta = InputEvent::parse(&RELATIVE).unwrap();
    assert!(delta.kind == InputKind::Relative);
    assert_eq!((delta.x, delta.y), (i16::MIN, i16::MAX));
    assert_eq!((delta.max_x, delta.max_y), (0, 0));
    for (magic, kind) in [(8, InputKind::ButtonDown), (9, InputKind::ButtonUp)] {
        for code in 1..=5 {
            let mut packet = BUTTON;
            packet[4] = magic;
            packet[8] = code;
            let event = InputEvent::parse(&packet).unwrap();
            assert!(event.kind == kind);
            assert_eq!(event.code, code);
        }
    }
}

#[test]
fn high_resolution_scroll_preserves_sign_and_axis() {
    let wheel = InputEvent::parse(&VERTICAL).unwrap();
    assert!(wheel.kind == InputKind::Vertical);
    assert_eq!((wheel.x, wheel.y), (0, -120));
    let trackpad = InputEvent::parse(&HORIZONTAL).unwrap();
    assert!(trackpad.kind == InputKind::Horizontal);
    assert_eq!((trackpad.x, trackpad.y), (3, 0));
}

#[test]
fn exact_sizes_are_required_even_when_the_declared_length_matches() {
    for valid in [
        &KEY[..],
        &ABSOLUTE,
        &RELATIVE,
        &BUTTON,
        &VERTICAL,
        &HORIZONTAL,
    ] {
        for size in 0..=19 {
            if size == valid.len() {
                continue;
            }
            let mut packet = valid.to_vec();
            packet.resize(size, 0);
            assert!(InputEvent::parse(&packet).is_none());
            if size >= 4 {
                packet[3] = size as u8 - 4;
                assert!(InputEvent::parse(&packet).is_none());
            }
        }
        for index in 0..8 {
            let mut packet = valid.to_vec();
            packet[index] ^= 0xff;
            assert!(InputEvent::parse(&packet).is_none());
        }
    }
    // Startup haptics and unknown extensions are never keys.
    for magic in [0x0d, 0xff] {
        assert!(InputEvent::parse(&[0, 0, 0, 6, magic, 0, 0, 0, 1, 0]).is_none());
    }
}

fn text(characters: &[u8]) -> Vec<u8> {
    let size = 4 + characters.len() as u32;
    [&size.to_be_bytes(), &[0x17, 0, 0, 0], characters].concat()
}

#[test]
fn text_takes_any_characters_that_type_something() {
    let longest = "a".repeat(248);
    for characters in [
        "a",
        "?",
        " ",
        "\u{e9}",
        "\u{1f468}\u{200d}\u{1f469}",
        "\u{f8ff}",
        &longest,
    ] {
        let event = InputEvent::parse(&text(characters.as_bytes())).unwrap();
        assert!(event.kind == InputKind::Text);
        assert!(
            event
                == InputEvent {
                    kind: InputKind::Text,
                    ..Default::default()
                }
        );
    }
}

#[test]
fn text_never_carries_control_characters_key_codes_or_broken_utf8() {
    // Return, Tab, Delete and Escape are keys. So are AppKit's arrows (F700).
    for characters in [
        "\r",
        "a\n",
        "\t",
        "\u{7f}",
        "\u{1b}",
        "\0",
        "\u{9b}",
        "\u{f700}",
        "a\u{f7ff}",
    ] {
        assert!(InputEvent::parse(&text(characters.as_bytes())).is_none());
    }
    for bytes in [
        &b"\xff"[..],
        b"\xc3",
        b"a\xe2\x82",
        b"\xed\xa0\x80",
        b"\xc0\x80",
    ] {
        assert!(InputEvent::parse(&text(bytes)).is_none());
    }
    assert!(InputEvent::parse(&text(b"")).is_none());
    assert!(InputEvent::parse(&text(&[b'a'; 249])).is_none());
    let mut short = text(b"ab");
    short[3] -= 1;
    assert!(InputEvent::parse(&short).is_none());
}

#[test]
fn rejects_reserved_bits_invalid_controls_and_out_of_bounds_motion() {
    fn invalid(original: &[u8], replacements: &[(usize, u8)]) {
        for &(i, value) in replacements {
            let mut packet = original.to_vec();
            packet[i] = value;
            assert!(InputEvent::parse(&packet).is_none());
        }
    }
    invalid(
        &KEY,
        &[
            (8, 2),
            (9, 0),
            (9, 255),
            (10, 1),
            (11, 32),
            (12, 1),
            (13, 1),
        ],
    );
    invalid(
        &ABSOLUTE,
        &[
            (8, 15),
            (10, 0xff),
            (11, 0x70),
            (13, 1),
            (14, 0xff),
            (16, 0x80),
        ],
    );
    let mut zero_range = ABSOLUTE;
    zero_range[8..16].fill(0);
    assert!(InputEvent::parse(&zero_range).is_none());
    invalid(&BUTTON, &[(8, 0), (8, 6)]);
    invalid(&VERTICAL, &[(10, 0), (13, 1)]);
    for mut packet in [RELATIVE.to_vec(), VERTICAL.to_vec(), HORIZONTAL.to_vec()] {
        packet[8..].fill(0);
        assert!(InputEvent::parse(&packet).is_none());
    }
}

#[test]
fn abi_clears_stale_events_and_checks_pointers_and_limits_before_borrowing() {
    assert_eq!(size_of::<InputEvent>(), 12);
    assert_eq!(offset_of!(InputEvent, x), 4);
    assert_eq!(offset_of!(InputEvent, max_y), 10);
    let mut out = InputEvent::default();
    // SAFETY: The test lends its buffers synchronously. Null pointers and
    // impossible lengths must be rejected before accessing the payload.
    unsafe {
        assert!(!dl_input_parse(KEY.as_ptr(), KEY.len(), ptr::null_mut()));
        for (data, count) in [
            (ptr::null(), KEY.len()),
            (KEY.as_ptr(), usize::MAX),
            (KEY.as_ptr(), KEY.len() - 1),
        ] {
            assert!(dl_input_parse(KEY.as_ptr(), KEY.len(), &mut out));
            assert_eq!(out.kind as u8, 1);
            assert!(!dl_input_parse(data, count, &mut out));
            assert!(out == InputEvent::default());
        }
        assert!(dl_input_parse(ABSOLUTE.as_ptr(), ABSOLUTE.len(), &mut out));
        assert!(dl_input_parse(BUTTON.as_ptr(), BUTTON.len(), &mut out));
        assert_eq!((out.kind as u8, out.code), (5, 1));
        assert_eq!((out.x, out.y, out.max_x, out.max_y), (0, 0, 0, 0));
    }
}
