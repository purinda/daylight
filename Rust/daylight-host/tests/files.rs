use daylight_host::files::{Direction, FileError, FileEvent, Files};
use daylight_host::wire::{MAX_CHUNK, MAX_FILE, MAX_NAME, Message};
use daylight_host::{Directions, Host, PeerId, Permissions, SessionKey};

fn endpoint(send: bool, receive: bool) -> (Host, SessionKey) {
    let mut host = Host::default();
    host.start().unwrap();
    let local = Permissions {
        files: Directions { send, receive },
        ..Permissions::default()
    };
    let peer = Permissions {
        files: Directions {
            send: true,
            receive: true,
        },
        ..Permissions::default()
    };
    let key = host.admit(PeerId([1; 32]), local, Some(peer)).unwrap();
    (host, key)
}

fn deliver(to: &mut Files, message: Message) -> FileEvent {
    let frame = message.encode().unwrap();
    to.receive(Message::read_from(&frame[..]).unwrap()).unwrap()
}

fn offer(id: u64, size: u64) -> Message {
    Message::Offer {
        id,
        name: "draft.md".into(),
        size,
    }
}

#[test]
fn simultaneous_transfers_wait_for_consent_and_receiver_commit() {
    let (mut a, ka) = endpoint(true, true);
    let (mut b, kb) = endpoint(true, true);
    let a = a.sharing(&ka).unwrap().files();
    let b = b.sharing(&kb).unwrap().files();
    let length = MAX_CHUNK as u64 + 1;
    assert!(matches!(deliver(b, a.offer("写真.jpg", length).unwrap()),
        FileEvent::Offered { id: 1, name, size } if name == "写真.jpg" && size == length));
    deliver(a, b.offer("empty", 0).unwrap());
    assert_eq!(
        a.chunk(1, vec![1]).err(),
        Some(FileError::UnexpectedMessage)
    );
    assert_eq!(a.offer("next", 0).err(), Some(FileError::Busy));
    assert!(matches!(
        deliver(a, b.accept(1).unwrap()),
        FileEvent::Accepted { id: 1 }
    ));
    deliver(b, a.accept(1).unwrap());
    assert!(
        matches!(deliver(b, a.chunk(1, vec![7; MAX_CHUNK]).unwrap()),
        FileEvent::Chunk { id: 1, offset: 0, bytes } if bytes == vec![7; MAX_CHUNK])
    );
    assert!(matches!(
        deliver(a, b.finish(1).unwrap()),
        FileEvent::Verified { id: 1 }
    ));
    assert!(matches!(
        deliver(b, a.committed(1).unwrap()),
        FileEvent::Committed { id: 1 }
    ));
    assert!(matches!(deliver(b, a.chunk(1, vec![8]).unwrap()),
        FileEvent::Chunk { offset, bytes, .. } if offset == MAX_CHUNK as u64 && bytes == [8]));
    assert_eq!(b.committed(1).err(), Some(FileError::UnexpectedMessage));
    assert!(matches!(
        deliver(b, a.finish(1).unwrap()),
        FileEvent::Verified { id: 1 }
    ));
    assert_eq!(a.offer("next", 0).err(), Some(FileError::Busy));
    assert!(matches!(
        deliver(a, b.committed(1).unwrap()),
        FileEvent::Committed { id: 1 }
    ));
    assert!(matches!(
        a.offer("next", 0),
        Ok(Message::Offer { id: 2, .. })
    ));
}

#[test]
fn cancellation_is_directional_and_ids_are_never_reused() {
    let (mut a, ka) = endpoint(true, true);
    let (mut b, kb) = endpoint(true, true);
    let a = a.sharing(&ka).unwrap().files();
    let b = b.sharing(&kb).unwrap().files();
    deliver(a, b.offer("a", 0).unwrap());
    deliver(b, a.offer("b", 1).unwrap());
    deliver(a, b.accept(1).unwrap());
    assert!(matches!(
        deliver(b, a.cancel(1, Direction::Send).unwrap()),
        FileEvent::Cancelled {
            id: 1,
            direction: Direction::Receive
        }
    ));
    assert_eq!(b.receive(offer(1, 1)).err(), Some(FileError::StaleId));
    assert!(matches!(
        deliver(b, a.cancel(1, Direction::Receive).unwrap()),
        FileEvent::Cancelled {
            id: 1,
            direction: Direction::Send
        }
    ));
    deliver(b, a.offer("again", 0).unwrap());
    assert_eq!(b.accept(1).err(), Some(FileError::StaleId));
    assert!(matches!(
        deliver(a, b.decline(2).unwrap()),
        FileEvent::Declined { id: 2 }
    ));
    assert_eq!(a.finish(2).err(), Some(FileError::StaleId));
}

#[test]
fn direction_name_and_size_limits_apply_at_both_ends() {
    let (mut a, ka) = endpoint(true, false);
    let (mut b, kb) = endpoint(false, true);
    let a = a.sharing(&ka).unwrap().files();
    let b = b.sharing(&kb).unwrap().files();
    assert_eq!(a.receive(offer(1, 1)).err(), Some(FileError::Denied));
    assert_eq!(b.offer("draft", 1).err(), Some(FileError::Denied));
    for name in [
        "",
        ".",
        "..",
        "a/b",
        "a\\b",
        "a:b",
        "x\0",
        "a\u{202e}gpj",
        " a",
        &"é".repeat(MAX_NAME),
    ] {
        assert_eq!(a.offer(name, 0).err(), Some(FileError::InvalidName));
        assert_eq!(
            b.receive(Message::Offer {
                id: 1,
                name: name.into(),
                size: 0
            })
            .err(),
            Some(FileError::InvalidName)
        );
    }
    assert_eq!(
        a.offer("draft", MAX_FILE + 1).err(),
        Some(FileError::TooLarge)
    );
    assert_eq!(
        b.receive(offer(1, u64::MAX)).err(),
        Some(FileError::TooLarge)
    );
    deliver(b, a.offer(&"a".repeat(MAX_NAME), MAX_FILE).unwrap());
    deliver(a, b.accept(1).unwrap());
    assert_eq!(a.finish(1).err(), Some(FileError::Truncated));
}

#[test]
fn malformed_data_aborts_the_transfer() {
    let (mut host, key) = endpoint(false, true);
    let files = host.sharing(&key).unwrap().files();
    for (index, (offset, bytes)) in [
        (0, vec![]),
        (1, vec![1]),
        (0, vec![1, 2]),
        (0, vec![0; MAX_CHUNK + 1]),
    ]
    .into_iter()
    .enumerate()
    {
        let id = index as u64 + 1;
        let size = if bytes.len() > MAX_CHUNK { MAX_FILE } else { 1 };
        files.receive(offer(id, size)).unwrap();
        files.accept(id).unwrap();
        assert_eq!(
            files.receive(Message::Chunk { id, offset, bytes }).err(),
            Some(FileError::InvalidChunk)
        );
        assert_eq!(files.committed(id).err(), Some(FileError::StaleId));
    }
    for (id, expected) in [(5, FileError::Truncated), (6, FileError::DigestMismatch)] {
        files.receive(offer(id, 1)).unwrap();
        files.accept(id).unwrap();
        if id == 6 {
            files
                .receive(Message::Chunk {
                    id,
                    offset: 0,
                    bytes: vec![1],
                })
                .unwrap();
        }
        assert_eq!(
            files
                .receive(Message::Finish {
                    id,
                    digest: [0; 32]
                })
                .err(),
            Some(expected)
        );
        assert_eq!(files.committed(id).err(), Some(FileError::StaleId));
    }
}

#[test]
fn finish_hashes_the_complete_stream_across_chunk_boundaries() {
    let (mut host, key) = endpoint(true, false);
    let files = host.sharing(&key).unwrap().files();
    files.offer("letters.txt", 3).unwrap();
    files.receive(Message::Accept { id: 1 }).unwrap();
    files.chunk(1, b"a".to_vec()).unwrap();
    files.chunk(1, b"bc".to_vec()).unwrap();
    let Message::Finish { digest, .. } = files.finish(1).unwrap() else {
        panic!("expected a finish message");
    };
    // SHA-256("abc")
    assert_eq!(
        digest,
        [
            0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae,
            0x22, 0x23, 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61,
            0xf2, 0x00, 0x15, 0xad,
        ]
    );
}

#[test]
fn simultaneous_cancellation_and_late_commit_are_consumed_once() {
    let (mut a, ka) = endpoint(true, true);
    let (mut b, kb) = endpoint(true, true);
    let a = a.sharing(&ka).unwrap().files();
    let b = b.sharing(&kb).unwrap().files();

    deliver(b, a.offer("cross", 2).unwrap());
    let accept = b.accept(1).unwrap();
    let stop_sending = a.cancel(1, Direction::Send).unwrap();
    let stop_receiving = b.cancel(1, Direction::Receive).unwrap();
    assert!(matches!(deliver(a, accept), FileEvent::Ignored { id: 1 }));
    assert!(matches!(
        deliver(a, stop_receiving),
        FileEvent::Ignored { id: 1 }
    ));
    assert!(matches!(
        deliver(b, stop_sending),
        FileEvent::Ignored { id: 1 }
    ));
    assert_eq!(
        a.receive(Message::Accept { id: 1 }).err(),
        Some(FileError::StaleId)
    );

    deliver(b, a.offer("complete", 0).unwrap());
    deliver(a, b.accept(2).unwrap());
    deliver(b, a.finish(2).unwrap());
    let receipt = b.committed(2).unwrap();
    let cancellation = a.cancel(2, Direction::Send).unwrap();
    assert!(matches!(
        deliver(b, cancellation),
        FileEvent::Ignored { id: 2 }
    ));
    assert!(matches!(deliver(a, receipt), FileEvent::Ignored { id: 2 }));
    assert_eq!(
        a.receive(Message::Committed { id: 2 }).err(),
        Some(FileError::StaleId)
    );
    assert_eq!(b.receive(offer(2, 0)).err(), Some(FileError::StaleId));
}

#[test]
fn cancelled_transfers_still_reject_invalid_phase_offset_and_digest() {
    let (mut host, key) = endpoint(true, true);
    let files = host.sharing(&key).unwrap().files();
    files.receive(offer(1, 1)).unwrap();
    files.cancel(1, Direction::Receive).unwrap();
    let chunk = |id, offset| Message::Chunk {
        id,
        offset,
        bytes: vec![12],
    };
    assert_eq!(
        files.receive(chunk(1, 0)).err(),
        Some(FileError::UnexpectedMessage)
    );

    files.receive(offer(2, 1)).unwrap();
    files.accept(2).unwrap();
    files.cancel(2, Direction::Receive).unwrap();
    assert_eq!(files.receive(chunk(1, 0)).err(), Some(FileError::StaleId));
    assert_eq!(
        files.receive(chunk(2, 1)).err(),
        Some(FileError::InvalidChunk)
    );

    files.receive(offer(3, 1)).unwrap();
    files.accept(3).unwrap();
    files.cancel(3, Direction::Receive).unwrap();
    assert!(matches!(
        files.receive(chunk(3, 0)),
        Ok(FileEvent::Ignored { id: 3 })
    ));
    assert_eq!(
        files
            .receive(Message::Finish {
                id: 3,
                digest: [0; 32]
            })
            .err(),
        Some(FileError::DigestMismatch),
    );

    files.offer("out", 1).unwrap();
    files.cancel(1, Direction::Send).unwrap();
    assert_eq!(
        files.receive(Message::Committed { id: 1 }).err(),
        Some(FileError::UnexpectedMessage)
    );
    assert!(matches!(
        files.receive(Message::Accept { id: 1 }),
        Ok(FileEvent::Ignored { id: 1 })
    ));
    assert_eq!(
        files.receive(Message::Accept { id: 1 }).err(),
        Some(FileError::UnexpectedMessage)
    );
}

#[test]
fn a_full_window_blocks_more_data_and_needs_a_full_chunk_to_resume() {
    let (mut host, key) = endpoint(true, true);
    let files = host.sharing(&key).unwrap().files();
    files.offer("bulk", MAX_FILE).unwrap();
    files.receive(Message::Accept { id: 1 }).unwrap();
    let chunk = MAX_CHUNK as u64;
    // The receiver can report early or partial progress. It must never
    // wake the file reader while a full read would still overflow.
    for _ in 0..7 {
        files.chunk(1, vec![0; MAX_CHUNK]).unwrap();
        assert!(!files.paused(1).unwrap());
    }
    files.chunk(1, vec![1]).unwrap();
    assert!(files.paused(1).unwrap());
    files.chunk(1, vec![2; MAX_CHUNK - 1]).unwrap();
    assert_eq!(files.chunk(1, vec![3]).err(), Some(FileError::NoCredit));
    let progress = |offset| Message::Progress { id: 1, offset };
    assert!(matches!(
        deliver(files, progress(chunk - 1)),
        FileEvent::Ignored { id: 1 }
    ));
    assert!(files.paused(1).unwrap());
    assert_eq!(
        files.chunk(1, vec![4; MAX_CHUNK]).err(),
        Some(FileError::NoCredit)
    );
    assert!(
        matches!(deliver(files, progress(chunk)), FileEvent::Progress { id: 1, offset } if offset == chunk)
    );
    assert!(!files.paused(1).unwrap());
    assert!(
        matches!(files.chunk(1, vec![4; MAX_CHUNK]), Ok(Message::Chunk { offset, .. }) if offset == 8 * chunk)
    );
    assert!(files.paused(1).unwrap());
}

#[test]
fn progress_only_acknowledges_more_written_bytes_in_the_correct_direction() {
    let (mut sender, sk) = endpoint(true, false);
    let (mut receiver, rk) = endpoint(false, true);
    let a = sender.sharing(&sk).unwrap().files();
    let b = receiver.sharing(&rk).unwrap().files();
    let ack = |offset| Message::Progress { id: 1, offset };
    deliver(b, a.offer("sample", 4).unwrap());
    assert_eq!(a.receive(ack(1)).err(), Some(FileError::UnexpectedMessage));
    assert_eq!(b.progress(1, 1).err(), Some(FileError::UnexpectedMessage));
    deliver(a, b.accept(1).unwrap());
    deliver(b, a.chunk(1, vec![0, 1, 2]).unwrap());
    assert_eq!(a.progress(1, 1).err(), Some(FileError::Denied));
    assert_eq!(b.receive(ack(1)).err(), Some(FileError::Denied));
    assert_eq!(
        a.receive(Message::Progress { id: 2, offset: 1 }).err(),
        Some(FileError::StaleId)
    );
    assert_eq!(b.progress(2, 1).err(), Some(FileError::StaleId));
    deliver(a, b.progress(1, 2).unwrap());
    for offset in [0, 1, 2, 4, u64::MAX] {
        assert_eq!(
            b.progress(1, offset).err(),
            Some(FileError::InvalidProgress)
        );
        assert_eq!(
            a.receive(ack(offset)).err(),
            Some(FileError::InvalidProgress)
        );
    }
    deliver(a, b.progress(1, 3).unwrap());
    deliver(b, a.chunk(1, vec![3]).unwrap());
    let last = b.progress(1, 4).unwrap();
    deliver(b, a.finish(1).unwrap());
    assert!(matches!(deliver(a, last), FileEvent::Ignored { id: 1 }));
    assert_eq!(a.receive(ack(4)).err(), Some(FileError::InvalidProgress));
    deliver(a, b.committed(1).unwrap());
    assert_eq!(a.receive(ack(4)).err(), Some(FileError::StaleId));
}

#[test]
fn a_late_progress_frame_cannot_grant_credit_to_a_replacement() {
    let (mut host, key) = endpoint(true, true);
    let files = host.sharing(&key).unwrap().files();
    files.offer("first", 8).unwrap();
    files.receive(Message::Accept { id: 1 }).unwrap();
    files.chunk(1, vec![7; 4]).unwrap();
    let late = |offset| Message::Progress { id: 1, offset };
    deliver(files, late(1));
    files.cancel(1, Direction::Send).unwrap();
    files.offer("next", MAX_FILE).unwrap();
    files.receive(Message::Accept { id: 2 }).unwrap();
    for _ in 0..8 {
        files.chunk(2, vec![0; MAX_CHUNK]).unwrap();
    }
    for offset in [1, 5] {
        assert_eq!(
            files.receive(late(offset)).err(),
            Some(FileError::InvalidProgress)
        );
    }
    assert!(matches!(
        deliver(files, late(4)),
        FileEvent::Ignored { id: 1 }
    ));
    assert_eq!(
        files.receive(late(4)).err(),
        Some(FileError::InvalidProgress)
    );
    assert!(files.paused(2).unwrap());
}

#[test]
fn an_uncooperative_sender_cannot_overrun_a_receiver_or_cancelled_drain() {
    for cancel in [false, true] {
        let (mut host, key) = endpoint(false, true);
        let files = host.sharing(&key).unwrap().files();
        files.receive(offer(1, MAX_FILE)).unwrap();
        files.accept(1).unwrap();
        if cancel {
            files.cancel(1, Direction::Receive).unwrap();
        }
        let packet = |index| Message::Chunk {
            id: 1,
            offset: index * MAX_CHUNK as u64,
            bytes: vec![1; MAX_CHUNK],
        };
        for index in 0..8 {
            files.receive(packet(index)).unwrap();
        }
        assert_eq!(
            files.receive(packet(8)).err(),
            Some(FileError::InvalidChunk)
        );
    }
}
