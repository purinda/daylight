//! One independent stream per direction. The caller serialises events, applies
//! backpressure before accepting more chunks and cancels on I/O failure or timeout.
//! Invalid chunks, truncation and digest errors discard the affected stream.
//! On those errors the adapter must also discard staging and notify the peer
//! of cancellation or close the sharing channel.

use crate::Directions;
use crate::wire::{MAX_CHUNK, MAX_FILE, MAX_NAME, Message};
use sha2::{Digest, Sha256};
use std::collections::VecDeque;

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
    InvalidProgress,
    NoCredit,
    Truncated,
    DigestMismatch,
}

/// Payloads deliberately have no Debug implementation. Never treat a display
/// name as a path. Keep bytes in private staging until Verified.
pub enum FileEvent {
    /// A crossed cancellation or progress that cannot resume a sender.
    Ignored {
        id: u64,
    },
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
    Progress {
        id: u64,
        offset: u64,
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

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    Offered,
    Streaming,
    AwaitingCommit,
}

// Bound the file bytes ahead of other traffic on the shared ordered channel.
// An acknowledgement replaces the cumulative offset, never adds to credit.
const WINDOW: u64 = 512 * 1024;

#[derive(Default, Clone, Copy)]
struct Window {
    offset: u64,
    written: u64,
}

impl Window {
    fn remaining(&self) -> u64 {
        WINDOW - (self.offset - self.written)
    }

    fn paused(&self) -> bool {
        self.remaining() < MAX_CHUNK as u64
    }

    fn progress(&mut self, offset: u64) -> Result<(), FileError> {
        if offset <= self.written || offset > self.offset {
            return Err(FileError::InvalidProgress);
        }
        self.written = offset;
        Ok(())
    }
}

struct Transfer {
    id: u64,
    size: u64,
    window: Window,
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
            window: Window::default(),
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
        let start = transfer.window.offset;
        if bytes.is_empty()
            || bytes.len() > MAX_CHUNK
            || offset.is_some_and(|value| value != start)
            || bytes.len() as u64 > transfer.size - start
        {
            self.active = None;
            return Err(FileError::InvalidChunk);
        }
        if bytes.len() as u64 > transfer.window.remaining() {
            if offset.is_none() {
                // The local caller can retry unchanged after a progress frame.
                return Err(FileError::NoCredit);
            }
            self.active = None;
            return Err(FileError::InvalidChunk);
        }
        transfer.hash.update(bytes);
        transfer.window.offset += bytes.len() as u64;
        Ok(start)
    }

    fn finish(&mut self, id: u64, reported: Option<[u8; 32]>) -> Result<[u8; 32], FileError> {
        let transfer = self.expect(id, Phase::Streaming)?;
        if transfer.window.offset != transfer.size {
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

// Bound the history of unacknowledged local cancellations even if the peer
// never replies. Retain just the counters needed to validate crossed replies.
const CANCEL_HISTORY: usize = 8;

struct CancelledSend {
    id: u64,
    phase: Phase,
    window: Window,
}

pub struct Files {
    outgoing: Lane,
    incoming: Lane,
    cancelled_sends: VecDeque<CancelledSend>,
    // Only one cancelled receive can have data in flight. The peer's next
    // offer on this ordered channel supersedes it. Keep enough state to
    // validate offsets and the digest without delivering bytes to the app.
    draining: Lane,
}

impl Files {
    pub(crate) fn new(grants: Directions) -> Self {
        Self {
            outgoing: Lane::new(grants.send),
            incoming: Lane::new(grants.receive),
            cancelled_sends: VecDeque::new(),
            draining: Lane::new(grants.receive),
        }
    }

    pub(crate) fn restrict(&mut self, allowed: Directions) {
        if !allowed.send {
            self.outgoing = Lane::new(false);
            self.cancelled_sends.clear();
        }
        if !allowed.receive {
            self.incoming = Lane::new(false);
            self.draining = Lane::new(false);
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
        self.incoming.expect(id, Phase::Offered)?;
        self.draining.active = self.incoming.active.take();
        Ok(Message::Decline { id })
    }

    pub fn chunk(&mut self, id: u64, bytes: Vec<u8>) -> Result<Message, FileError> {
        let offset = self.outgoing.chunk(id, None, &bytes)?;
        Ok(Message::Chunk { id, offset, bytes })
    }

    /// Check after each chunk, before reading another full block from disk.
    pub fn paused(&mut self, id: u64) -> Result<bool, FileError> {
        Ok(self.outgoing.expect(id, Phase::Streaming)?.window.paused())
    }

    /// Call only after a successful write to the private staging file.
    pub fn progress(&mut self, id: u64, offset: u64) -> Result<Message, FileError> {
        self.incoming
            .expect(id, Phase::Streaming)?
            .window
            .progress(offset)?;
        Ok(Message::Progress { id, offset })
    }

    pub fn finish(&mut self, id: u64) -> Result<Message, FileError> {
        let digest = self.outgoing.finish(id, None)?;
        Ok(Message::Finish { id, digest })
    }

    /// Call only after verification and successful local publication.
    pub fn committed(&mut self, id: u64) -> Result<Message, FileError> {
        self.incoming.expect(id, Phase::AwaitingCommit)?;
        self.draining.active = self.incoming.active.take();
        Ok(Message::Committed { id })
    }

    pub fn cancel(&mut self, id: u64, direction: Direction) -> Result<Message, FileError> {
        match direction {
            Direction::Send => {
                let transfer = self.outgoing.current(id)?;
                if self.cancelled_sends.len() == CANCEL_HISTORY {
                    self.cancelled_sends.pop_front();
                }
                self.cancelled_sends.push_back(CancelledSend {
                    id,
                    phase: transfer.phase,
                    window: transfer.window,
                });
                self.outgoing.active = None;
            }
            Direction::Receive => {
                self.incoming.current(id)?;
                self.draining.active = self.incoming.active.take();
            }
        }
        Ok(Message::Cancel {
            id,
            by_sender: direction == Direction::Send,
        })
    }

    /// Delayed messages are legal only for the exact direction, ID and
    /// phase that were valid when the local user stopped the transfer.
    fn crossed(&mut self, message: &Message) -> Result<Option<u64>, FileError> {
        if let Some(transfer) = &self.draining.active {
            let current = transfer.id;
            match message {
                Message::Chunk { id, offset, bytes } if *id == current => {
                    self.draining.chunk(*id, Some(*offset), bytes)?;
                    return Ok(Some(current));
                }
                Message::Finish { id, digest } if *id == current => {
                    self.draining.finish(*id, Some(*digest))?;
                    return Ok(Some(current));
                }
                Message::Cancel {
                    id,
                    by_sender: true,
                } if *id == current => {
                    self.draining.active = None;
                    return Ok(Some(current));
                }
                _ => {}
            }
        }
        let id = match message {
            Message::Accept { id }
            | Message::Decline { id }
            | Message::Progress { id, .. }
            | Message::Committed { id }
            | Message::Cancel {
                id,
                by_sender: false,
            } => *id,
            _ => return Ok(None),
        };
        let Some(index) = self.cancelled_sends.iter().position(|old| old.id == id) else {
            return Ok(None);
        };
        let cancelled = &mut self.cancelled_sends[index];
        match (message, cancelled.phase) {
            (Message::Accept { .. }, Phase::Offered) => {
                // A simultaneous receiver cancellation may follow its acceptance.
                cancelled.phase = Phase::Streaming;
            }
            (Message::Progress { offset, .. }, Phase::Streaming | Phase::AwaitingCommit) => {
                cancelled.window.progress(*offset)?;
            }
            (Message::Decline { .. }, Phase::Offered)
            | (Message::Committed { .. }, Phase::AwaitingCommit)
            | (Message::Cancel { .. }, _) => {
                self.cancelled_sends.remove(index);
            }
            _ => return Err(FileError::UnexpectedMessage),
        }
        Ok(Some(id))
    }

    pub fn receive(&mut self, message: Message) -> Result<FileEvent, FileError> {
        if let Some(id) = self.crossed(&message)? {
            return Ok(FileEvent::Ignored { id });
        }
        Ok(match message {
            Message::Offer { id, name, size } => {
                self.incoming.offer(id, &name, size)?;
                self.draining.active = None;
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
            Message::Progress { id, offset } => {
                let transfer = self.outgoing.current(id)?;
                if transfer.phase == Phase::Offered {
                    return Err(FileError::UnexpectedMessage);
                }
                transfer.window.progress(offset)?;
                if transfer.phase == Phase::AwaitingCommit || transfer.window.paused() {
                    FileEvent::Ignored { id }
                } else {
                    FileEvent::Progress { id, offset }
                }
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
                let (direction, lane) = if by_sender {
                    (Direction::Receive, &mut self.incoming)
                } else {
                    (Direction::Send, &mut self.outgoing)
                };
                lane.current(id)?;
                lane.active = None;
                FileEvent::Cancelled { id, direction }
            }
            Message::Clipboard { .. } => return Err(FileError::UnexpectedMessage),
        })
    }
}
