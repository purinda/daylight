//! H.264 GameStream packetisation for the encrypted loopback stream.
//! The transport seals each returned RTP packet with its own fresh nonce.
//! Data-only blocks retain the wire format's sequencing and block numbers.

use std::{ffi::c_void, ptr, slice};

const RTP: usize = 16; // 12-byte RTP header and a four-byte extension
const VIDEO: usize = 16;
const HEADER: usize = RTP + VIDEO;
const FRAME: usize = 8;
const PICTURE: u8 = 0x01;
const END: u8 = 0x02;
const START: u8 = 0x04;
const MAX_BLOCK_PACKETS: usize = 1023; // 10-bit count in fecInfo
const MAX_BLOCKS: usize = 4; // 2-bit final block index
const MAX_ACCESS_UNIT: usize = 32 * 1024 * 1024;
const MAX_UDP: usize = 65507;
const ENCRYPTION_OVERHEAD: usize = 32;

#[derive(Debug, Eq, PartialEq)]
pub enum VideoError {
    InvalidPacketSize,
    InvalidAccessUnit,
    FrameTooLarge,
    NeedKeyframe,
    Interrupted,
}

/// A stream's counters and a single reusable datagram buffer.
pub struct Packetizer {
    packet: Vec<u8>,
    next_frame: u32,
    next_packet: u32,
    need_keyframe: bool,
}

impl Packetizer {
    /// The negotiated packet size includes the video header. RTP and
    /// encryption have already been accounted for by the client.
    pub fn new(packet_size: u32) -> Result<Self, VideoError> {
        let size = packet_size as usize;
        // Even the smallest IDR needs room for three NAL prefixes after
        // the eight-byte frame header. The size is aligned to 16 bytes.
        if size < VIDEO + FRAME + 12 || size % 16 != 0 || size + RTP + ENCRYPTION_OVERHEAD > MAX_UDP
        {
            return Err(VideoError::InvalidPacketSize);
        }
        let mut packet = vec![0; RTP + size];
        packet[0] = 0x90; // RTP version 2 with extension
        packet[1] = 96;
        Ok(Self {
            packet,
            next_frame: 1,
            next_packet: 0,
            need_keyframe: true,
        })
    }

    pub fn packetize(
        &mut self,
        access_unit: &[u8],
        keyframe: bool,
        timestamp90k: u32,
        mut emit: impl FnMut(&[u8], u32) -> bool,
    ) -> Result<(), VideoError> {
        let capacity = self.packet.len() - HEADER;
        if access_unit.len() > MAX_ACCESS_UNIT
            || access_unit.len() > capacity * MAX_BLOCK_PACKETS * MAX_BLOCKS - FRAME
        {
            return Err(VideoError::FrameTooLarge);
        }
        if self.need_keyframe && !keyframe {
            return Err(VideoError::NeedKeyframe);
        }
        let first = &access_unit[..access_unit.len().min(capacity - FRAME)];
        if !valid_prefix(first, keyframe) {
            return Err(VideoError::InvalidAccessUnit);
        }

        let size = access_unit.len() + FRAME;
        let packets = size.div_ceil(capacity);
        let last_block = (packets - 1) / MAX_BLOCK_PACKETS;
        let final_length = size - (packets - 1) * capacity;
        let frame = self.next_frame;
        self.next_frame = self.next_frame.wrapping_add(1);

        // The short frame header is present once per access unit. Latency
        // and the two reserved bytes are zero. Length includes this header
        // only when the whole frame fits in the first packet.
        let packet = &mut self.packet;
        packet[4..8].copy_from_slice(&timestamp90k.to_be_bytes());
        packet[20..24].copy_from_slice(&frame.to_le_bytes());
        let frame_type = if keyframe { 2 } else { 1 };
        let [lo, hi] = (final_length as u16).to_le_bytes();
        packet[HEADER..HEADER + FRAME].copy_from_slice(&[1, 0, 0, frame_type, lo, hi, 0, 0]);

        let mut remaining = access_unit;
        for index in 0..packets {
            let block = index / MAX_BLOCK_PACKETS;
            let shard = index % MAX_BLOCK_PACKETS;
            let count = (packets - block * MAX_BLOCK_PACKETS).min(MAX_BLOCK_PACKETS);
            let sequence = self.next_packet;
            self.next_packet = sequence.wrapping_add(1);
            packet[2..4].copy_from_slice(&(sequence as u16).to_be_bytes());
            // GameStream carries the continuous 24-bit packet index in bits 8..31.
            packet[16..20].copy_from_slice(&(sequence << 8).to_le_bytes());
            packet[24] = PICTURE
                | if shard == 0 { START } else { 0 }
                | if shard + 1 == count { END } else { 0 };
            packet[27] = ((last_block << 6) | (block << 4)) as u8;
            let fec_info = ((count as u32) << 22) | ((shard as u32) << 12);
            packet[28..32].copy_from_slice(&fec_info.to_le_bytes());

            let start = HEADER + if index == 0 { FRAME } else { 0 };
            let length = remaining.len().min(packet.len() - start);
            let end = start + length;
            packet[start..end].copy_from_slice(&remaining[..length]);
            remaining = &remaining[length..];
            if !emit(&packet[..end], frame) {
                self.need_keyframe = true;
                return Err(VideoError::Interrupted);
            }
        }
        self.need_keyframe = false;
        Ok(())
    }
}

// Moonlight inspects only the first packet for SPS, PPS and the IDR slice.
// Allow three- and four-byte Annex B prefixes and optional AUD/SEI metadata.
fn valid_prefix(first: &[u8], keyframe: bool) -> bool {
    if !first.starts_with(&[0, 0, 1]) && !first.starts_with(&[0, 0, 0, 1]) {
        return false;
    }
    let mut kinds = first
        .windows(4)
        .filter(|w| w[..3] == [0, 0, 1])
        .map(|w| w[3] & 0x1f)
        .filter(|kind| !matches!(kind, 6 | 9));
    if keyframe {
        kinds.next() == Some(7) && kinds.next() == Some(8) && kinds.next() == Some(5)
    } else {
        kinds.next() == Some(1)
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn dl_video_create(packet_size: u32) -> *mut Packetizer {
    match Packetizer::new(packet_size) {
        Ok(video) => Box::into_raw(Box::new(video)),
        Err(_) => ptr::null_mut(),
    }
}

/// # Safety
/// Pass null or the original handle once after all calls finish.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_video_destroy(video: *mut Packetizer) {
    if !video.is_null() {
        // SAFETY: Consumes the allocation returned by dl_video_create.
        drop(unsafe { Box::from_raw(video) });
    }
}

/// # Safety
/// The caller owns the handle exclusively and lends the unchanged access
/// unit and context for the entire call. The synchronous callback must not
/// retain the packet pointer, re-enter the handle or unwind across the ABI.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_video_packetize(
    video: *mut Packetizer,
    access_unit: *const u8,
    length: usize,
    keyframe: bool,
    timestamp90k: u32,
    context: *mut c_void,
    emit: Option<unsafe extern "C" fn(*mut c_void, *const u8, usize, u32) -> bool>,
) -> bool {
    // SAFETY: The owner serialises use of this handle and its callbacks.
    let (Some(video), Some(emit)) = (unsafe { video.as_mut() }, emit) else {
        return false;
    };
    if access_unit.is_null() || length == 0 || length > MAX_ACCESS_UNIT {
        return false;
    }
    // SAFETY: The caller guarantees a valid input slice until return.
    let data = unsafe { slice::from_raw_parts(access_unit, length) };
    video
        .packetize(data, keyframe, timestamp90k, |rtp, frame| {
            // SAFETY: Both borrows are valid for this synchronous invocation.
            unsafe { emit(context, rtp.as_ptr(), rtp.len(), frame) }
        })
        .is_ok()
}
