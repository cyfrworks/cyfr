// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::ffi::{CString, c_char, c_int, c_uint, c_void};
use std::io;
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;
use std::ptr::null_mut;

#[expect(unsafe_code, reason = "a file's access list is the system's to copy")]
unsafe extern "C" {
    fn copyfile(from: *const c_char, to: *const c_char, state: *mut c_void, flags: c_uint)
    -> c_int;
}

/// The access list alone.
const COPYFILE_ACL: c_uint = 1;
/// What a disk answers that keeps no such thing: `ENOTSUP` or `EOPNOTSUPP`.
pub(super) const KEEPS_NONE: [i32; 2] = [45, 102];

/// Gives the file at `to` the access list of the one at `from`, where that has one.
#[expect(unsafe_code, reason = "a file's access list is the system's to copy")]
pub fn keeps_list(from: &Path, to: &Path) -> io::Result<()> {
    let from = CString::new(from.as_os_str().as_bytes())?;
    let to = CString::new(to.as_os_str().as_bytes())?;
    // SAFETY: both paths end in a zero and outlive the call, and no state is one
    // that the call has of its own.
    let ended = unsafe { copyfile(from.as_ptr(), to.as_ptr(), null_mut(), COPYFILE_ACL) };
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

#[cfg(test)]
mod tests {
    use std::process::Command;

    use super::*;

    /// Read back by the system's own program.
    #[test]
    fn whoever_an_access_list_shuts_out_stays_out() {
        let folder = std::env::temp_dir().join(format!("cyfr-list-{}", std::process::id()));
        std::fs::create_dir(&folder).unwrap();
        let (from, to) = (folder.join("from"), folder.join("to"));
        for at in [&from, &to] {
            std::fs::write(at, "one").unwrap();
        }
        keeps_list(&from, &to).unwrap();
        let mut denies = Command::new("/bin/chmod");
        let denies = denies.args(["+a", "nobody deny read"]).arg(&from);
        assert!(denies.status().unwrap().success());
        keeps_list(&from, &to).unwrap();
        let lists = Command::new("/bin/ls")
            .arg("-le")
            .arg(&to)
            .output()
            .unwrap();
        std::fs::remove_dir_all(&folder).unwrap();
        let lists = String::from_utf8(lists.stdout).unwrap();
        assert!(lists.contains("nobody deny read"), "{lists}");
    }
}
