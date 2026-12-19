use daylight_host::video::{
    Packetizer, VideoError, dl_video_create, dl_video_destroy, dl_video_packetize,
};
use std::{ffi::c_void, ptr, slice};

const IDR: &[u8] = &[
    0, 0, 0, 1, 0x67, 0x64, 0, 0, 1, 0x68, 0x45, 0, 0, 0, 1, 0x65, 0x42,
];
const P_FRAME: &[u8] = &[0, 0, 1, 0x41, 0x22];

#[test]
fn short_idr_and_predictive_frame_have_exact_lengths_and_flags() {
    let mut video = Packetizer::new(992).unwrap();
    let mut packets = vec![];
    for (au, idr, pts) in [(IDR, true, 0x12345678), (P_FRAME, false, 0x12345c54)] {
        video
            .packetize(au, idr, pts, |bytes, frame| {
                packets.push((bytes.to_vec(), frame));
                true
            })
            .unwrap();
    }
    assert_eq!(packets.len(), 2);
    let (first, frame) = &packets[0];
    assert_eq!(*frame, 1);
    assert_eq!(
        &first[..16],
        &[
            0x90, 96, 0, 0, 0x12, 0x34, 0x56, 0x78, 0, 0, 0, 0, 0, 0, 0, 0
        ]
    );
    assert_eq!(
        &first[16..32],
        &[0, 0, 0, 0, 1, 0, 0, 0, 7, 0, 0, 0, 0, 0, 0x40, 0]
    );
    assert_eq!(&first[32..40], &[1, 0, 0, 2, 25, 0, 0, 0]);
    assert_eq!(&first[40..], IDR);
    let (next, frame) = &packets[1];
    assert_eq!(*frame, 2);
    assert_eq!(&next[2..8], &[0, 1, 0x12, 0x34, 0x5c, 0x54]);
    assert_eq!(&next[16..25], &[0, 1, 0, 0, 2, 0, 0, 0, 7]);
    assert_eq!(&next[32..40], &[1, 0, 0, 1, 13, 0, 0, 0]);
    assert_eq!(&next[40..], P_FRAME);
}

fn idr(length: usize) -> Vec<u8> {
    let mut au = IDR.to_vec();
    au.resize(length, 0x53);
    au
}

#[test]
fn packet_boundary_and_multi_block_frames_round_trip_without_padding() {
    // A negotiated size of 64 leaves 48 bytes of data in each packet.
    for size in [
        40,
        41,
        88,
        89,
        48 * 1023 - 8,
        48 * 1023 - 7,
        48 * 1023 * 4 - 8,
    ] {
        let mut video = Packetizer::new(64).unwrap();
        let au = idr(size);
        let count = (size + 8).div_ceil(48);
        let mut decoded = vec![];
        let mut sequence = 0;
        let mut last_len = 0;
        video
            .packetize(&au, true, 90000, |p, frame| {
                assert_eq!(frame, 1);
                assert_eq!(p.len(), 32 + (size + 8 - 48 * sequence).min(48));
                assert_eq!(
                    u16::from_be_bytes(p[2..4].try_into().unwrap()) as usize,
                    sequence
                );
                assert_eq!(u32::from_be_bytes(p[4..8].try_into().unwrap()), 90000);
                assert_eq!(
                    u32::from_le_bytes(p[16..20].try_into().unwrap()) >> 8,
                    sequence as u32
                );
                let block = sequence / 1023;
                let shard = sequence % 1023;
                let data_packets = (count - 1023 * block).min(1023);
                let fec = u32::from_le_bytes(p[28..32].try_into().unwrap()) as usize;
                assert_eq!(fec >> 22, data_packets);
                assert_eq!((fec >> 12) & 0x3ff, shard);
                assert_eq!(fec & 0xfff, 0);
                assert_eq!((p[27] as usize >> 4) & 3, block);
                assert_eq!(p[27] as usize >> 6, (count - 1) / 1023);
                assert_eq!(p[24] & 1, 1);
                assert_eq!(p[24] & 4 != 0, shard == 0);
                assert_eq!(p[24] & 2 != 0, shard + 1 == data_packets);
                if sequence == 0 {
                    last_len = u16::from_le_bytes([p[36], p[37]]) as usize;
                    decoded.extend_from_slice(&p[40..]);
                } else {
                    decoded.extend_from_slice(&p[32..]);
                }
                sequence += 1;
                if sequence == count {
                    assert_eq!(p.len() - 32, last_len);
                }
                true
            })
            .unwrap();
        assert_eq!(sequence, count);
        assert_eq!(decoded, au);
    }
}

#[test]
fn rejects_invalid_sizes_and_an_unusable_first_packet() {
    for size in [0, 31, 32, 63, 1001, 65504, u32::MAX] {
        assert!(matches!(
            Packetizer::new(size),
            Err(VideoError::InvalidPacketSize)
        ));
    }
    let mut video = Packetizer::new(64).unwrap();
    for bad in [
        &[][..],
        P_FRAME,
        &IDR[..11],
        &[0, 0, 0, 1, 0x65, 1],
        &[1, 2, 3, 4],
    ] {
        assert_eq!(
            video.packetize(bad, true, 0, |_, _| panic!()),
            Err(VideoError::InvalidAccessUnit)
        );
    }
    let mut delayed_idr = IDR[..11].to_vec();
    delayed_idr.resize(40, 0x44);
    delayed_idr.extend_from_slice(&IDR[11..]);
    assert_eq!(
        video.packetize(&delayed_idr, true, 0, |_, _| panic!()),
        Err(VideoError::InvalidAccessUnit)
    );
    assert_eq!(
        video.packetize(&idr(48 * 1023 * 4 - 7), true, 0, |_, _| panic!()),
        Err(VideoError::FrameTooLarge)
    );
    assert_eq!(
        video.packetize(P_FRAME, false, 0, |_, _| panic!()),
        Err(VideoError::NeedKeyframe)
    );
    let au = [&[0, 0, 1, 9, 0x10, 0, 0, 1, 6, 0x55][..], IDR].concat();
    video
        .packetize(&au, true, 0, |p, frame| frame == 1 && p[3] == 0)
        .unwrap();
}

#[test]
fn interrupted_callback_requires_fresh_keyframe_and_skips_used_indices() {
    let mut video = Packetizer::new(64).unwrap();
    let mut calls = 0;
    assert_eq!(
        video.packetize(&idr(120), true, 0, |_, _| {
            calls += 1;
            calls < 2
        }),
        Err(VideoError::Interrupted)
    );
    assert_eq!(calls, 2);
    assert_eq!(
        video.packetize(P_FRAME, false, 1, |_, _| panic!()),
        Err(VideoError::NeedKeyframe)
    );
    video
        .packetize(IDR, true, 2, |p, frame| frame == 2 && p[3] == 2)
        .unwrap();
}

#[test]
fn rtp_sequence_wrap_does_not_reset_the_stream_packet_index() {
    let mut video = Packetizer::new(64).unwrap();
    let unit = idr(48 * 1023 * 4 - 8);
    let mut n = 0u32;
    for _ in 0..17 {
        video
            .packetize(&unit, true, 0, |p, _| {
                assert_eq!(u16::from_be_bytes(p[2..4].try_into().unwrap()), n as u16);
                assert_eq!(u32::from_le_bytes(p[16..20].try_into().unwrap()) >> 8, n);
                n += 1;
                true
            })
            .unwrap();
    }
    assert!(n > u16::MAX as u32);
}

#[test]
fn c_bridge_borrows_complete_datagrams_and_rejects_invalid_arguments() {
    unsafe extern "C" fn emit(
        context: *mut c_void,
        rtp: *const u8,
        len: usize,
        frame: u32,
    ) -> bool {
        // SAFETY: The caller borrows the vector exclusively and the packet
        // is valid during this callback. No pointer escapes.
        let output = unsafe { &mut *context.cast::<Vec<u8>>() };
        let packet = unsafe { slice::from_raw_parts(rtp, len) };
        output.extend_from_slice(packet);
        frame == 1
    }
    let mut output = Vec::<u8>::new();
    let ctx = ptr::from_mut(&mut output).cast();
    assert!(dl_video_create(0).is_null());
    let handle = dl_video_create(992);
    assert!(!handle.is_null());
    // SAFETY: Null arguments are permitted. Otherwise all pointers remain
    // valid until the callback and the handle is destroyed exactly once.
    unsafe {
        assert!(!dl_video_packetize(
            ptr::null_mut(),
            IDR.as_ptr(),
            IDR.len(),
            true,
            0,
            ctx,
            Some(emit)
        ));
        assert!(!dl_video_packetize(
            handle,
            ptr::null(),
            1,
            true,
            0,
            ctx,
            Some(emit)
        ));
        assert!(!dl_video_packetize(
            handle,
            IDR.as_ptr(),
            IDR.len(),
            true,
            0,
            ctx,
            None
        ));
        assert!(dl_video_packetize(
            handle,
            IDR.as_ptr(),
            IDR.len(),
            true,
            0,
            ctx,
            Some(emit)
        ));
        dl_video_destroy(handle);
        dl_video_destroy(ptr::null_mut());
    }
    assert_eq!(&output[40..], IDR);
}
