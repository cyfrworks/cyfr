// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::io;
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use super::rights::KEEPS_NONE;

#[expect(unsafe_code, reason = "a file's attributes are the system's to set")]
unsafe extern "C" {
    fn setxattr(
        path: *const c_char,
        name: *const c_char,
        value: *const c_void,
        size: usize,
        position: u32,
        options: c_int,
    ) -> c_int;
}

const NAME: &CStr = c"com.apple.quarantine";

/// The mark a browser puts on what it saves: that it was downloaded, when,
/// and by which program. A disk that keeps no such mark has none, as with a browser.
#[expect(unsafe_code, reason = "a file's attributes are the system's to set")]
pub fn came_from_elsewhere(path: &Path) -> io::Result<()> {
    let now = SystemTime::now().duration_since(UNIX_EPOCH);
    let value = format!("0081;{:08x};CYFR;", now.unwrap_or_default().as_secs());
    let path = CString::new(path.as_os_str().as_bytes())?;
    // SAFETY: both names end in a zero, `value` is read for its own length,
    // and all three outlive the call.
    let ended = unsafe {
        setxattr(
            path.as_ptr(),
            NAME.as_ptr(),
            value.as_ptr().cast(),
            value.len(),
            0,
            0,
        )
    };
    if ended == 0 {
        return Ok(());
    }
    match io::Error::last_os_error() {
        why if why
            .raw_os_error()
            .is_some_and(|it| KEEPS_NONE.contains(&it)) =>
        {
            Ok(())
        }
        why => Err(why),
    }
}
