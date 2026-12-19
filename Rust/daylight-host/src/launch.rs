//! Authenticated GameStream operations for the single Desktop application.
//! The caller supplies the verified client fingerprint and the host's bound
//! RTSP address. Neither may be selected by a request parameter.

use crate::{Host, HostError, PeerId, Permissions, SessionKey, State, control::DESKTOP_ID};
use sha2::{Digest, Sha256};
use std::net::{IpAddr, SocketAddr};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LaunchError {
    Stopped,
    Busy,
    Unauthorized,
    NoSession,
    InvalidApp,
    InvalidMode,
    InvalidKey,
    InvalidKeyId,
    InvalidEndpoint,
    ReusedKey,
    KeyHistoryFull,
}

impl From<HostError> for LaunchError {
    fn from(error: HostError) -> Self {
        match error {
            HostError::Stopped => Self::Stopped,
            HostError::Busy | HostError::AlreadyStarted => Self::Busy,
            HostError::StaleSession => Self::NoSession,
        }
    }
}

/// Session material from authenticated launch parameters. Never log it.
pub struct LaunchConfig {
    width: u16,
    height: u16,
    fps: u16,
    input_key: [u8; 16],
    input_iv: [u8; 16],
}

impl LaunchConfig {
    pub fn parse(appid: &str, mode: &str, rikey: &str, rikeyid: &str) -> Result<Self, LaunchError> {
        if appid != DESKTOP_ID.to_string() {
            return Err(LaunchError::InvalidApp);
        }
        let mut parts = mode.split('x');
        let mut component = || {
            let part = parts.next().ok_or(LaunchError::InvalidMode)?;
            if part.len() > 4 || !part.bytes().all(|b| b.is_ascii_digit()) {
                return Err(LaunchError::InvalidMode);
            }
            part.parse::<u16>().map_err(|_| LaunchError::InvalidMode)
        };
        let (width, height, fps) = (component()?, component()?, component()?);
        if parts.next().is_some()
            || ![width, height]
                .into_iter()
                .all(|n| (2..=4096).contains(&n) && n % 2 == 0)
            || !(1..=240).contains(&fps)
        {
            return Err(LaunchError::InvalidMode);
        }

        if rikey.len() != 32 || !rikey.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(LaunchError::InvalidKey);
        }
        let mut input_key = [0; 16];
        for (index, byte) in input_key.iter_mut().enumerate() {
            let start = 2 * index;
            *byte = u8::from_str_radix(&rikey[start..start + 2], 16)
                .map_err(|_| LaunchError::InvalidKey)?;
        }

        // Some clients render the same network-order bits as signed decimal.
        if rikeyid.len() > 11 || rikeyid.starts_with('+') {
            return Err(LaunchError::InvalidKeyId);
        }
        let key_id = if rikeyid.starts_with('-') {
            rikeyid.parse::<i32>().map(i32::to_be_bytes)
        } else {
            rikeyid.parse::<u32>().map(u32::to_be_bytes)
        }
        .map_err(|_| LaunchError::InvalidKeyId)?;
        let mut input_iv = [0; 16];
        input_iv[..4].copy_from_slice(&key_id);
        Ok(Self {
            width,
            height,
            fps,
            input_key,
            input_iv,
        })
    }

    pub fn width(&self) -> u16 {
        self.width
    }

    pub fn height(&self) -> u16 {
        self.height
    }

    pub fn fps(&self) -> u16 {
        self.fps
    }

    pub fn input_key(&self) -> &[u8; 16] {
        &self.input_key
    }

    pub fn input_iv(&self) -> &[u8; 16] {
        &self.input_iv
    }
}

impl Host {
    /// Borrow current transport credentials only for local media setup.
    pub fn active_launch(&self) -> Option<&LaunchConfig> {
        match &self.state {
            State::Active(session) => session.launch.as_ref(),
            _ => None,
        }
    }

    /// Capture this local token before scheduling work. Resume invalidates it.
    pub fn launch_key(&self) -> Option<SessionKey> {
        match &self.state {
            State::Active(session) if session.launch.is_some() => Some(session.key.clone()),
            _ => None,
        }
    }

    pub fn launch(
        &mut self,
        peer: PeerId,
        config: LaunchConfig,
        endpoint: SocketAddr,
    ) -> Result<String, LaunchError> {
        let response = session_response("gamesession", endpoint)?;
        self.begin_desktop(peer, config)?;
        Ok(response)
    }

    pub fn resume(
        &mut self,
        peer: PeerId,
        config: LaunchConfig,
        endpoint: SocketAddr,
    ) -> Result<String, LaunchError> {
        let (key, _) = self.owned_launch(peer)?;
        self.check_key(&config)?;
        let response = session_response("resume", endpoint)?;
        // Complete validation before retiring the previous controller's work.
        self.disconnect(&key)?;
        self.begin_desktop(peer, config)?;
        Ok(response)
    }

    pub fn cancel(&mut self, peer: PeerId) -> Result<String, LaunchError> {
        let (key, _) = self.owned_launch(peer)?;
        self.disconnect(&key)?;
        Ok(r#"<root status_code="200"><cancel>1</cancel></root>"#.into())
    }

    // Encryption counters restart with each new transport. Retain only a
    // bounded set of fingerprints, including terminated sessions, so a
    // client cannot accidentally reuse a key after cancelling or resuming.
    fn check_key(&self, config: &LaunchConfig) -> Result<[u8; 32], LaunchError> {
        let fingerprint = Sha256::digest(config.input_key).into();
        if self.launch_keys.contains(&fingerprint) {
            return Err(LaunchError::ReusedKey);
        }
        if self.launch_keys.len() >= 65536 {
            return Err(LaunchError::KeyHistoryFull);
        }
        Ok(fingerprint)
    }

    fn begin_desktop(&mut self, peer: PeerId, config: LaunchConfig) -> Result<(), LaunchError> {
        let fingerprint = self.check_key(&config)?;
        let key = self.admit(peer, Permissions::default(), None)?;
        self.launch_keys.insert(fingerprint);
        self.session(&key)?.launch = Some(config);
        Ok(())
    }

    fn owned_launch(&self, peer: PeerId) -> Result<(SessionKey, &LaunchConfig), LaunchError> {
        match &self.state {
            State::Stopped => Err(LaunchError::Stopped),
            State::Available => Err(LaunchError::NoSession),
            State::Active(session) if session.peer != peer => Err(LaunchError::Unauthorized),
            State::Active(session) => Ok((
                session.key.clone(),
                session.launch.as_ref().ok_or(LaunchError::NoSession)?,
            )),
        }
    }
}

fn session_response(flag: &str, endpoint: SocketAddr) -> Result<String, LaunchError> {
    let address = endpoint.ip().to_canonical();
    if endpoint.port() == 0
        || address.is_unspecified()
        || address.is_multicast()
        || matches!(address, IpAddr::V4(ip) if ip.is_broadcast())
        || matches!(endpoint, SocketAddr::V6(ip) if ip.scope_id() != 0)
    {
        return Err(LaunchError::InvalidEndpoint);
    }
    Ok(format!(
        r#"<root status_code="200"><{flag}>1</{flag}><sessionUrl0>rtspenc://{endpoint}</sessionUrl0></root>"#
    ))
}
