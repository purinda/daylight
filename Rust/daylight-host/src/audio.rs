//! GameStream stereo audio recovery. Protect four encrypted Opus payloads
//! per block. Only the two parity datagrams carry the extra FEC header.

use std::{ptr, slice};

const RTP: usize = 12;
const FEC: usize = 12;
const DATA: usize = 4;
const PARITY: usize = 2;
const TOTAL: usize = DATA + PARITY;
const MAX_PAYLOAD: usize = 256;

type Encode = unsafe extern "C" fn(*mut u8, usize) -> bool;

#[repr(align(16))]
struct Shards([u8; TOTAL * MAX_PAYLOAD]);

pub struct AudioRecovery {
    shards: Shards,
    encode: Encode,
    duration: u32,
    stride: usize,
    count: usize,
    base: u16,
    timestamp: u32,
    ssrc: [u8; 4],
}

impl AudioRecovery {
    fn new(duration: u32, encode: Encode) -> Option<Self> {
        // 192 kbps stereo CBR plus the protocol's block padding.
        let stride = match duration {
            5 => 128,
            10 => 256,
            _ => return None,
        };
        Some(Self {
            shards: Shards([0; TOTAL * MAX_PAYLOAD]),
            encode,
            duration,
            stride,
            count: 0,
            base: 0,
            timestamp: 0,
            ssrc: [0; 4],
        })
    }

    fn packet_size(&self) -> usize {
        RTP + FEC + self.stride
    }

    fn push(&mut self, packet: &[u8], out: &mut [u8]) -> Option<usize> {
        let size = self.packet_size();
        if packet.len() != RTP + self.stride
            || packet[..2] != [0x80, 97]
            || out.len() < PARITY * size
        {
            return None;
        }
        let sequence = u16::from_be_bytes([packet[2], packet[3]]);
        let timestamp = u32::from_be_bytes(packet[4..8].try_into().ok()?);
        if self.count == 0 {
            if usize::from(sequence) % DATA != 0 {
                return None;
            }
            self.base = sequence;
            self.timestamp = timestamp;
            self.ssrc.copy_from_slice(&packet[8..RTP]);
        } else if sequence != self.base.wrapping_add(self.count as u16)
            || timestamp
                != self
                    .timestamp
                    .wrapping_add(self.duration * self.count as u32)
            || packet[8..RTP] != self.ssrc
        {
            return None;
        }
        let offset = self.count * self.stride;
        self.shards.0[offset..offset + self.stride].copy_from_slice(&packet[RTP..]);
        self.count += 1;
        if self.count < DATA {
            return Some(0);
        }
        self.count = 0;
        let block = &mut self.shards.0[..TOTAL * self.stride];
        // SAFETY: The creation contract requires a synchronous callback.
        // Its borrowed storage contains four filled rows and two output rows.
        if !unsafe { (self.encode)(block.as_mut_ptr(), block.len()) } {
            return None;
        }
        for (i, output) in out[..PARITY * size].chunks_exact_mut(size).enumerate() {
            // FEC datagrams do not advance the sequence of data packets.
            let seq = sequence.wrapping_add(1 + i as u16);
            output[..2].copy_from_slice(&[0x80, 127]);
            output[2..4].copy_from_slice(&seq.to_be_bytes());
            output[4..8].copy_from_slice(&self.timestamp.to_be_bytes());
            output[8..RTP].copy_from_slice(&self.ssrc);
            output[RTP..14].copy_from_slice(&[i as u8, 97]);
            output[14..16].copy_from_slice(&self.base.to_be_bytes());
            output[16..20].copy_from_slice(&self.timestamp.to_be_bytes());
            output[20..24].copy_from_slice(&self.ssrc);
            let begin = (DATA + i) * self.stride;
            output[RTP + FEC..].copy_from_slice(&block[begin..begin + self.stride]);
        }
        Some(size)
    }
}

/// # Safety
/// Keep the encoder callable until destruction. It must only write the two
/// parity rows and must never retain pointers, unwind or reenter this handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_audio_recovery_create(
    duration: u32,
    encode: Option<Encode>,
) -> *mut AudioRecovery {
    encode
        .and_then(|callback| AudioRecovery::new(duration, callback))
        .map_or(ptr::null_mut(), |state| Box::into_raw(Box::new(state)))
}

/// # Safety
/// Supply exclusive access to a live handle, an immutable packet and
/// disjoint writable result storage. Calls are synchronous and serial.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_audio_recovery_push(
    handle: *mut AudioRecovery,
    bytes: *const u8,
    length: usize,
    result: *mut u8,
    capacity: usize,
) -> i32 {
    // SAFETY: Caller retains the handle for the duration of the call.
    let Some(state) = (unsafe { handle.as_mut() }) else {
        return -1;
    };
    let needed = PARITY * state.packet_size();
    if bytes.is_null() || result.is_null() || length != RTP + state.stride || capacity < needed {
        return -1;
    }
    // SAFETY: Lengths are bounded by the negotiated packet duration. The two
    // buffers are nonoverlapping and borrowed only for this call.
    let packet = unsafe { slice::from_raw_parts(bytes, length) };
    let out = unsafe { slice::from_raw_parts_mut(result, needed) };
    state.push(packet, out).map_or(-1, |size| size as i32)
}

/// # Safety
/// Consume the original handle once after the final call, or pass null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dl_audio_recovery_destroy(handle: *mut AudioRecovery) {
    if !handle.is_null() {
        // SAFETY: Returns the original allocation to its owner.
        drop(unsafe { Box::from_raw(handle) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe extern "C" fn encode(bytes: *mut u8, len: usize) -> bool {
        // SAFETY: push supplies the full six-row block.
        let block = unsafe { slice::from_raw_parts_mut(bytes, len) };
        let stride = len / TOTAL;
        for (i, row) in block.chunks_exact(stride).take(DATA).enumerate() {
            if !row.iter().all(|v| *v == i as u8) {
                return false;
            }
        }
        block[4 * stride..5 * stride].fill(0xaa);
        block[5 * stride..].fill(0xbb);
        true
    }

    fn packet(seq: u16, ts: u32, stride: usize) -> Vec<u8> {
        let mut bytes = vec![0x80, 97];
        bytes.extend(seq.to_be_bytes());
        bytes.extend(ts.to_be_bytes());
        bytes.extend([1, 2, 3, 4]);
        bytes.resize(RTP + stride, (seq % 4) as u8);
        bytes
    }

    #[test]
    fn protects_only_payloads_across_sequence_and_timestamp_wrap() {
        for (duration, stride) in [(5, 128), (10, 256)] {
            let mut state = AudioRecovery::new(duration, encode).unwrap();
            let mut out = [0; 560];
            let first = u32::MAX - 2;
            for i in 0u16..8 {
                let sequence = 65532u16.wrapping_add(i);
                let timestamp = first.wrapping_add(duration * u32::from(i));
                let len = state
                    .push(&packet(sequence, timestamp, stride), &mut out)
                    .unwrap();
                if i % 4 < 3 {
                    assert_eq!(len, 0);
                    continue;
                }
                assert_eq!(len, 24 + stride);
                for index in 0..2 {
                    let data = &out[index * len..(index + 1) * len];
                    assert_eq!(&data[..2], &[0x80, 127]);
                    assert_eq!(
                        &data[2..4],
                        &sequence.wrapping_add(1 + index as u16).to_be_bytes()
                    );
                    assert_eq!(&data[12..14], &[index as u8, 97]);
                    assert_eq!(&data[14..16], &(sequence - 3).to_be_bytes());
                    assert_eq!(
                        &data[16..20],
                        &timestamp.wrapping_sub(3 * duration).to_be_bytes()
                    );
                    assert_eq!(&data[20..24], &[1, 2, 3, 4]);
                    assert!(data[24..].iter().all(|b| *b == [0xaa, 0xbb][index]));
                }
            }
        }
    }

    #[test]
    fn rejects_inconsistent_blocks_before_encoding() {
        assert!(AudioRecovery::new(20, encode).is_none());
        let mut state = AudioRecovery::new(5, encode).unwrap();
        let mut out = [0; 304];
        assert_eq!(state.push(&packet(1, 0, 128), &mut out), None);
        assert_eq!(state.push(&packet(0, 0, 256), &mut out), None);
        assert_eq!(state.push(&packet(0, 0, 128), &mut out[..303]), None);
        assert_eq!(state.push(&packet(0, 0, 128), &mut out), Some(0));
        assert_eq!(state.push(&packet(2, 5, 128), &mut out), None);
        assert_eq!(state.push(&packet(1, 10, 128), &mut out), None);
        let mut other = packet(1, 5, 128);
        other[11] ^= 1;
        assert_eq!(state.push(&other, &mut out), None);
        assert_eq!(state.push(&packet(1, 5, 128), &mut out), Some(0));
    }
}
