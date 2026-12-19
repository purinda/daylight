//! Plain text exchange on a single ordered, authenticated sharing channel.

use crate::Directions;
use crate::wire::{MAX_TEXT, Message};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClipboardError {
    Denied,
    InvalidText,
    TooLarge,
    StaleChange,
    UnexpectedMessage,
    OutOfOrder,
    SequenceExhausted,
}

/// The pasteboard adapter serialises reads, writes and change notifications.
/// Retain counters only, so neither endpoint needs to cache clipboard text.
pub struct Clipboard {
    grants: Directions,
    last_change: Option<u64>,
    sent: u64,
    received: u64,
}

impl Clipboard {
    pub(crate) fn new(grants: Directions) -> Self {
        Self {
            grants,
            last_change: None,
            sent: 0,
            received: 0,
        }
    }

    pub(crate) fn restrict(&mut self, allowed: Directions) {
        self.grants.send &= allowed.send;
        self.grants.receive &= allowed.receive;
    }

    /// Supply the monotonic change count associated with a validated local
    /// pasteboard read. Enqueue successful messages in sequence order.
    pub fn send(&mut self, change_count: u64, text: &str) -> Result<Message, ClipboardError> {
        if !self.grants.send {
            return Err(ClipboardError::Denied);
        }
        if self.last_change.is_some_and(|last| change_count <= last) {
            return Err(ClipboardError::StaleChange);
        }
        validate_text(text)?;
        self.sent = self
            .sent
            .checked_add(1)
            .ok_or(ClipboardError::SequenceExhausted)?;
        self.last_change = Some(change_count);
        Ok(Message::Clipboard {
            sequence: self.sent,
            text: text.to_owned(),
        })
    }

    /// Accept each sequence once, starting at one. After writing the text
    /// locally, call [Self::record_remote_write] before processing changes.
    pub fn receive(&mut self, message: Message) -> Result<String, ClipboardError> {
        if !self.grants.receive {
            return Err(ClipboardError::Denied);
        }
        let Message::Clipboard { sequence, text } = message else {
            return Err(ClipboardError::UnexpectedMessage);
        };
        if self.received.checked_add(1) != Some(sequence) {
            return Err(ClipboardError::OutOfOrder);
        }
        validate_text(&text)?;
        self.received = sequence;
        Ok(text)
    }

    /// Mark the count of a successful remote write on the local pasteboard.
    /// A fresh local copy of identical text gets a new count and can be sent.
    pub fn record_remote_write(&mut self, change_count: u64) {
        self.last_change = self.last_change.max(Some(change_count));
    }
}

fn validate_text(text: &str) -> Result<(), ClipboardError> {
    if text.len() > MAX_TEXT {
        return Err(ClipboardError::TooLarge);
    }
    if text.is_empty() || text.contains('\0') {
        return Err(ClipboardError::InvalidText);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ClipboardError::*;

    const BOTH: Directions = Directions {
        send: true,
        receive: true,
    };

    fn incoming(sequence: u64, text: &str) -> Message {
        Message::Clipboard {
            sequence,
            text: text.to_owned(),
        }
    }

    #[test]
    fn preserves_text_and_suppresses_remote_writes_in_both_directions() {
        let mut a = Clipboard::new(BOTH);
        let mut b = Clipboard::new(BOTH);
        let text = " こんにちは\t🌅\r\nCafe\u{301}\n ";
        assert_eq!(b.receive(a.send(0, text).unwrap()).unwrap(), text);
        b.record_remote_write(41);
        assert!(matches!(b.send(41, text), Err(StaleChange)));
        assert_eq!(a.receive(b.send(42, text).unwrap()).unwrap(), text);
        a.record_remote_write(1);
        assert!(matches!(a.send(1, text), Err(StaleChange)));
        assert_eq!(b.receive(a.send(2, "again").unwrap()).unwrap(), "again");
        a.record_remote_write(1);
        assert!(matches!(a.send(2, "again"), Err(StaleChange)));
        assert!(matches!(a.send(0, text), Err(StaleChange)));
    }

    #[test]
    fn permissions_are_independent() {
        let mut sender = Clipboard::new(Directions {
            send: true,
            receive: false,
        });
        let mut receiver = Clipboard::new(Directions {
            send: false,
            receive: true,
        });
        assert!(matches!(receiver.send(1, "private"), Err(Denied)));
        assert_eq!(sender.receive(incoming(1, "other")), Err(Denied));
        assert_eq!(
            receiver.receive(sender.send(1, "yes").unwrap()).unwrap(),
            "yes"
        );
    }

    #[test]
    fn limits_are_in_bytes_and_invalid_text_consumes_no_sequence() {
        let mut a = Clipboard::new(BOTH);
        let mut b = Clipboard::new(BOTH);
        let limit = "🌅".repeat(MAX_TEXT / 4);
        let too_large = format!("{limit}a");
        for (text, error) in [
            ("", InvalidText),
            ("x\0y", InvalidText),
            (too_large.as_str(), TooLarge),
        ] {
            assert_eq!(a.send(1, text).err(), Some(error));
            assert_eq!(b.receive(incoming(1, text)), Err(error));
        }
        assert_eq!(b.receive(a.send(1, &limit).unwrap()).unwrap(), limit);
    }

    #[test]
    fn rejects_replay_gaps_and_other_message_kinds() {
        let mut c = Clipboard::new(BOTH);
        assert_eq!(c.receive(Message::Accept { id: 1 }), Err(UnexpectedMessage));
        for sequence in [0, 2, u64::MAX] {
            assert_eq!(c.receive(incoming(sequence, "invalid")), Err(OutOfOrder));
        }
        assert_eq!(c.receive(incoming(1, "first")).unwrap(), "first");
        assert_eq!(c.receive(incoming(1, "replay")), Err(OutOfOrder));
        assert_eq!(c.receive(incoming(2, "next")).unwrap(), "next");
        c.received = u64::MAX;
        c.sent = u64::MAX;
        assert_eq!(c.receive(incoming(0, "wrap")), Err(OutOfOrder));
        assert!(matches!(c.send(1, "wrap"), Err(SequenceExhausted)));
    }
}
