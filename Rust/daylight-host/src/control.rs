//! GameStream control responses. Only the authenticated transport can supply
//! a paired peer. The request's uniqueid parameter is never proof of pairing.

use crate::{Host, PeerId, Status};
use std::net::{Ipv4Addr, SocketAddr};
use std::num::NonZeroU16;

pub(crate) const DESKTOP_ID: u32 = 1;
const H264: u32 = 0x0001;
const HEVC_MAIN: u32 = 0x0100;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlError {
    InvalidId,
    InvalidName,
    InvalidPort,
    InvalidAddress,
    Stopped,
    Unauthorized,
}

/// Public identity of this Mac. UUID bytes use network order.
pub struct Metadata {
    id: String,
    name_xml: String,
    local_ip: Ipv4Addr,
    https_port: u16,
    rtsp_port: Option<NonZeroU16>,
    codecs: u32,
}

impl Metadata {
    pub fn new(id: [u8; 16], name: &str, https_port: u16) -> Result<Self, ControlError> {
        Self::bound(id, name, Ipv4Addr::LOCALHOST, https_port, 0)
    }

    /// Snapshot the actual bound address and ports once at startup. Zero
    /// disables RTSP. No request field can change where the client connects.
    pub fn bound(
        id: [u8; 16],
        name: &str,
        local_ip: Ipv4Addr,
        https_port: u16,
        rtsp_port: u16,
    ) -> Result<Self, ControlError> {
        if local_ip != Ipv4Addr::LOCALHOST && !local_ip.is_private() {
            return Err(ControlError::InvalidAddress);
        }
        if id == [0; 16] {
            return Err(ControlError::InvalidId);
        }
        if https_port == 0 {
            return Err(ControlError::InvalidPort);
        }
        if name.is_empty()
            || name.len() > 256
            || name != name.trim()
            || name.chars().any(invalid_char)
        {
            return Err(ControlError::InvalidName);
        }

        let hex = format!("{:032x}", u128::from_be_bytes(id));
        let id = format!(
            "{}-{}-{}-{}-{}",
            &hex[..8],
            &hex[8..12],
            &hex[12..16],
            &hex[16..20],
            &hex[20..]
        );
        let name_xml = name
            .replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;");
        Ok(Self {
            id,
            name_xml,
            local_ip,
            https_port,
            rtsp_port: NonZeroU16::new(rtsp_port),
            codecs: H264,
        })
    }

    /// Called once during configuration after a successful hardware probe.
    /// H.264 remains available to clients that do not select HEVC Main.
    pub fn with_hevc(mut self) -> Result<Self, ControlError> {
        if self.rtsp_port.is_none() {
            return Err(ControlError::InvalidPort);
        }
        self.codecs |= HEVC_MAIN;
        Ok(self)
    }

    pub fn rtsp_endpoint(&self) -> Option<SocketAddr> {
        self.rtsp_port
            .map(|port| SocketAddr::from((self.local_ip, port.get())))
    }

    pub fn server_info(&self, host: &Host, peer: Option<PeerId>) -> Result<String, ControlError> {
        let (current, state) = match host.status() {
            Status::Stopped => return Err(ControlError::Stopped),
            Status::Available => (0, "SUNSHINE_SERVER_FREE"),
            Status::InSession => (DESKTOP_ID, "SUNSHINE_SERVER_BUSY"),
        };
        let paired = u8::from(peer.is_some());
        // Everyone hears that this is a Daylight host, so a device can show
        // the right pairing steps. It proves nothing: clients may opt into the
        // host extensions only after verifying this server over the paired
        // control channel.
        //
        // appversion selects the GameStream protocol family.
        Ok(format!(
            r#"<root status_code="200">
  <hostname>{}</hostname>
  <uniqueid>{}</uniqueid>
  <LocalIP>{}</LocalIP>
  <HttpsPort>{}</HttpsPort>
  <PairStatus>{paired}</PairStatus>
  <DaylightHostVersion>1</DaylightHostVersion>
  <appversion>7.1.431.-1</appversion>
  <ServerCodecModeSupport>{}</ServerCodecModeSupport>
  <currentgame>{current}</currentgame>
  <state>{state}</state>
</root>
"#,
            self.name_xml, self.id, self.local_ip, self.https_port, self.codecs
        ))
    }

    pub fn app_list(&self, host: &Host, peer: Option<PeerId>) -> Result<String, ControlError> {
        if host.status() == Status::Stopped {
            return Err(ControlError::Stopped);
        }
        if peer.is_none() {
            return Err(ControlError::Unauthorized);
        }
        Ok(format!(
            r#"<root status_code="200">
  <App><AppTitle>Desktop</AppTitle><ID>{DESKTOP_ID}</ID></App>
</root>
"#
        ))
    }
}

// Reject XML-forbidden characters, newlines and invisible formatting controls
// that the Swift client's Foundation character sets also reject.
fn invalid_char(c: char) -> bool {
    c.is_control()
        || matches!(c,
            '\u{ad}' | '\u{600}'..='\u{605}' | '\u{61c}' | '\u{6dd}' | '\u{70f}' |
            '\u{890}'..='\u{891}' | '\u{8e2}' | '\u{180e}' | '\u{200b}'..='\u{200f}' |
            '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}' |
            '\u{fff9}'..='\u{fffb}' | '\u{fffe}' | '\u{ffff}' | '\u{110bd}' | '\u{110cd}' |
            '\u{13430}'..='\u{1343f}' | '\u{1bca0}'..='\u{1bca3}' | '\u{1d173}'..='\u{1d17a}' |
            '\u{e0001}' | '\u{e0020}'..='\u{e007f}'
        )
}
