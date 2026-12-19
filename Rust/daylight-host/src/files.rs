//! One independent stream per direction. The caller serialises events, applies
//! backpressure before accepting more chunks and cancels on I/O failure or timeout.
//! Invalid chunks, truncation and digest errors discard the affected stream.
//! On those errors the adapter must also discard staging and notify the peer
//! of cancellation or close the sharing channel.

use crate::Directions;
use crate::wire::{MAX_CHUNK, MAX_FILE, MAX_NAME, Message};
use sha2::{Digest, Sha256};

/// Relative to this endpoint. Both endpoints may offer the same ID at once.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Direction {
    Send,
    Receive,
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum FileError {
    Denied,
    Busy,
    StaleId,
    InvalidName,
    TooLarge,
    UnexpectedMessage,
    InvalidChunk,
    Truncated,
    DigestMismatch,
}

/// Payloads deliberately have no Debug implementation. Never treat a display
/// name as a path. Keep bytes in private staging until Verified.
pub enum FileEvent {
    Offered {
        id: u64,
        name: String,
        size: u64,
    },
    Accepted {
        id: u64,
    },
    Declined {
        id: u64,
    },
    Chunk {
        id: u64,
        offset: u64,
        bytes: Vec<u8>,
    },
    Verified {
        id: u64,
    },
    Committed {
        id: u64,
    },
    Cancelled {
        id: u64,
        direction: Direction,
    },
}

#[derive(PartialEq, Eq)]
enum Phase {
    Offered,
    Streaming,
    AwaitingCommit,
}

struct Transfer {
    id: u64,
    size: u64,
    offset: u64,
    phase: Phase,
    hash: Sha256,
}

struct Lane {
    allowed: bool,
    last_id: u64,
    active: Option<Transfer>,
}

impl Lane {
    fn new(allowed: bool) -> Self {
        Self {
            allowed,
            last_id: 0,
            active: None,
        }
    }

    fn offer(&mut self, id: u64, name: &str, size: u64) -> Result<(), FileError> {
        if !self.allowed {
            return Err(FileError::Denied);
        }
        if id <= self.last_id {
            return Err(FileError::StaleId);
        }
        if self.active.is_some() {
            return Err(FileError::Busy);
        }
        if size > MAX_FILE {
            return Err(FileError::TooLarge);
        }
        if name.is_empty()
            || name.len() > MAX_NAME
            || name != name.trim()
            || matches!(name, "." | "..")
            || name.chars().any(|c| {
                c.is_control()
                    || matches!(c,
                        '/' | '\\' | ':' | '\u{061c}' | '\u{200e}'..='\u{200f}' |
                        '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
                    )
            })
        {
            return Err(FileError::InvalidName);
        }
        self.last_id = id;
        self.active = Some(Transfer {
            id,
            size,
            offset: 0,
            phase: Phase::Offered,
            hash: Sha256::new(),
        });
        Ok(())
    }

    fn current(&mut self, id: u64) -> Result<&mut Transfer, FileError> {
        if !self.allowed {
            return Err(FileError::Denied);
        }
        self.active
            .as_mut()
            .filter(|t| t.id == id)
            .ok_or(FileError::StaleId)
    }

    fn expect(&mut self, id: u64, phase: Phase) -> Result<&mut Transfer, FileError> {
        let transfer = self.current(id)?;
        if transfer.phase != phase {
            return Err(FileError::UnexpectedMessage);
        }
        Ok(transfer)
    }

    fn accept(&mut self, id: u64) -> Result<(), FileError> {
        self.expect(id, Phase::Offered)?.phase = Phase::Streaming;
        Ok(())
    }

    fn remove(&mut self, id: u64, phase: Phase) -> Result<(), FileError> {
        self.expect(id, phase)?;
        self.active = None;
        Ok(())
    }

    fn chunk(&mut self, id: u64, offset: Option<u64>, bytes: &[u8]) -> Result<u64, FileError> {
        let transfer = self.expect(id, Phase::Streaming)?;
        let start = transfer.offset;
        if bytes.is_empty()
            || bytes.len() > MAX_CHUNK
            || offset.is_some_and(|value| value != start)
            || bytes.len() as u64 > transfer.size - start
        {
            self.active = None;
            return Err(FileError::InvalidChunk);
        }
        transfer.hash.update(bytes);
        transfer.offset += bytes.len() as u64;
        Ok(start)
    }

    fn finish(&mut self, id: u64, reported: Option<[u8; 32]>) -> Result<[u8; 32], FileError> {
        let transfer = self.expect(id, Phase::Streaming)?;
        if transfer.offset != transfer.size {
            self.active = None;
            return Err(FileError::Truncated);
        }
        let digest: [u8; 32] = std::mem::take(&mut transfer.hash).finalize().into();
        if reported.is_some_and(|value| value != digest) {
            self.active = None;
            return Err(FileError::DigestMismatch);
        }
        transfer.phase = Phase::AwaitingCommit;
        Ok(digest)
    }
}

pub struct Files {
    outgoing: Lane,
    incoming: Lane,
}

impl Files {
    pub(crate) fn new(grants: Directions) -> Self {
        Self {
            outgoing: Lane::new(grants.send),
            incoming: Lane::new(grants.receive),
        }
    }

    pub(crate) fn restrict(&mut self, allowed: Directions) {
        if !allowed.send {
            self.outgoing = Lane::new(false);
        }
        if !allowed.receive {
            self.incoming = Lane::new(false);
        }
    }

    pub fn offer(&mut self, name: &str, size: u64) -> Result<Message, FileError> {
        let id = self
            .outgoing
            .last_id
            .checked_add(1)
            .ok_or(FileError::StaleId)?;
        self.outgoing.offer(id, name, size)?;
        Ok(Message::Offer {
            id,
            name: name.to_owned(),
            size,
        })
    }

    /// Call after explicit consent and reserving local staging for this offer.
    pub fn accept(&mut self, id: u64) -> Result<Message, FileError> {
        self.incoming.accept(id)?;
        Ok(Message::Accept { id })
    }

    pub fn decline(&mut self, id: u64) -> Result<Message, FileError> {
        self.incoming.remove(id, Phase::Offered)?;
        Ok(Message::Decline { id })
    }

    pub fn chunk(&mut self, id: u64, bytes: Vec<u8>) -> Result<Message, FileError> {
        let offset = self.outgoing.chunk(id, None, &bytes)?;
        Ok(Message::Chunk { id, offset, bytes })
    }

    pub fn finish(&mut self, id: u64) -> Result<Message, FileError> {
        let digest = self.outgoing.finish(id, None)?;
        Ok(Message::Finish { id, digest })
    }

    /// Call only after verification and successful local publication.
    pub fn committed(&mut self, id: u64) -> Result<Message, FileError> {
        self.incoming.remove(id, Phase::AwaitingCommit)?;
        Ok(Message::Committed { id })
    }

    pub fn cancel(&mut self, id: u64, direction: Direction) -> Result<Message, FileError> {
        let lane = match direction {
            Direction::Send => &mut self.outgoing,
            Direction::Receive => &mut self.incoming,
        };
        lane.current(id)?;
        lane.active = None;
        Ok(Message::Cancel {
            id,
            by_sender: direction == Direction::Send,
        })
    }

    pub fn receive(&mut self, message: Message) -> Result<FileEvent, FileError> {
        Ok(match message {
            Message::Offer { id, name, size } => {
                self.incoming.offer(id, &name, size)?;
                FileEvent::Offered { id, name, size }
            }
            Message::Accept { id } => {
                self.outgoing.accept(id)?;
                FileEvent::Accepted { id }
            }
            Message::Decline { id } => {
                self.outgoing.remove(id, Phase::Offered)?;
                FileEvent::Declined { id }
            }
            Message::Chunk { id, offset, bytes } => {
                self.incoming.chunk(id, Some(offset), &bytes)?;
                FileEvent::Chunk { id, offset, bytes }
            }
            Message::Finish { id, digest } => {
                self.incoming.finish(id, Some(digest))?;
                FileEvent::Verified { id }
            }
            Message::Committed { id } => {
                self.outgoing.remove(id, Phase::AwaitingCommit)?;
                FileEvent::Committed { id }
            }
            Message::Cancel { id, by_sender } => {
                let direction = if by_sender {
                    Direction::Receive
                } else {
                    Direction::Send
                };
                self.cancel(id, direction)?;
                FileEvent::Cancelled { id, direction }
            }
            Message::Clipboard { .. } => return Err(FileError::UnexpectedMessage),
        })
    }
}
