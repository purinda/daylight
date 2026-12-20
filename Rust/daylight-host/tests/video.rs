use daylight_host::video::{
    EncodeShards, Packetizer, VideoError, dl_video_create, dl_video_create_fec,
    dl_video_create_fec_for_format, dl_video_destroy, dl_video_packetize, dl_video_valid_prefix,
};
use std::{ffi::c_void, ptr, slice};

const IDR: &[u8] = &[
    0, 0, 0, 1, 0x67, 0x64, 0, 0, 1, 0x68, 0x45, 0, 0, 0, 1, 0x65, 0x42,
];
const P_FRAME: &[u8] = &[0, 0, 1, 0x41, 0x22];

#[test]
fn direct_prefix_requires_the_negotiated_format_and_frame_type() {
    // SAFETY: The slices remain valid throughout. Null is rejected before reading.
    unsafe {
        assert!(dl_video_valid_prefix(IDR.as_ptr(), IDR.len(), true, 0));
        assert!(dl_video_valid_prefix(
            P_FRAME.as_ptr(),
            P_FRAME.len(),
            false,
            0
        ));
        assert!(!dl_video_valid_prefix(IDR.as_ptr(), IDR.len(), false, 0));
        assert!(!dl_video_valid_prefix(IDR.as_ptr(), IDR.len(), true, 1));
        assert!(!dl_video_valid_prefix(IDR.as_ptr(), IDR.len(), true, 2));
        assert!(!dl_video_valid_prefix(ptr::null(), 0, true, 0));
    }
}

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

// Deterministic test codec. Protect every byte, including video flags and
// the stream index, so a post-encode overwrite or stale padding is visible.
unsafe extern "C" fn parity(
    ptr: *mut u8,
    length: usize,
    data: u32,
    recovery: u32,
    stride: u32,
) -> bool {
    if ptr.is_null()
        || !(1..=212).contains(&data)
        || !(2..=43).contains(&recovery)
        || data + recovery > 255
        || !(528..=1424).contains(&stride)
        || stride % 16 != 0
        || length != ((data + recovery) * stride) as usize
    {
        return false;
    }
    // SAFETY: The packetizer exclusively lends this complete block.
    let block = unsafe { slice::from_raw_parts_mut(ptr, length) };
    let stride = stride as usize;
    let (sources, targets) = block.split_at_mut(data as usize * stride);
    if targets.iter().any(|&byte| byte != 0) {
        return false;
    }
    let (first, rest) = targets.split_at_mut(stride);
    first.fill(0xa5);
    for packet in sources.chunks_exact(stride) {
        if packet[0..2] != [0x90, 96] || packet[24] & 1 == 0 || packet[25..27] != [0, 0] {
            return false;
        }
        for (output, &byte) in first.iter_mut().zip(packet) {
            *output ^= byte;
        }
    }
    for (i, target) in rest.chunks_exact_mut(stride).enumerate() {
        for (output, &byte) in target.iter_mut().zip(first.iter()) {
            *output = byte ^ (i + 1) as u8;
        }
    }
    true
}

fn protected_video(size: u32, codec: EncodeShards) -> Box<Packetizer> {
    // SAFETY: Test codecs borrow their exact buffers synchronously.
    let handle = unsafe { dl_video_create_fec(size, Some(codec)) };
    assert!(!handle.is_null());
    // SAFETY: Take back the unique Box once for the test's Rust callbacks.
    unsafe { Box::from_raw(handle) }
}

#[test]
fn negotiated_format_cannot_change_within_a_stream() {
    // SAFETY: The encoder borrows its exact buffers synchronously.
    let handle = unsafe {
        assert!(dl_video_create_fec_for_format(512, 1, None).is_null());
        assert!(dl_video_create_fec_for_format(512, 2, Some(parity)).is_null());
        dl_video_create_fec_for_format(512, 1, Some(parity))
    };
    assert!(!handle.is_null());
    // SAFETY: Reclaim unique ownership from the constructor.
    let mut hevc = unsafe { Box::from_raw(handle) };
    let mut h264 = protected_video(512, parity);
    let idr = [
        0, 0, 0, 1, 64, 1, 0x80, // VPS
        0, 0, 1, 66, 1, 0x80, // SPS
        0, 0, 1, 68, 1, 0x80, // PPS
        0, 0, 1, 38, 1, 0x80, // IDR
    ];
    let p = [0, 0, 1, 2, 1, 0x80];
    assert_eq!(
        h264.packetize(&idr, true, 0, |_, _| panic!()),
        Err(VideoError::InvalidAccessUnit)
    );
    assert_eq!(
        hevc.packetize(IDR, true, 0, |_, _| panic!()),
        Err(VideoError::InvalidAccessUnit)
    );
    for (offset, value) in [(4, 66), (5, 0), (10, 67), (11, 9), (16, 196), (22, 42)] {
        let mut bad = idr;
        bad[offset] = value;
        assert_eq!(
            hevc.packetize(&bad, true, 0, |_, _| panic!()),
            Err(VideoError::InvalidAccessUnit)
        );
    }
    let mut split = idr[..19].to_vec();
    split.resize(484, 0x80);
    split.extend_from_slice(&idr[19..]);
    assert_eq!(
        hevc.packetize(&split, true, 0, |_, _| panic!()),
        Err(VideoError::InvalidAccessUnit)
    );
    for (index, unit) in [idr.as_slice(), &p].into_iter().enumerate() {
        let mut packets = 0;
        hevc.packetize(unit, index == 0, 0, |packet, frame| {
            assert_eq!(frame, index as u32 + 1);
            if packets == 0 {
                assert_eq!(&packet[40..], unit);
            }
            packets += 1;
            true
        })
        .unwrap();
        assert_eq!(packets, 3);
    }
    assert_eq!(
        hevc.packetize(P_FRAME, false, 0, |_, _| panic!()),
        Err(VideoError::InvalidAccessUnit)
    );
}

#[test]
fn recovery_requires_a_codec_and_an_aligned_negotiated_packet_size() {
    // SAFETY: The callback never retains a pointer or calls the packetizer.
    unsafe {
        assert!(dl_video_create_fec(992, None).is_null());
        for size in [0, 64, 496, 513, 1407, 1424, 65504, u32::MAX] {
            assert!(dl_video_create_fec(size, Some(parity)).is_null());
        }
        for size in [512, 992, 1408] {
            let handle = dl_video_create_fec(size, Some(parity));
            assert!(!handle.is_null());
            dl_video_destroy(handle);
        }
    }
    assert!(Packetizer::new(1424).is_ok());
}

#[test]
fn protected_blocks_balance_shards_and_fall_back_above_four_full_blocks() {
    const STRIDE: usize = 528;
    const CAPACITY: usize = STRIDE - 32;
    let mut video = protected_video(512, parity);
    let mut sequence = 0u32;
    let cases: &[&[usize]] = &[
        &[1],
        &[2],
        &[3],
        &[5],
        &[7],
        &[10],
        &[11],
        &[211],
        &[212],
        &[107, 106],
        &[212, 212],
        &[142, 142, 141],
        &[160, 159, 159, 159],
        &[212; 4],
        &[849],
        &[1023],
        &[1023, 1],
        &[1023; 4],
        &[1],
    ];
    for (i, &blocks) in cases.iter().enumerate() {
        let frame = i as u32 + 1;
        let count: usize = blocks.iter().sum();
        let last = if i % 2 == 0 { CAPACITY } else { 33 };
        let unit = idr((count - 1) * CAPACITY + last - 8);
        let mut packets = Vec::new();
        video
            .packetize(&unit, true, 90000, |bytes, number| {
                assert_eq!(number, frame);
                packets.push(bytes.to_vec());
                true
            })
            .unwrap();
        let mut packets = packets.into_iter();
        let mut content = Vec::new();
        for (index, &data) in blocks.iter().enumerate() {
            let percent = if count > 848 { 0 } else { 20.max(200 / data) };
            let recovery = (percent * data).div_ceil(100);
            let mut check = [0xa5; STRIDE];
            for shard in 0..data + recovery {
                let packet = packets.next().unwrap();
                let final_data = index + 1 == blocks.len() && shard + 1 == data;
                assert_eq!(packet.len(), if final_data { 32 + last } else { STRIDE });
                assert_eq!(&packet[..2], &[0x90, 96]);
                assert_eq!(&packet[2..4], &(sequence as u16).to_be_bytes());
                assert_eq!(&packet[4..8], &90000u32.to_be_bytes());
                assert_eq!(&packet[8..16], &[0; 8]);
                assert_eq!(&packet[20..24], &frame.to_le_bytes());
                assert_eq!(
                    packet[27] as usize,
                    ((blocks.len() - 1) << 6) | (index << 4)
                );
                let fields = u32::from_le_bytes(packet[28..32].try_into().unwrap()) as usize;
                assert_eq!(fields, (data << 22) | (shard << 12) | (percent << 4));
                if shard < data {
                    assert_eq!(&packet[16..20], &(sequence << 8).to_le_bytes());
                    assert_eq!(
                        packet[24],
                        1 | if shard == 0 { 4 } else { 0 } | if shard + 1 == data { 2 } else { 0 }
                    );
                    assert_eq!(&packet[25..27], &[0, 0]);
                    for (expected, &byte) in check.iter_mut().zip(&packet) {
                        *expected ^= byte;
                    }
                    content.extend_from_slice(&packet[32..]);
                } else {
                    for byte in (16..20).chain(24..27).chain(32..STRIDE) {
                        assert_eq!(packet[byte], check[byte] ^ (shard - data) as u8);
                    }
                }
                sequence += 1;
            }
        }
        assert!(packets.next().is_none());
        let [lo, hi] = (last as u16).to_le_bytes();
        assert_eq!(&content[..8], &[1, 0, 0, 2, lo, hi, 0, 0]);
        assert_eq!(&content[8..], unit);
    }
    assert!(sequence > 4092);
}

#[test]
fn a_short_prediction_after_a_large_frame_has_fresh_zero_padding() {
    let mut video = protected_video(1408, parity);
    video
        .packetize(&idr(5 * 1392 - 8), true, 0, |_, _| true)
        .unwrap();
    let mut packets = Vec::new();
    video
        .packetize(P_FRAME, false, 1, |packet, frame| {
            assert_eq!(frame, 2);
            packets.push(packet.to_vec());
            true
        })
        .unwrap();
    assert_eq!(packets.len(), 3);
    assert_eq!(&packets[0][32..40], &[1, 0, 0, 1, 13, 0, 0, 0]);
    assert_eq!(&packets[0][40..], P_FRAME);
    for (i, p) in packets[1..].iter().enumerate() {
        assert_eq!(p.len(), 1424);
        assert!(p[45..].iter().all(|&b| b == 0xa5 ^ i as u8));
    }
}

#[test]
fn failed_codec_or_emitter_retires_the_block_and_requires_a_new_idr() {
    unsafe extern "C" fn single(
        ptr: *mut u8,
        length: usize,
        data: u32,
        recovery: u32,
        stride: u32,
    ) -> bool {
        // SAFETY: Forward only a synchronously lent block to the test codec.
        data == 1 && unsafe { parity(ptr, length, data, recovery, stride) }
    }
    let mut video = protected_video(992, single);
    // Fail before emitting two data and two recovery packets.
    assert_eq!(
        video.packetize(&idr(969), true, 0, |_, _| panic!()),
        Err(VideoError::Interrupted)
    );
    assert_eq!(
        video.packetize(P_FRAME, false, 1, |_, _| panic!()),
        Err(VideoError::NeedKeyframe)
    );
    let mut emitted = Vec::new();
    let error = video.packetize(IDR, true, 2, |packet, frame| {
        assert_eq!(frame, 2);
        emitted.push(packet[3]);
        emitted.len() < 2
    });
    assert_eq!(error, Err(VideoError::Interrupted));
    assert_eq!(emitted, [4, 5]);
    assert_eq!(
        video.packetize(P_FRAME, false, 3, |_, _| panic!()),
        Err(VideoError::NeedKeyframe)
    );
    video
        .packetize(IDR, true, 4, |packet, frame| {
            assert_eq!(frame, 3);
            emitted.push(packet[3]);
            true
        })
        .unwrap();
    assert_eq!(emitted, [4, 5, 7, 8, 9]);
}
