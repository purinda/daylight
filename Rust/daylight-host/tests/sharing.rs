use daylight_host::{
    Directions, Host, HostError, PeerId, Permissions, SessionKey, Status,
    clipboard::ClipboardError,
    files::{FileError, FileEvent},
    wire::{MAX_CHUNK, Message},
};

const BOTH: Directions = Directions {
    send: true,
    receive: true,
};
const ALL: Permissions = Permissions {
    clipboard: BOTH,
    files: BOTH,
};

fn connected(id: u8) -> (Host, SessionKey) {
    let mut host = Host::default();
    host.start().unwrap();
    let key = host.admit(PeerId([id; 32]), ALL, Some(ALL)).unwrap();
    (host, key)
}

fn deliver(message: Message) -> Message {
    let bytes = message.encode().unwrap();
    Message::read_from(bytes.as_slice()).unwrap()
}

#[test]
fn clipboard_round_trip_during_multichunk_transfer() {
    let (mut a, ka) = connected(1);
    let (mut b, kb) = connected(2);
    let a = a.sharing(&ka).unwrap();
    let b = b.sharing(&kb).unwrap();

    let data = vec![0x5a; MAX_CHUNK + 7];
    let offer = a.files().offer("🌄.bin", data.len() as u64).unwrap();
    let FileEvent::Offered { id, .. } = b.files().receive(deliver(offer)).unwrap() else {
        panic!("expected an offer");
    };
    a.files()
        .receive(deliver(b.files().accept(id).unwrap()))
        .unwrap();
    let mut staging = Vec::new();
    for (i, chunk) in data.chunks(MAX_CHUNK).enumerate() {
        let payload = a.files().chunk(id, chunk.to_vec()).unwrap();
        let FileEvent::Chunk { offset, bytes, .. } = b.files().receive(deliver(payload)).unwrap()
        else {
            panic!("expected a chunk");
        };
        assert_eq!(offset, staging.len() as u64);
        staging.extend(bytes);

        let text = b.clipboard().send(i as u64, "↩️ From the client").unwrap();
        assert_eq!(
            a.clipboard().receive(deliver(text)).unwrap(),
            "↩️ From the client"
        );
        let reply = a.clipboard().send(i as u64, "Sent from Mac\n").unwrap();
        assert_eq!(
            b.clipboard().receive(deliver(reply)).unwrap(),
            "Sent from Mac\n"
        );
    }
    let finish = a.files().finish(id).unwrap();
    assert!(matches!(
        b.files().receive(deliver(finish)),
        Ok(FileEvent::Verified { .. })
    ));
    assert_eq!(staging, data);
    let ack = b.files().committed(id).unwrap();
    assert!(matches!(
        a.files().receive(deliver(ack)),
        Ok(FileEvent::Committed { .. })
    ));
}

#[test]
fn teardown_rejects_pending_writes_and_leaves_desktop_alive_on_channel_loss() {
    let (mut host, key) = connected(1);
    let share = host.sharing(&key).unwrap();
    share.files().offer("pending.txt", 10).unwrap();
    share.files().receive(Message::Accept { id: 1 }).unwrap();
    share
        .files()
        .receive(Message::Offer {
            id: 1,
            size: 0,
            name: "empty".into(),
        })
        .unwrap();
    share.files().accept(1).unwrap();
    share.disable();
    assert!(matches!(
        share.files().chunk(1, vec![1]),
        Err(FileError::Denied)
    ));
    assert!(matches!(share.files().committed(1), Err(FileError::Denied)));
    assert!(matches!(
        share.clipboard().send(0, "blocked"),
        Err(ClipboardError::Denied)
    ));
    assert_eq!(host.status(), Status::InSession);

    host.disconnect(&key).unwrap();
    let next = host.admit(PeerId([1; 32]), ALL, Some(ALL)).unwrap();
    assert!(matches!(host.sharing(&key), Err(HostError::StaleSession)));
    let share = host.sharing(&next).unwrap();
    assert!(matches!(
        share.files().chunk(1, vec![1]),
        Err(FileError::StaleId)
    ));
    share.files().offer("next.txt", 100).unwrap();
    share.files().receive(Message::Accept { id: 1 }).unwrap();
    host.stop();
    assert!(matches!(host.sharing(&next), Err(HostError::StaleSession)));
}

#[test]
fn selective_revocation_does_not_restart_other_directions() {
    let (mut host, key) = connected(1);
    let share = host.sharing(&key).unwrap();
    share.files().offer("out.txt", 1).unwrap();
    share.files().receive(Message::Accept { id: 1 }).unwrap();
    share
        .files()
        .receive(Message::Offer {
            id: 1,
            name: "in.txt".into(),
            size: 1,
        })
        .unwrap();
    share.clipboard().send(1, "first").unwrap();

    let mut reduced = ALL;
    reduced.clipboard.receive = false;
    reduced.files.send = false;
    share.restrict(reduced);
    share.restrict(ALL);
    assert_eq!(share.permissions(), reduced);
    assert!(matches!(
        share.files().chunk(1, vec![7]),
        Err(FileError::Denied)
    ));
    assert!(share.files().accept(1).is_ok());
    assert!(matches!(
        share.clipboard().send(2, "second"),
        Ok(Message::Clipboard { sequence: 2, .. })
    ));
    assert!(matches!(
        share.clipboard().receive(Message::Clipboard {
            sequence: 1,
            text: "revoked".into()
        }),
        Err(ClipboardError::Denied)
    ));
}
