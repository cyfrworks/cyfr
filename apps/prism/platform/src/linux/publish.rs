// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::ffi::{CString, c_char, c_int, c_uint};
use std::io;
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;

#[expect(unsafe_code, reason = "std has no rename that replaces nothing")]
unsafe extern "C" {
    fn renameat2(
        from_folder: c_int,
        from: *const c_char,
        to_folder: c_int,
        to: *const c_char,
        flags: c_uint,
    ) -> c_int;
}

/// A path that is not absolute begins in the program's own folder.
const AT_FDCWD: c_int = -100;
const RENAME_NOREPLACE: c_uint = 1;

/// What a disk without links answers: `EPERM`, `ENOSYS` or `EOPNOTSUPP`.
pub const NO_LINKS: &[i32] = &[1, 38, 95];

#[expect(unsafe_code, reason = "std has no rename that replaces nothing")]
pub fn move_new(from: &Path, to: &Path) -> io::Result<()> {
    let from = CString::new(from.as_os_str().as_bytes())?;
    let to = CString::new(to.as_os_str().as_bytes())?;
    // SAFETY: both paths end in a zero and outlive the call.
    let ended = unsafe {
        renameat2(
            AT_FDCWD,
            from.as_ptr(),
            AT_FDCWD,
            to.as_ptr(),
            RENAME_NOREPLACE,
        )
    };
    if ended == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}
