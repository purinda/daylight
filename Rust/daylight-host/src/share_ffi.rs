//! The trusted transport supplies peer identity and consent. The host never
//! transfers ownership of its sharing state across the ABI. A stale handle
//! cannot reach a replacement session, even for the same certificate.
use crate::{
    Directions, PeerId, Permissions, SessionKey, Sharing,
    ffi::NativeHost,
    files::{Direction, FileEvent},
    wire::{MAX_CHUNK, MAX_FRAME, MAX_NAME, MAX_TEXT, Message},
};
use std::{ffi::c_void, ptr, slice, str};

pub enum NativeSharing {
    Host(SessionKey),
    Client(Box<Sharing>),
}

impl NativeSharing {
    fn state<'a>(&'a mut self, host: Option<&'a mut NativeHost>) -> Option<&'a mut Sharing> {
        match (self, host) {
            (Self::Host(key), Some(host)) => host.core.sharing(key).ok(),
            (Self::Client(state), None) => Some(state),
            _ => None,
        }
    }
}

fn permissions(bits: u8) -> Permissions {
    Permissions {
        clipboard: Directions {
            send: bits & 1 != 0,
            receive: bits & 2 != 0,
        },
        files: Directions {
            send: bits & 4 != 0,
            receive: bits & 8 != 0,
        },
    }
}

/// # Safety
/// Supply either a live, exclusively borrowed host and a verified 32-byte
/// fingerprint, or two null pointers for a client.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_sharing_create(
    host: *mut NativeHost,
    peer_sha256: *const [u8; 32],
    local: u8,
    remote: u8,
) -> *mut NativeSharing {
    if (local | remote) & !0x0f != 0 {
        return ptr::null_mut();
    }
    let grants = permissions(local).negotiate(permissions(remote));
    if grants == Permissions::default() {
        return ptr::null_mut();
    }

    // SAFETY: The adapter lends both the host and fingerprint for this call.
    let sharing = match (unsafe { host.as_mut() }, unsafe { peer_sha256.as_ref() }) {
        (None, None) => NativeSharing::Client(Box::new(Sharing::new(grants))),
        (Some(host), Some(peer)) => {
            let Some(key) = host.core.launch_key() else {
                return ptr::null_mut();
            };
            let Ok(session) = host.core.session(&key) else {
                return ptr::null_mut();
            };
            if session.peer != PeerId(*peer) || !session.sharing.bind(grants) {
                return ptr::null_mut();
            }
            NativeSharing::Host(key)
        }
        _ => return ptr::null_mut(),
    };
    Box::into_raw(Box::new(sharing))
}

/// # Safety
/// The caller exclusively lends both handles, using null for a client's host.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_sharing_permissions(
    host: *mut NativeHost,
    sharing: *mut NativeSharing,
) -> u8 {
    // SAFETY: The adapter serialises calls on both distinct handles.
    let Some(sharing) = (unsafe { sharing.as_mut() }) else {
        return 0;
    };
    let Some(state) = sharing.state(unsafe { host.as_mut() }) else {
        return 0;
    };
    let grants = state.permissions();
    u8::from(grants.clipboard.send)
        | (u8::from(grants.clipboard.receive) << 1)
        | (u8::from(grants.files.send) << 2)
        | (u8::from(grants.files.receive) << 3)
}

/// # Safety
/// Consume the sharing handle once on its serial queue. The original host
/// must remain alive through this call. Clients pass a null host.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_sharing_destroy(host: *mut NativeHost, sharing: *mut NativeSharing) {
    if !sharing.is_null() {
        // SAFETY: The owner returns the handle allocated by dl_sharing_create.
        let mut owned = unsafe { Box::from_raw(sharing) };
        // SAFETY: The host, if supplied, is exclusively borrowed.
        if let Some(state) = owned.state(unsafe { host.as_mut() }) {
            state.disable();
        }
    }
}

struct Output {
    kind: u8,
    id: u64,
    value: u64,
    bytes: Vec<u8>,
}

fn receive(state: &mut Sharing, mut bytes: &[u8]) -> Option<Output> {
    let message = Message::read_from(&mut bytes).ok()?;
    if !bytes.is_empty() {
        return None;
    }
    let (kind, id, value, bytes) = if let Message::Clipboard { sequence, .. } = message {
        let text = state.clipboard().receive(message).ok()?;
        (1, sequence, 0, text.into_bytes())
    } else {
        match state.files().receive(message).ok()? {
            FileEvent::Ignored { id } => (11, id, 0, Vec::new()),
            FileEvent::Offered { id, name, size } => (2, id, size, name.into_bytes()),
            FileEvent::Accepted { id } => (3, id, 0, Vec::new()),
            FileEvent::Declined { id } => (4, id, 0, Vec::new()),
            FileEvent::Chunk { id, offset, bytes } => (5, id, offset, bytes),
            FileEvent::Progress { id, offset } => (12, id, offset, Vec::new()),
            FileEvent::Verified { id } => (6, id, 0, Vec::new()),
            FileEvent::Committed { id } => (7, id, 0, Vec::new()),
            FileEvent::Cancelled { id, direction } => {
                let kind = match direction {
                    Direction::Receive => 8, // The peer was sending.
                    Direction::Send => 9,
                };
                (kind, id, 0, Vec::new())
            }
        }
    };
    Some(Output {
        kind,
        id,
        value,
        bytes,
    })
}

fn send(state: &mut Sharing, op: u8, id: u64, value: u64, data: &[u8]) -> Option<Output> {
    let message = match op {
        1 => state
            .clipboard()
            .send(value, str::from_utf8(data).ok()?)
            .ok()?,
        2 => state
            .files()
            .offer(str::from_utf8(data).ok()?, value)
            .ok()?,
        3 => state.files().accept(id).ok()?,
        4 => state.files().decline(id).ok()?,
        5 => state.files().chunk(id, data.to_vec()).ok()?,
        6 => state.files().finish(id).ok()?,
        7 => state.files().committed(id).ok()?,
        8 => state.files().cancel(id, Direction::Send).ok()?,
        9 => state.files().cancel(id, Direction::Receive).ok()?,
        12 => state.files().progress(id, value).ok()?,
        _ => return None,
    };
    let id = match message {
        Message::Clipboard { sequence, .. } => sequence,
        Message::Offer { id, .. } => id,
        _ => id,
    };
    Some(Output {
        kind: 0,
        id,
        value: u64::from(op == 5 && state.files().paused(id).ok()?),
        bytes: message.encode().ok()?,
    })
}

type ResultCallback = unsafe extern "C" fn(*mut c_void, u8, u64, u64, *const u8, usize);

/// # Safety
/// The adapter lends disjoint live handles, the data buffer and callback
/// context for this call. Use the host's serial queue. The synchronous
/// callback must copy borrowed output before returning and may not re-enter,
/// free the handles or unwind across the ABI.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_sharing_apply(
    host: *mut NativeHost,
    sharing: *mut NativeSharing,
    operation: u8,
    id: u64,
    value: u64,
    data: *const u8,
    count: usize,
    context: *mut c_void,
    result: Option<ResultCallback>,
) -> bool {
    // SAFETY: The caller guarantees exclusive access for this invocation.
    let Some(sharing) = (unsafe { sharing.as_mut() }) else {
        return false;
    };
    // SAFETY: A non-null host is live and distinct from the sharing handle.
    let Some(state) = sharing.state(unsafe { host.as_mut() }) else {
        return false;
    };
    let grants = state.permissions();
    if grants == Permissions::default() {
        return false;
    }
    // Validate each operation's complete input shape before borrowing bytes.
    let valid = match operation {
        0 => id == 0 && value == 0 && (1..=MAX_FRAME).contains(&count),
        1 => id == 0 && (1..=MAX_TEXT).contains(&count),
        2 => id == 0 && (1..=MAX_NAME).contains(&count),
        5 => id != 0 && value == 0 && (1..=MAX_CHUNK).contains(&count),
        3 | 4 | 6..=9 => id != 0 && value == 0 && count == 0,
        12 => id != 0 && value != 0 && count == 0,
        10 if id == 0 && count == 0 && grants.clipboard.receive => {
            state.clipboard().record_remote_write(value);
            return true;
        }
        _ => false,
    };
    let Some(result) = result else { return false };
    if !valid || (count != 0 && data.is_null()) {
        if operation == 0 {
            state.disable();
        }
        return false;
    }
    let bytes = if count == 0 {
        &[]
    } else {
        // SAFETY: The non-null slice is bounded above and lent unchanged.
        unsafe { slice::from_raw_parts(data, count) }
    };
    let output = if operation == 0 {
        let Some(output) = receive(state, bytes) else {
            // The transport must close the channel on a protocol error.
            state.disable();
            return false;
        };
        output
    } else {
        let Some(output) = send(state, operation, id, value, bytes) else {
            return false;
        };
        output
    };
    let bytes = if output.bytes.is_empty() {
        ptr::null()
    } else {
        output.bytes.as_ptr()
    };
    // SAFETY: Output storage lives until the synchronous callback returns.
    unsafe {
        result(
            context,
            output.kind,
            output.id,
            output.value,
            bytes,
            output.bytes.len(),
        );
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Status, launch::LaunchConfig};
    use std::net::SocketAddr;

    const PEER: PeerId = PeerId([3; 32]);
    const ALL: u8 = 15;

    fn launch(key: u8) -> LaunchConfig {
        LaunchConfig::parse("1", "1920x1080x60", &format!("{key:02x}").repeat(16), "1").unwrap()
    }

    fn endpoint() -> SocketAddr {
        "127.0.0.1:48111".parse().unwrap()
    }

    fn host() -> NativeHost {
        let mut host = NativeHost::default();
        host.core.start().unwrap();
        host.core.launch(PEER, launch(1), endpoint()).unwrap();
        host
    }

    unsafe extern "C" fn save(
        context: *mut c_void,
        kind: u8,
        id: u64,
        value: u64,
        data: *const u8,
        count: usize,
    ) {
        if context.is_null() {
            return;
        }
        // SAFETY: run lends its output and the callback borrows bytes until return.
        let output = unsafe { &mut *context.cast::<Option<Output>>() };
        let bytes = if count == 0 {
            vec![]
        } else {
            unsafe { slice::from_raw_parts(data, count) }.to_vec()
        };
        *output = Some(Output {
            kind,
            id,
            value,
            bytes,
        });
    }

    struct Side {
        host: Option<NativeHost>,
        handle: *mut NativeSharing,
    }

    impl Side {
        fn new(mut host: Option<NativeHost>, local: u8, remote: u8) -> Self {
            // SAFETY: create borrows the host only for the duration of the call.
            let handle = unsafe {
                match host.as_mut() {
                    Some(host) => dl_sharing_create(host, &PEER.0, local, remote),
                    None => dl_sharing_create(ptr::null_mut(), ptr::null(), local, remote),
                }
            };
            Self { host, handle }
        }

        fn owner(&mut self) -> *mut NativeHost {
            self.host.as_mut().map_or(ptr::null_mut(), ptr::from_mut)
        }

        fn grants(&mut self) -> u8 {
            // SAFETY: Both handles are borrowed exclusively.
            unsafe { dl_sharing_permissions(self.owner(), self.handle) }
        }

        fn run(&mut self, op: u8, id: u64, value: u64, data: &[u8]) -> Option<Output> {
            let mut output = None;
            // SAFETY: Each pointer is live until the synchronous call returns.
            let success = unsafe {
                dl_sharing_apply(
                    self.owner(),
                    self.handle,
                    op,
                    id,
                    value,
                    data.as_ptr(),
                    data.len(),
                    ptr::from_mut(&mut output).cast(),
                    Some(save),
                )
            };
            assert_eq!(success, output.is_some());
            output
        }

        fn send(&mut self, to: &mut Side, op: u8, id: u64, value: u64, data: &[u8]) -> Output {
            let sent = self.run(op, id, value, data).unwrap();
            assert_eq!(sent.kind, 0);
            let received = to.run(0, 0, 0, &sent.bytes).unwrap();
            assert_eq!((received.kind, received.id), (op, sent.id));
            received
        }
    }

    impl Drop for Side {
        fn drop(&mut self) {
            // SAFETY: The sharing handle is consumed once before the original host.
            unsafe { dl_sharing_destroy(self.owner(), self.handle) }
        }
    }

    #[test]
    fn only_complementary_known_grants_cross_the_abi() {
        for local in 0..16 {
            for remote in 0..16 {
                let mut side = Side::new(None, local, remote);
                let grants = local & (((remote & 5) << 1) | ((remote & 10) >> 1));
                assert_eq!(side.handle.is_null(), grants == 0);
                assert_eq!(side.grants(), grants);
            }
        }
        assert!(Side::new(None, 17, ALL).handle.is_null());
        assert!(Side::new(None, ALL, 255).handle.is_null());
        let mut side = Side::new(Some(host()), 1, ALL);
        assert!(side.run(2, 0, 0, b"test").is_none());
        assert!(side.run(1, 0, 0, b"hello").is_some());
        let mut peer = Side::new(None, ALL, ALL);
        let denied = peer.run(1, 0, 0, b"blocked").unwrap();
        assert!(side.run(0, 0, 0, &denied.bytes).is_none());
        assert_eq!(side.grants(), 0);
    }

    #[test]
    fn binding_is_to_one_live_launch_even_across_resume_and_revocation() {
        let mut first = host();
        let mut foreign = host();
        // SAFETY: All non-null inputs are borrowed from live fixtures.
        unsafe {
            assert!(dl_sharing_create(ptr::null_mut(), &PEER.0, ALL, ALL).is_null());
            assert!(dl_sharing_create(&mut first, ptr::null(), ALL, ALL).is_null());
            assert!(dl_sharing_create(&mut first, &[5; 32], ALL, ALL).is_null());
        }
        let mut side = Side::new(Some(first), ALL, ALL);
        assert_eq!(side.grants(), ALL);
        // SAFETY: Mismatched handles are valid, exclusively owned test objects.
        unsafe {
            assert!(dl_sharing_create(side.owner(), &PEER.0, ALL, ALL).is_null());
            assert_eq!(dl_sharing_permissions(&mut foreign, side.handle), 0);
            assert_eq!(dl_sharing_permissions(ptr::null_mut(), side.handle), 0);
        }
        side.run(2, 0, 5, b"old").unwrap();
        let host = side.host.as_mut().unwrap();
        host.core.resume(PEER, launch(2), endpoint()).unwrap();
        assert_eq!(side.grants(), 0);
        assert!(side.run(1, 0, 1, b"stale").is_none());
        assert!(side.run(8, 1, 0, &[]).is_none());

        let mut new = Side::new(side.host.take(), ALL, ALL);
        // Destroying the old token on its original host leaves the new grant intact.
        unsafe { dl_sharing_destroy(new.owner(), side.handle) };
        side.handle = ptr::null_mut();
        assert_eq!(new.grants(), ALL);
        assert!(new.host.as_mut().unwrap().core.revoke(PEER));
        assert_eq!(new.grants(), 0);
        assert!(new.run(1, 0, 1, b"revoked").is_none());
        assert!(rebinding_denied(&mut new));
    }

    fn rebinding_denied(side: &mut Side) -> bool {
        // SAFETY: Both arguments are valid for this call.
        unsafe { dl_sharing_create(side.owner(), &PEER.0, ALL, ALL).is_null() }
    }

    #[test]
    fn destroying_a_live_channel_revokes_it_for_the_remainder_of_the_launch() {
        let mut side = Side::new(Some(host()), ALL, ALL);
        let handle = std::mem::replace(&mut side.handle, ptr::null_mut());
        // SAFETY: Consume the handle once while the original host is alive.
        unsafe { dl_sharing_destroy(side.owner(), handle) };
        assert!(rebinding_denied(&mut side));
        let core = &mut side.host.as_mut().unwrap().core;
        let key = core.launch_key().unwrap();
        assert_eq!(
            core.sharing(&key).unwrap().permissions(),
            Permissions::default()
        );
        assert_eq!(core.status(), Status::InSession);
    }

    #[test]
    fn text_and_file_round_trips_use_callback_bytes_only() {
        let mut a = Side::new(Some(host()), ALL, ALL);
        let mut b = Side::new(None, ALL, ALL);
        let text = "🌄\tHello\n".as_bytes();
        let incoming = a.send(&mut b, 1, 0, 12, text);
        assert_eq!(incoming.id, 1);
        assert_eq!(incoming.bytes, text);
        // SAFETY: The no-output operation accepts null data and callback.
        unsafe {
            assert!(dl_sharing_apply(
                b.owner(),
                b.handle,
                10,
                0,
                44,
                ptr::null(),
                0,
                ptr::null_mut(),
                None
            ));
        }
        assert!(b.run(1, 0, 44, text).is_none());
        assert_eq!(b.send(&mut a, 1, 0, 45, text).bytes, text);

        let offer = b.send(&mut a, 2, 0, 5, b"file.bin");
        assert_eq!(
            (offer.id, offer.value, offer.bytes.as_slice()),
            (1, 5, &b"file.bin"[..])
        );
        assert!(b.run(5, 1, 0, b"early").is_none());
        a.send(&mut b, 3, 1, 0, &[]);
        let first = b.send(&mut a, 5, 1, 0, &[1, 2]);
        assert_eq!(first.value, 0);
        assert_eq!(first.bytes, [1, 2]);
        let second = b.send(&mut a, 5, 1, 0, &[3, 4, 5]);
        assert_eq!(second.value, 2);
        assert_eq!(second.bytes, [3, 4, 5]);
        assert!(a.run(7, 1, 0, &[]).is_none());
        b.send(&mut a, 6, 1, 0, &[]);
        a.send(&mut b, 7, 1, 0, &[]);
    }

    #[test]
    fn both_cancellation_directions_and_decline_have_distinct_events() {
        let mut a = Side::new(Some(host()), ALL, ALL);
        let mut b = Side::new(None, ALL, ALL);
        a.send(&mut b, 2, 0, 0, b"one");
        b.send(&mut a, 4, 1, 0, &[]);
        a.send(&mut b, 2, 0, 0, b"two");
        a.send(&mut b, 8, 2, 0, &[]);
        a.send(&mut b, 2, 0, 0, b"three");
        b.send(&mut a, 9, 3, 0, &[]);
        assert!(a.run(8, 3, 0, &[]).is_none());
    }

    #[test]
    fn malformed_wire_disables_sharing_without_interrupting_the_desktop() {
        let encoded = Side::new(None, ALL, ALL).run(1, 0, 1, b"x").unwrap().bytes;
        for invalid in [
            vec![],
            encoded[..14].to_vec(),
            encoded.repeat(2),
            vec![0; MAX_FRAME + 1],
        ] {
            let mut a = Side::new(Some(host()), ALL, ALL);
            assert!(a.run(0, 0, 0, &invalid).is_none());
            assert_eq!(a.grants(), 0);
            assert_eq!(a.host.as_ref().unwrap().core.status(), Status::InSession);
            assert!(a.run(0, 0, 0, &encoded).is_none());
            assert!(rebinding_denied(&mut a));
        }
    }

    #[test]
    fn local_validation_rejects_malformed_calls_before_changing_state() {
        let mut a = Side::new(Some(host()), ALL, ALL);
        for (op, id, value, bytes) in [
            (11, 1, 0, vec![]),
            (1, 1, 0, vec![1]),
            (1, 0, 0, vec![0xff]),
            (1, 0, 0, vec![1; MAX_TEXT + 1]),
            (2, 0, 1, vec![1; MAX_NAME + 1]),
            (5, 1, 0, vec![1; MAX_CHUNK + 1]),
            (3, 1, 1, vec![]),
            (3, 1, 0, vec![1]),
        ] {
            assert!(a.run(op, id, value, &bytes).is_none());
        }
        // SAFETY: These invalid combinations are rejected without invoking
        // the callback or interpreting a non-existent buffer.
        unsafe {
            assert!(!dl_sharing_apply(
                a.owner(),
                a.handle,
                1,
                0,
                1,
                ptr::null(),
                usize::MAX,
                ptr::null_mut(),
                Some(save)
            ));
            assert!(!dl_sharing_apply(
                a.owner(),
                a.handle,
                1,
                0,
                1,
                b"x".as_ptr(),
                1,
                ptr::null_mut(),
                None
            ));
        }
        assert_eq!(a.run(1, 0, 1, b"x").unwrap().id, 1);
    }

    #[test]
    fn cancelling_an_incoming_file_drains_crossed_data_without_harming_other_work() {
        let mut a = Side::new(Some(host()), ALL, ALL);
        let mut b = Side::new(None, ALL, ALL);
        a.send(&mut b, 2, 0, 4, b"outgoing");
        b.send(&mut a, 2, 0, 1, b"other");
        a.send(&mut b, 3, 1, 0, &[]);
        b.send(&mut a, 3, 1, 0, &[]);
        a.send(&mut b, 5, 1, 0, b"a");
        let chunk = a.run(5, 1, 0, b"bc").unwrap();
        let tail = a.run(5, 1, 0, b"d").unwrap();
        let finish = a.run(6, 1, 0, &[]).unwrap();
        b.send(&mut a, 9, 1, 0, &[]);
        for pending in [chunk, tail, finish] {
            let ignored = b.run(0, 0, 0, &pending.bytes).unwrap();
            assert_eq!((ignored.kind, ignored.id, ignored.value), (11, 1, 0));
            assert!(ignored.bytes.is_empty());
        }
        assert!(b.run(7, 1, 0, &[]).is_none());
        assert_eq!(b.grants(), ALL);
        b.send(&mut a, 5, 1, 0, b"z");
        b.send(&mut a, 6, 1, 0, &[]);
        a.send(&mut b, 7, 1, 0, &[]);
        a.send(&mut b, 1, 0, 1, b"still connected");
        assert_eq!(a.send(&mut b, 2, 0, 0, b"next").id, 2);
    }

    #[test]
    fn cancelling_an_outgoing_offer_ignores_a_crossed_accept_for_only_that_id() {
        let mut a = Side::new(Some(host()), ALL, ALL);
        let mut b = Side::new(None, ALL, ALL);
        b.send(&mut a, 2, 0, 0, b"first");
        let accepted = a.run(3, 1, 0, &[]).unwrap();
        b.send(&mut a, 8, 1, 0, &[]);
        b.send(&mut a, 2, 0, 0, b"replacement");
        let ignored = b.run(0, 0, 0, &accepted.bytes).unwrap();
        assert_eq!((ignored.kind, ignored.id, ignored.value), (11, 1, 0));
        assert!(ignored.bytes.is_empty());
        assert!(b.run(6, 1, 0, &[]).is_none());
        a.send(&mut b, 3, 2, 0, &[]);
        b.send(&mut a, 6, 2, 0, &[]);
        a.send(&mut b, 7, 2, 0, &[]);
        b.send(&mut a, 1, 0, 1, b"still connected");
    }

    #[test]
    fn replaying_a_chunk_after_cancellation_still_closes_the_channel() {
        let mut host = Side::new(Some(host()), ALL, ALL);
        let mut client = Side::new(None, ALL, ALL);
        client.send(&mut host, 2, 0, 2, b"upload");
        host.send(&mut client, 3, 1, 0, &[]);
        let chunk = client.run(5, 1, 0, b"x").unwrap();
        host.send(&mut client, 9, 1, 0, &[]);
        assert_eq!(host.run(0, 0, 0, &chunk.bytes).unwrap().kind, 11);
        assert!(host.run(0, 0, 0, &chunk.bytes).is_none());
        assert_eq!(host.grants(), 0);
        assert!(host.run(1, 0, 1, b"refused").is_none());
    }

    #[test]
    fn paused_send_keeps_clipboard_and_opposite_file_moving_until_disk_progress() {
        let mut a = Side::new(Some(host()), ALL, ALL);
        let mut b = Side::new(None, ALL, ALL);
        let batch = 256 * 1024;
        a.send(&mut b, 2, 0, 2 * batch + 1, b"bulk");
        b.send(&mut a, 3, 1, 0, &[]);
        let block = vec![0x42; MAX_CHUNK];
        for index in 1..=8 {
            let sent = a.run(5, 1, 0, &block).unwrap();
            assert_eq!((sent.kind, sent.value), (0, u64::from(index == 8)));
            let received = b.run(0, 0, 0, &sent.bytes).unwrap();
            assert_eq!(received.value, (index - 1) * MAX_CHUNK as u64);
        }
        assert!(a.run(5, 1, 0, &[1]).is_none());
        assert!(a.run(12, 1, batch, &[]).is_none());
        a.send(&mut b, 1, 0, 5, b"clipboard");
        b.send(&mut a, 2, 0, 1, b"opposite");
        a.send(&mut b, 3, 1, 0, &[]);
        b.send(&mut a, 5, 1, 0, &[7]);
        b.send(&mut a, 6, 1, 0, &[]);
        a.send(&mut b, 7, 1, 0, &[]);

        assert!(b.run(12, 1, batch, &[1]).is_none());
        let first = b.run(12, 1, batch, &[]).unwrap();
        assert_eq!((first.kind, first.id, first.bytes[1]), (0, 1, 10));
        let resume = a.run(0, 0, 0, &first.bytes).unwrap();
        assert_eq!((resume.kind, resume.id, resume.value), (12, 1, batch));
        assert!(resume.bytes.is_empty());
        let second = b.run(12, 1, batch * 2, &[]).unwrap();
        a.send(&mut b, 5, 1, 0, &[1]);
        // No progress frame is needed for the final partial batch.
        a.send(&mut b, 6, 1, 0, &[]);
        let ignored = a.run(0, 0, 0, &second.bytes).unwrap();
        assert_eq!((ignored.kind, ignored.id, ignored.value), (11, 1, 0));
        assert!(ignored.bytes.is_empty());
        b.send(&mut a, 7, 1, 0, &[]);
    }

    #[test]
    fn replayed_or_excess_progress_disables_the_channel() {
        for offset in [1, 3] {
            let mut a = Side::new(Some(host()), ALL, ALL);
            let mut b = Side::new(None, ALL, ALL);
            b.send(&mut a, 2, 0, 3, b"file");
            a.send(&mut b, 3, 1, 0, &[]);
            b.send(&mut a, 5, 1, 0, &[1, 2]);
            a.send(&mut b, 12, 1, 1, &[]);
            let bad = Message::Progress { id: 1, offset }.encode().unwrap();
            assert!(b.run(0, 0, 0, &bad).is_none());
            assert_eq!(b.grants(), 0);
        }
    }
}
