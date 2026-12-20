//! H.264 and HEVC GameStream packetisation for the encrypted stream.
//! The transport seals each returned RTP packet with its own fresh nonce.
//! Optional recovery shards cover a whole padded block before encryption.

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
const MAX_SHARDS: usize = 255;
const MAX_PROTECTED_DATA: usize = 212; // 212 data + ceil(20% parity) = 255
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

pub type EncodeShards = unsafe extern "C" fn(*mut u8, usize, u32, u32, u32) -> bool;

#[derive(Clone, Copy, PartialEq, Eq)]
enum VideoFormat {
    H264,
    Hevc,
}

/// Only these routing fields can be replaced in a parity shard. In
/// particular, the protected stream index and picture flags must survive.
struct Block {
    frame: u32,
    timestamp: u32,
    sequence: u32,
    indices: u8,
    data_count: usize,
    percentage: usize,
}

impl Block {
    fn route(&self, packet: &mut [u8], shard: usize) {
        let sequence = self.sequence.wrapping_add(shard as u32);
        packet[..2].copy_from_slice(&[0x90, 96]);
        packet[2..4].copy_from_slice(&(sequence as u16).to_be_bytes());
        packet[4..8].copy_from_slice(&self.timestamp.to_be_bytes());
        packet[8..RTP].fill(0);
        packet[20..24].copy_from_slice(&self.frame.to_le_bytes());
        packet[27] = self.indices;
        let info = (self.data_count << 22) | (shard << 12) | (self.percentage << 4);
        packet[28..32].copy_from_slice(&(info as u32).to_le_bytes());
    }

    fn data(&self, packet: &mut [u8], shard: usize, header: &[u8], remaining: &mut &[u8]) -> usize {
        self.route(packet, shard);
        let sequence = self.sequence.wrapping_add(shard as u32);
        // The continuous 24-bit stream index occupies bits 8..31.
        packet[16..20].copy_from_slice(&(sequence << 8).to_le_bytes());
        packet[24] = PICTURE
            | if shard == 0 { START } else { 0 }
            | if shard + 1 == self.data_count { END } else { 0 };
        packet[25..27].fill(0);
        let start = HEADER + header.len();
        packet[HEADER..start].copy_from_slice(header);
        let length = remaining.len().min(packet.len() - start);
        let end = start + length;
        packet[start..end].copy_from_slice(&remaining[..length]);
        *remaining = &remaining[length..];
        end
    }
}

/// A stream's counters and a reusable buffer for one packet or one FEC block.
pub struct Packetizer {
    format: VideoFormat,
    scratch: Vec<u8>,
    stride: usize,
    encode: Option<EncodeShards>,
    next_frame: u32,
    next_packet: u32,
    need_keyframe: bool,
}

impl Packetizer {
    /// The negotiated packet size includes the video header. RTP and
    /// encryption have already been accounted for by the client.
    pub fn new(packet_size: u32) -> Result<Self, VideoError> {
        Self::allocate(packet_size, VideoFormat::H264, None)
    }

    fn allocate(
        packet_size: u32,
        format: VideoFormat,
        encode: Option<EncodeShards>,
    ) -> Result<Self, VideoError> {
        let size = packet_size as usize;
        // Even the smallest IDR needs room for three NAL prefixes after
        // the eight-byte frame header. The size is aligned to 16 bytes.
        if size < VIDEO + FRAME + 12
            || size % 16 != 0
            || size + RTP + ENCRYPTION_OVERHEAD > MAX_UDP
            || (encode.is_some() && !(512..=1408).contains(&size))
        {
            return Err(VideoError::InvalidPacketSize);
        }
        let stride = RTP + size;
        let shards = if encode.is_some() { MAX_SHARDS } else { 1 };
        Ok(Self {
            format,
            scratch: vec![0; stride * shards],
            stride,
            encode,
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
        let capacity = self.stride - HEADER;
        if access_unit.len() > MAX_ACCESS_UNIT
            || access_unit.len() > capacity * MAX_BLOCK_PACKETS * MAX_BLOCKS - FRAME
        {
            return Err(VideoError::FrameTooLarge);
        }
        if self.need_keyframe && !keyframe {
            return Err(VideoError::NeedKeyframe);
        }
        let first = &access_unit[..access_unit.len().min(capacity - FRAME)];
        if !valid_prefix(first, keyframe, self.format) {
            return Err(VideoError::InvalidAccessUnit);
        }

        let size = access_unit.len() + FRAME;
        let packets = size.div_ceil(capacity);
        // A frame that cannot fit four protected blocks retains the original
        // data-only layout. The client supports 10-bit counts without parity.
        let encode = self
            .encode
            .filter(|_| packets <= MAX_PROTECTED_DATA * MAX_BLOCKS);
        let blocks = packets.div_ceil(if encode.is_some() {
            MAX_PROTECTED_DATA
        } else {
            MAX_BLOCK_PACKETS
        });
        let final_length = size - (packets - 1) * capacity;
        let frame = self.next_frame;
        self.next_frame = self.next_frame.wrapping_add(1);
        self.need_keyframe = true; // Cleared only after every callback succeeds.

        // The short frame header is present once per access unit. Latency
        // and the two reserved bytes are zero. Length includes this header
        // only when the whole frame fits in the first packet.
        let frame_type = if keyframe { 2 } else { 1 };
        let [lo, hi] = (final_length as u16).to_le_bytes();
        let frame_header = [1, 0, 0, frame_type, lo, hi, 0, 0];

        let mut remaining = access_unit;
        for index in 0..blocks {
            let (data_count, percentage) = if encode.is_some() {
                // Balance loss protection across the frame. The client rounds
                // the inferred parity count up, so even tiny frames get two.
                let data = packets / blocks + usize::from(index < packets % blocks);
                (data, 20.max(200 / data))
            } else {
                (
                    (packets - index * MAX_BLOCK_PACKETS).min(MAX_BLOCK_PACKETS),
                    0,
                )
            };
            let block = Block {
                frame,
                timestamp: timestamp90k,
                sequence: self.next_packet,
                indices: (((blocks - 1) << 6) | (index << 4)) as u8,
                data_count,
                percentage,
            };
            for shard in 0..data_count {
                let pos = if encode.is_some() {
                    shard * self.stride
                } else {
                    0
                };
                let packet = &mut self.scratch[pos..pos + self.stride];
                self.next_packet = self.next_packet.wrapping_add(1);
                let header: &[u8] = if index == 0 && shard == 0 {
                    &frame_header
                } else {
                    &[]
                };
                let end = block.data(packet, shard, header, &mut remaining);
                if encode.is_some() {
                    packet[end..].fill(0);
                } else if !emit(&packet[..end], frame) {
                    return Err(VideoError::Interrupted);
                }
            }

            if let Some(encode) = encode {
                let tail = if index + 1 == blocks {
                    HEADER + final_length
                } else {
                    self.stride
                };
                self.emit_protected(&block, encode, tail, &mut emit)?;
            }
        }
        self.need_keyframe = false;
        Ok(())
    }

    fn emit_protected(
        &mut self,
        block: &Block,
        encode: EncodeShards,
        last_data_length: usize,
        emit: &mut impl FnMut(&[u8], u32) -> bool,
    ) -> Result<(), VideoError> {
        let parity = (block.data_count * block.percentage).div_ceil(100);
        let total = block.data_count + parity;
        // Retire the entire block before passing any of it to the codec.
        // A partial or failed callback must never reuse packet indices.
        self.next_packet = self.next_packet.wrapping_add(parity as u32);
        let shards = &mut self.scratch[..total * self.stride];
        shards[block.data_count * self.stride..].fill(0);
        // SAFETY: Both FEC constructors require a synchronous encoder.
        // The full block is exclusively borrowed, including parity slots.
        if !unsafe {
            encode(
                shards.as_mut_ptr(),
                shards.len(),
                block.data_count as u32,
                parity as u32,
                self.stride as u32,
            )
        } {
            return Err(VideoError::Interrupted);
        }
        for (shard, packet) in shards.chunks_exact_mut(self.stride).enumerate() {
            if shard >= block.data_count {
                block.route(packet, shard);
            }
            let length = if shard + 1 == block.data_count {
                last_data_length
            } else {
                self.stride
            };
            if !emit(&packet[..length], block.frame) {
                return Err(VideoError::Interrupted);
            }
        }
        Ok(())
    }
}

// Moonlight inspects only the first packet for parameter sets and the
// IDR slice. A stream keeps the same negotiated format for its lifetime.
fn valid_prefix(first: &[u8], keyframe: bool, format: VideoFormat) -> bool {
    if !first.starts_with(&[0, 0, 1]) && !first.starts_with(&[0, 0, 0, 1]) {
        return false;
    }
    if format == VideoFormat::Hevc {
        // Each HEVC unit needs two header bytes. Reject the forbidden bit,
        // additional layers and a zero temporal_id_plus1 before using its type.
        let mut kinds = first
            .windows(5)
            .filter(|w| w[..3] == [0, 0, 1])
            .map_while(|w| (w[3] & 0x81 == 0 && (1..=7).contains(&w[4])).then_some(w[3] >> 1));
        return if keyframe {
            kinds.next() == Some(32)
                && kinds.next() == Some(33)
                && kinds.next() == Some(34)
                && matches!(kinds.next(), Some(19 | 20))
        } else {
            matches!(kinds.next(), Some(0..=9))
        };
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

/// Validate a reassembled first shard against the negotiated codec using
/// the same access-unit rules as the host packetizer.
///
/// # Safety
/// The caller lends the prefix bytes unchanged for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_video_valid_prefix(
    prefix: *const u8,
    length: usize,
    keyframe: bool,
    bitstream_format: u32,
) -> bool {
    let format = match bitstream_format {
        0 => VideoFormat::H264,
        1 => VideoFormat::Hevc,
        _ => return false,
    };
    if prefix.is_null() || length == 0 || length > MAX_UDP {
        return false;
    }
    // SAFETY: The caller supplies a readable slice for this synchronous check.
    valid_prefix(
        unsafe { slice::from_raw_parts(prefix, length) },
        keyframe,
        format,
    )
}

#[unsafe(no_mangle)]
pub extern "C" fn dl_video_create(packet_size: u32) -> *mut Packetizer {
    match Packetizer::new(packet_size) {
        Ok(video) => Box::into_raw(Box::new(video)),
        Err(_) => ptr::null_mut(),
    }
}

/// # Safety
/// The encoder must remain callable for the lifetime of this handle. It
/// borrows exactly (data + parity) * stride bytes, writes only the trailing
/// parity slots and must not retain pointers, re-enter the handle or unwind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_video_create_fec(
    packet_size: u32,
    encode: Option<EncodeShards>,
) -> *mut Packetizer {
    // SAFETY: The caller supplies the same callback contract.
    unsafe { dl_video_create_fec_for_format(packet_size, 0, encode) }
}

/// Bind the packetizer to the ANNOUNCE bitStreamFormat value.
///
/// # Safety
/// The callback must obey the borrowing and lifetime contract of
/// [`dl_video_create_fec`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_video_create_fec_for_format(
    packet_size: u32,
    bitstream_format: u32,
    encode: Option<EncodeShards>,
) -> *mut Packetizer {
    let format = match bitstream_format {
        0 => VideoFormat::H264,
        1 => VideoFormat::Hevc,
        _ => return ptr::null_mut(),
    };
    if encode.is_none() {
        return ptr::null_mut();
    }
    match Packetizer::allocate(packet_size, format, encode) {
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
