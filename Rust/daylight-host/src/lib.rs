//! Session authority for the host embedded in Daylight.app.
//!
//! The owner serialises calls. Authentication and macOS resource management
//! belong to the adapters. This library never starts a service on load.
#![deny(unsafe_op_in_unsafe_fn)]

#[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
compile_error!("Daylight hosting requires an Apple silicon Mac");

pub mod audio;
pub mod clipboard;
pub mod control;
mod ffi;
pub mod files;
pub mod input;
pub mod launch;
mod share_ffi;
mod sharing;
pub mod video;
pub mod wire;
pub use sharing::{Directions, Permissions, Sharing};

use std::sync::Arc;

/// SHA-256 fingerprint of an authenticated, paired certificate. The transport
/// must derive this from the verified certificate, never a peer-supplied ID.
#[derive(Clone, Copy, Eq, PartialEq)]
pub struct PeerId(pub [u8; 32]);

/// Local work token. Holding a token retains neither the session nor its data.
/// Allocation identity makes old callbacks invalid even across host instances.
#[derive(Clone)]
pub struct SessionKey(Arc<()>);

#[derive(Debug, Eq, PartialEq, Clone, Copy)]
pub enum Status {
    Stopped,
    Available,
    InSession,
}

#[derive(Debug, Eq, PartialEq, Clone, Copy)]
pub enum HostError {
    AlreadyStarted,
    Stopped,
    Busy,
    StaleSession,
}

struct Session {
    peer: PeerId,
    key: SessionKey,
    sharing: Sharing,
    launch: Option<launch::LaunchConfig>,
}

#[derive(Default)]
enum State {
    #[default]
    Stopped,
    Available,
    Active(Box<Session>),
}

#[derive(Default)]
pub struct Host {
    state: State,
    launch_keys: std::collections::HashSet<[u8; 32]>,
}

impl Host {
    pub fn status(&self) -> Status {
        match self.state {
            State::Stopped => Status::Stopped,
            State::Available => Status::Available,
            State::Active(_) => Status::InSession,
        }
    }

    /// Prepare the session authority. This step performs no network I/O.
    pub fn start(&mut self) -> Result<(), HostError> {
        if !matches!(self.state, State::Stopped) {
            return Err(HostError::AlreadyStarted);
        }
        self.state = State::Available;
        Ok(())
    }

    /// Admit only after transport authentication and local authorisation.
    /// Supply None for clients without the authenticated Daylight extension.
    pub fn admit(
        &mut self,
        peer: PeerId,
        local_grants: Permissions,
        peer_grants: Option<Permissions>,
    ) -> Result<SessionKey, HostError> {
        match self.state {
            State::Stopped => return Err(HostError::Stopped),
            State::Active(_) => return Err(HostError::Busy),
            State::Available => {}
        }

        let key = SessionKey(Arc::new(()));
        self.state = State::Active(Box::new(Session {
            peer,
            key: key.clone(),
            sharing: Sharing::new(local_grants.negotiate(peer_grants.unwrap_or_default())),
            launch: None,
        }));
        Ok(key)
    }

    fn session(&mut self, key: &SessionKey) -> Result<&mut Session, HostError> {
        match &mut self.state {
            State::Active(s) if Arc::ptr_eq(&s.key.0, &key.0) => Ok(s),
            _ => Err(HostError::StaleSession),
        }
    }

    /// Recheck the capability after every asynchronous handoff.
    pub fn sharing(&mut self, key: &SessionKey) -> Result<&mut Sharing, HostError> {
        Ok(&mut self.session(key)?.sharing)
    }

    pub fn disconnect(&mut self, key: &SessionKey) -> Result<(), HostError> {
        self.session(key)?;
        self.state = State::Available;
        Ok(())
    }

    /// End a revoked peer's current session. The trust store is responsible
    /// for rejecting any subsequent authentication by the revoked identity.
    pub fn revoke(&mut self, peer: PeerId) -> bool {
        if matches!(&self.state, State::Active(s) if s.peer == peer) {
            self.state = State::Available;
            return true;
        }
        false
    }

    pub fn stop(&mut self) {
        self.state = State::Stopped;
    }
}
