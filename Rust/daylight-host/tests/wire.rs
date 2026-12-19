use daylight_host::wire::{MAX_CHUNK, MAX_FILE, MAX_NAME, MAX_TEXT, Message};
use std::io::ErrorKind;

#[test]
fn frames_are_delimited_and_all_truncated_prefixes_fail() {
    let frames = [
        Message::Clipboard {
            sequence: 42,
            text: "A\r\n🌍".into(),
        },
        Message::Offer {
            id: 1,
            name: "Résumé.md".into(),
            size: MAX_FILE,
        },
        Message::Accept { id: 1 },
        Message::Decline { id: 2 },
        Message::Chunk {
            id: 1,
            offset: 12,
            bytes: vec![0, 1, 255],
        },
        Message::Finish {
            id: 1,
            digest: [7; 32],
        },
        Message::Committed { id: 1 },
        Message::Cancel {
            id: 1,
            by_sender: true,
        },
        Message::Cancel {
            id: 1,
            by_sender: false,
        },
    ];
    let mut stream = Vec::new();
    for frame in &frames {
        let bytes = frame.encode().unwrap();
        for cut in 0..bytes.len() {
            assert!(Message::read_from(&bytes[..cut]).is_err());
        }
        stream.extend(bytes);
    }
    let mut stream = stream.as_slice();
    for frame in frames {
        assert!(Message::read_from(&mut stream).unwrap() == frame);
    }
    assert!(stream.is_empty());
}

#[test]
fn fixed_wire_example_and_invalid_headers() {
    let frame = Message::Clipboard {
        sequence: 257,
        text: "☀".into(),
    };
    let bytes = frame.encode().unwrap();
    assert_eq!(
        bytes,
        [1, 1, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 1, 1, 0xe2, 0x98, 0x80]
    );
    for (index, bad) in [(0, 2), (1, 255), (2, 255), (14, 255)] {
        let mut corrupt = bytes.clone();
        corrupt[index] = bad;
        let err = Message::read_from(corrupt.as_slice()).err().unwrap();
        assert_eq!(err.kind(), ErrorKind::InvalidData);
    }
    // A bogus declared length must fail before trying to read any payload.
    for kind in 0..=255 {
        let mut header = [255u8; 14];
        header[0] = 1;
        header[1] = kind;
        let err = Message::read_from(&header[..]).err().unwrap();
        assert_eq!(err.kind(), ErrorKind::InvalidData);
    }
}

#[test]
fn enforce_limits_on_both_sides() {
    for extra in 0..=1 {
        let messages = [
            Message::Clipboard {
                sequence: 1,
                text: "a".repeat(MAX_TEXT + extra),
            },
            Message::Chunk {
                id: 1,
                bytes: vec![0; MAX_CHUNK + extra],
                offset: 0,
            },
            Message::Offer {
                id: 1,
                name: "x".repeat(MAX_NAME + extra),
                size: 0,
            },
        ];
        for msg in messages {
            if extra == 0 {
                assert!(Message::read_from(msg.encode().unwrap().as_slice()).unwrap() == msg);
            } else {
                assert!(msg.encode().is_err());
            }
        }
    }
    assert!(Message::Accept { id: 0 }.encode().is_err());
}
