//! Daylight sharing v1, inside an ordered authenticated channel.
//!
//! A fixed header carries version, kind, tail length and a sequence/transfer
//! ID, in network byte order. Validate lengths before allocating the tail.
//! Transport framing is independent of session consent and transfer state.
use std::io::{self, ErrorKind, Read};

pub const MAX_TEXT: usize = 32 * 1024;
pub const MAX_NAME: usize = 255;
pub const MAX_CHUNK: usize = 64 * 1024;
pub const MAX_FILE: u64 = 8 * 1024 * 1024 * 1024;

const VERSION: u8 = 1;
const HEADER: usize = 14;
pub const MAX_FRAME: usize = HEADER + 8 + MAX_CHUNK;
const TEXT: u8 = 1;
const OFFER: u8 = 2;
const ACCEPT: u8 = 3;
const DECLINE: u8 = 4;
const CHUNK: u8 = 5;
const FINISH: u8 = 6;
const COMMITTED: u8 = 7;
const CANCEL_SENDER: u8 = 8;
const CANCEL_RECEIVER: u8 = 9;
const PROGRESS: u8 = 10;

/// Deliberately lacks Debug to avoid accidental logging of user data.
#[derive(PartialEq, Eq)]
pub enum Message {
    Clipboard {
        sequence: u64,
        text: String,
    },
    Offer {
        id: u64,
        name: String,
        size: u64,
    },
    Accept {
        id: u64,
    },
    Decline {
        id: u64,
    },
    Chunk {
        id: u64,
        offset: u64,
        bytes: Vec<u8>,
    },
    /// Cumulative contiguous bytes written at the receiver.
    Progress {
        id: u64,
        offset: u64,
    },
    Finish {
        id: u64,
        digest: [u8; 32],
    },
    Committed {
        id: u64,
    },
    Cancel {
        id: u64,
        by_sender: bool,
    },
}

fn invalid() -> io::Error {
    io::Error::new(ErrorKind::InvalidData, "invalid sharing frame")
}

fn validate(kind: u8, id: u64, len: usize) -> io::Result<()> {
    let valid = match kind {
        TEXT => (1..=MAX_TEXT).contains(&len),
        OFFER => (9..=8 + MAX_NAME).contains(&len),
        CHUNK => (9..=8 + MAX_CHUNK).contains(&len),
        PROGRESS => len == 8,
        FINISH => len == 32,
        ACCEPT | DECLINE | COMMITTED | CANCEL_SENDER | CANCEL_RECEIVER => len == 0,
        _ => false,
    };
    if !valid || id == 0 {
        return Err(invalid());
    }
    Ok(())
}

fn read_array<const N: usize>(input: &mut impl Read) -> io::Result<[u8; N]> {
    let mut bytes = [0; N];
    input.read_exact(&mut bytes)?;
    Ok(bytes)
}

fn read_bytes(input: &mut impl Read, len: usize) -> io::Result<Vec<u8>> {
    let mut bytes = vec![0; len];
    input.read_exact(&mut bytes)?;
    Ok(bytes)
}

fn progress_offset(offset: u64) -> io::Result<u64> {
    (1..=MAX_FILE)
        .contains(&offset)
        .then_some(offset)
        .ok_or_else(invalid)
}

impl Message {
    pub fn encode(&self) -> io::Result<Vec<u8>> {
        let (kind, id, number, payload): (u8, u64, Option<u64>, &[u8]) = match self {
            Self::Clipboard { sequence, text } => (TEXT, *sequence, None, text.as_bytes()),
            Self::Offer { id, name, size } => (OFFER, *id, Some(*size), name.as_bytes()),
            Self::Accept { id } => (ACCEPT, *id, None, &[]),
            Self::Decline { id } => (DECLINE, *id, None, &[]),
            Self::Chunk { id, offset, bytes } => (CHUNK, *id, Some(*offset), bytes),
            Self::Progress { id, offset } => (PROGRESS, *id, Some(progress_offset(*offset)?), &[]),
            Self::Finish { id, digest } => (FINISH, *id, None, digest),
            Self::Committed { id } => (COMMITTED, *id, None, &[]),
            Self::Cancel { id, by_sender } => (
                if *by_sender {
                    CANCEL_SENDER
                } else {
                    CANCEL_RECEIVER
                },
                *id,
                None,
                &[],
            ),
        };
        let len = payload.len() + if number.is_some() { 8 } else { 0 };
        validate(kind, id, len)?;
        let mut bytes = Vec::with_capacity(HEADER + len);
        bytes.extend([VERSION, kind]);
        bytes.extend((len as u32).to_be_bytes());
        bytes.extend(id.to_be_bytes());
        if let Some(value) = number {
            bytes.extend(value.to_be_bytes());
        }
        bytes.extend_from_slice(payload);
        Ok(bytes)
    }

    /// Read exactly one frame. Any read or framing error is terminal for
    /// this channel. Never try to resynchronise on untrusted payload data.
    pub fn read_from(mut input: impl Read) -> io::Result<Self> {
        let [version, kind] = read_array(&mut input)?;
        if version != VERSION {
            return Err(invalid());
        }
        let len = u32::from_be_bytes(read_array(&mut input)?) as usize;
        let id = u64::from_be_bytes(read_array(&mut input)?);
        validate(kind, id, len)?;
        let text = |bytes| String::from_utf8(bytes).map_err(|_| invalid());
        Ok(match kind {
            TEXT => Self::Clipboard {
                sequence: id,
                text: text(read_bytes(&mut input, len)?)?,
            },
            OFFER | CHUNK => {
                let value = u64::from_be_bytes(read_array(&mut input)?);
                let data = read_bytes(&mut input, len - 8)?;
                if kind == OFFER {
                    Self::Offer {
                        id,
                        name: text(data)?,
                        size: value,
                    }
                } else {
                    Self::Chunk {
                        id,
                        offset: value,
                        bytes: data,
                    }
                }
            }
            ACCEPT => Self::Accept { id },
            PROGRESS => Self::Progress {
                id,
                offset: progress_offset(u64::from_be_bytes(read_array(&mut input)?))?,
            },
            DECLINE => Self::Decline { id },
            FINISH => Self::Finish {
                id,
                digest: read_array(&mut input)?,
            },
            COMMITTED => Self::Committed { id },
            CANCEL_SENDER | CANCEL_RECEIVER => Self::Cancel {
                id,
                by_sender: kind == CANCEL_SENDER,
            },
            _ => return Err(invalid()),
        })
    }
}
