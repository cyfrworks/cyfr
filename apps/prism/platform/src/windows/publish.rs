// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io;
use std::os::windows::ffi::OsStrExt as _;
use std::path::Path;

use windows::Win32::Storage::FileSystem::{MOVE_FILE_FLAGS, MoveFileExW};
use windows::core::HSTRING;

/// Every disk here has the one step, so no name is taken first.
pub const NO_LINKS: &[i32] = &[];

#[expect(unsafe_code, reason = "std has no rename that replaces nothing")]
pub fn move_new(from: &Path, to: &Path) -> io::Result<()> {
    let written = |path: &Path| -> HSTRING {
        let units: Vec<u16> = path.as_os_str().encode_wide().collect();
        HSTRING::from_wide(&units)
    };
    let (from, to) = (written(from), written(to));
    // SAFETY: both paths end in a zero and outlive the call.
    let moved = unsafe { MoveFileExW(&from, &to, MOVE_FILE_FLAGS::default()) };
    moved.map_err(|why| {
        // The system's number for it, which says that a file is there.
        io::Error::from_raw_os_error(why.code().0 & 0xffff)
    })
}
