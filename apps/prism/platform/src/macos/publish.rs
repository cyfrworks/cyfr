// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::ffi::{CString, c_char, c_int, c_uint};
use std::io;
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;

#[expect(unsafe_code, reason = "std has no rename that replaces nothing")]
unsafe extern "C" {
    fn renamex_np(from: *const c_char, to: *const c_char, flags: c_uint) -> c_int;
}

const RENAME_EXCL: c_uint = 4;

/// What a disk without links answers: `ENOTSUP`.
pub const NO_LINKS: &[i32] = &[45];

#[expect(unsafe_code, reason = "std has no rename that replaces nothing")]
pub fn move_new(from: &Path, to: &Path) -> io::Result<()> {
    let from = CString::new(from.as_os_str().as_bytes())?;
    let to = CString::new(to.as_os_str().as_bytes())?;
    // SAFETY: both paths end in a zero and outlive the call.
    let ended = unsafe { renamex_np(from.as_ptr(), to.as_ptr(), RENAME_EXCL) };
    if ended == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}
