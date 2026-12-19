//! Private C ABI for the main-actor Swift owner. All pointers are opaque.
//! No Rust references or allocations are handed out beyond the owning handle.
use crate::{Host, Status};

#[unsafe(no_mangle)]
pub extern "C" fn daylight_host_create() -> *mut Host {
    Box::into_raw(Box::<Host>::default())
}

/// # Safety
/// The handle must be null or live and exclusively owned during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_start(host: *mut Host) -> bool {
    // SAFETY: The C owner serialises calls and retains the live handle.
    unsafe { host.as_mut() }.is_some_and(|host| host.start().is_ok())
}

/// # Safety
/// The handle must be null or live and unmodified during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_status(host: *const Host) -> u8 {
    // SAFETY: The C owner serialises calls and retains the live handle.
    match unsafe { host.as_ref() }.map(Host::status) {
        None | Some(Status::Stopped) => 0,
        Some(Status::Available) => 1,
        Some(Status::InSession) => 2,
    }
}

/// # Safety
/// The handle must be null or live and exclusively owned during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_stop(host: *mut Host) {
    // SAFETY: The C owner serialises calls and retains the live handle.
    if let Some(host) = unsafe { host.as_mut() } {
        host.stop();
    }
}

/// # Safety
/// Pass null or the original handle exactly once after all other calls end.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn daylight_host_destroy(host: *mut Host) {
    if !host.is_null() {
        // SAFETY: This consumes the Box allocated in daylight_host_create.
        let mut owned = unsafe { Box::from_raw(host) };
        owned.stop();
    }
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
