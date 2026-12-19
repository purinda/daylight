//! Private C ABI for the serial Swift control queue. All pointers are opaque.
//! No Rust references or allocations are handed out beyond the owning handle.
use crate::{
    Host, PeerId, Status,
    control::Metadata,
    launch::{LaunchConfig, LaunchError},
};
use std::ffi::{CStr, CString, c_char};
use std::net::Ipv4Addr;
use std::ptr;

#[derive(Default)]
pub struct NativeHost {
    pub(crate) core: Host,
    metadata: Option<Metadata>,
}

#[unsafe(no_mangle)]
pub extern "C" fn daylight_host_create() -> *mut NativeHost {
    Box::into_raw(Box::<NativeHost>::default())
}

/// # Safety
/// The handle must be null or live and exclusively owned during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_start(host: *mut NativeHost) -> bool {
    // SAFETY: The C owner serialises calls and retains the live handle.
    unsafe { host.as_mut() }.is_some_and(|host| host.core.start().is_ok())
}

/// # Safety
/// The handle must be null or live and unmodified during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_status(host: *const NativeHost) -> u8 {
    // SAFETY: The C owner serialises calls and retains the live handle.
    match unsafe { host.as_ref() }.map(|h| h.core.status()) {
        None | Some(Status::Stopped) => 0,
        Some(Status::Available) => 1,
        Some(Status::InSession) => 2,
    }
}

/// # Safety
/// The handle must be null or live and exclusively owned during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_stop(host: *mut NativeHost) {
    // SAFETY: The C owner serialises calls and retains the live handle.
    if let Some(host) = unsafe { host.as_mut() } {
        host.core.stop();
        host.metadata = None;
    }
}

/// # Safety
/// Pass null or the original handle exactly once after all other calls end.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_destroy(host: *mut NativeHost) {
    if !host.is_null() {
        // SAFETY: This consumes the Box allocated in daylight_host_create.
        let mut owned = unsafe { Box::from_raw(host) };
        owned.core.stop();
    }
}

/// # Safety
/// Pass an exclusive live handle, 16 bytes of UUID and a NUL-terminated name.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_configure(
    host: *mut NativeHost,
    id: *const [u8; 16],
    name: *const c_char,
    local_ipv4: u32,
    https_port: u16,
    rtsp_port: u16,
) -> bool {
    // SAFETY: The original H.264 entry point has the same borrowing contract.
    unsafe {
        daylight_host_configure_video(host, id, name, local_ipv4, https_port, rtsp_port, false)
    }
}

/// Set the available codecs with the bound endpoints for this host run.
///
/// # Safety
/// Pass an exclusive live handle, 16 bytes of UUID and a NUL-terminated name.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_configure_video(
    host: *mut NativeHost,
    id: *const [u8; 16],
    name: *const c_char,
    local_ipv4: u32,
    https_port: u16,
    rtsp_port: u16,
    hevc: bool,
) -> bool {
    // SAFETY: The caller supplies this handle and UUID for the call.
    let (Some(host), Some(id)) = (unsafe { host.as_mut() }, unsafe { id.as_ref() }) else {
        return false;
    };
    if name.is_null() || host.metadata.is_some() || host.core.status() != Status::Available {
        return false;
    }
    // SAFETY: The string is borrowed from Swift for this call.
    let Ok(name) = unsafe { CStr::from_ptr(name) }.to_str() else {
        return false;
    };
    let config = Metadata::bound(*id, name, Ipv4Addr::from(local_ipv4), https_port, rtsp_port);
    host.metadata = if hevc {
        config.and_then(Metadata::with_hevc)
    } else {
        config
    }
    .ok();
    host.metadata.is_some()
}

#[repr(C)]
pub struct ControlRequest {
    peer: *const [u8; 32],
    path: *const c_char,
    app_id: *const c_char,
    mode: *const c_char,
    key: *const c_char,
    key_id: *const c_char,
}

fn error(code: u16) -> String {
    format!(r#"<root status_code="{code}"/>"#)
}

impl NativeHost {
    /// The C owner guarantees borrowed NUL-terminated strings and, for
    /// authenticated requests only, a 32-byte verified peer fingerprint.
    unsafe fn reply(&mut self, request: &ControlRequest) -> Result<String, u16> {
        let info = self.metadata.as_ref().ok_or(503u16)?;
        let field = |ptr: *const c_char| {
            if ptr.is_null() {
                return Err(400u16);
            }
            // SAFETY: Each field is borrowed for this call per the C contract.
            unsafe { CStr::from_ptr(ptr) }.to_str().map_err(|_| 400u16)
        };
        let path = field(request.path)?;
        // SAFETY: The peer is either null or borrowed for this call.
        let peer = unsafe { request.peer.as_ref() }.copied().map(PeerId);
        if path == "/serverinfo" {
            return info.server_info(&self.core, peer).map_err(|_| 503u16);
        }
        let peer = peer.ok_or(401u16)?;
        match path {
            "/applist" => return info.app_list(&self.core, Some(peer)).map_err(|_| 401u16),
            "/cancel" => self.core.cancel(peer),
            "/launch" | "/resume" => {
                let endpoint = info.rtsp_endpoint().ok_or(503u16)?;
                let config = LaunchConfig::parse(
                    field(request.app_id)?,
                    field(request.mode)?,
                    field(request.key)?,
                    field(request.key_id)?,
                )
                .map_err(|_| 400u16)?;
                if path == "/launch" {
                    self.core.launch(peer, config, endpoint)
                } else {
                    self.core.resume(peer, config, endpoint)
                }
            }
            _ => return Err(404),
        }
        .map_err(|e| match e {
            LaunchError::Unauthorized => 401,
            LaunchError::Busy | LaunchError::NoSession => 409,
            LaunchError::Stopped | LaunchError::KeyHistoryFull => 503,
            _ => 400,
        })
    }
}

#[derive(Default)]
#[repr(C)]
pub struct StreamLaunch {
    width: u16,
    height: u16,
    fps: u16,
    key: [u8; 16],
    iv: [u8; 16],
}

/// # Safety
/// Provide exclusive storage for the launch result.
/// Serialise access to the live host. All request fields must be null or
/// valid for this call, with NUL-terminated strings and a 32-byte peer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_control(
    host: *mut NativeHost,
    request: *const ControlRequest,
    launch: *mut StreamLaunch,
) -> *mut c_char {
    // SAFETY: Swift supplies independent storage for this result.
    let Some(out) = (unsafe { launch.as_mut() }) else {
        return ptr::null_mut();
    };
    *out = StreamLaunch::default();
    // SAFETY: Swift lends both objects for this call without aliasing.
    let (Some(host), Some(request)) = (unsafe { host.as_mut() }, unsafe { request.as_ref() })
    else {
        return ptr::null_mut();
    };
    // SAFETY: All borrowed fields have the lifetime of this call.
    let result = unsafe { host.reply(request) };
    if result.is_ok() && !request.path.is_null() {
        // SAFETY: The request path remains borrowed until the call returns.
        let path = unsafe { CStr::from_ptr(request.path) }.to_bytes();
        if matches!(path, b"/launch" | b"/resume") {
            if let Some(active) = host.core.active_launch() {
                *out = StreamLaunch {
                    width: active.width(),
                    height: active.height(),
                    fps: active.fps(),
                    key: *active.input_key(),
                    iv: *active.input_iv(),
                };
            }
        }
    }
    let response = result.unwrap_or_else(error);
    CString::new(response).map_or(ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// Pass null or an unmodified response from daylight_host_control exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_free_response(response: *mut c_char) {
    if !response.is_null() {
        // SAFETY: The caller returns ownership of the matching CString.
        drop(unsafe { CString::from_raw(response) });
    }
}

/// # Safety
/// Pass an exclusive live handle and a verified 32-byte peer fingerprint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_revoke(
    host: *mut NativeHost,
    peer: *const [u8; 32],
) -> bool {
    // SAFETY: Swift retains the handle and fingerprint for this call.
    let (Some(host), Some(peer)) = (unsafe { host.as_mut() }, unsafe { peer.as_ref() }) else {
        return false;
    };
    host.core.revoke(PeerId(*peer))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn null_is_inert() {
        let null = std::ptr::null_mut();
        // SAFETY: All functions explicitly allow a null handle.
        unsafe {
            assert!(!daylight_host_start(null));
            assert_eq!(daylight_host_status(null), 0);
            daylight_host_stop(null);
            daylight_host_destroy(null);
        }
    }
}
