// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::io;
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;

#[expect(
    unsafe_code,
    reason = "a file's access list is the system's to read and set"
)]
unsafe extern "C" {
    fn acl_init(entries: c_int) -> *mut c_void;
    fn acl_get_file(path: *const c_char, kind: c_int) -> *mut c_void;
    fn acl_set_file(path: *const c_char, kind: c_int, list: *mut c_void) -> c_int;
    fn acl_free(list: *mut c_void) -> c_int;
}

/// `ACL_TYPE_EXTENDED`, the one kind of list a Mac has.
const KIND: c_int = 0x100;
/// What is answered of a file that has no list: `ENOENT`.
const HAS_NONE: i32 = 2;
/// What a disk answers that keeps no such thing: `ENOTSUP` or `EOPNOTSUPP`.
pub(super) const KEEPS_NONE: [i32; 2] = [45, 102];

/// An access list, with what its file inherited of its folder.
struct List(*mut c_void);

impl List {
    /// The list of the file at `path`, where it has one.
    #[expect(unsafe_code, reason = "a file's access list is the system's to read")]
    fn of(path: &CStr) -> io::Result<Option<Self>> {
        // SAFETY: the path ends in a zero and outlives the call.
        let list = unsafe { acl_get_file(path.as_ptr(), KIND) };
        if !list.is_null() {
            return Ok(Some(Self(list)));
        }
        let why = io::Error::last_os_error();
        match why.raw_os_error() {
            Some(HAS_NONE) => Ok(None),
            Some(it) if KEEPS_NONE.contains(&it) => Ok(None),
            _ => Err(why),
        }
    }

    /// One that says nothing of anybody.
    #[expect(unsafe_code, reason = "a file's access list is the system's to make")]
    fn empty() -> io::Result<Self> {
        // SAFETY: it takes a number alone.
        let list = unsafe { acl_init(0) };
        if list.is_null() {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(list))
    }

    /// Makes this the whole list of the file at `path`.
    #[expect(unsafe_code, reason = "a file's access list is the system's to set")]
    fn stands_at(&self, path: &CStr) -> io::Result<()> {
        // SAFETY: the path ends in a zero, and both outlive the call.
        if unsafe { acl_set_file(path.as_ptr(), KIND, self.0) } == 0 {
            return Ok(());
        }
        Err(io::Error::last_os_error())
    }
}

impl Drop for List {
    #[expect(unsafe_code, reason = "what the system made is its to free")]
    fn drop(&mut self) {
        // SAFETY: the system made it, and nothing else frees it.
        unsafe { acl_free(self.0) };
    }
}

/// Gives the file at `to` the whole access list of the one at `from`, or none
/// where that has none, whatever its folder gives to every new file.
pub fn keeps_list(from: &Path, to: &Path) -> io::Result<()> {
    let from = CString::new(from.as_os_str().as_bytes())?;
    match List::of(&from)? {
        Some(list) => list.stands_at(&CString::new(to.as_os_str().as_bytes())?),
        None => drops_list(to),
    }
}

/// Takes the access list of the file at `path` from it, where it has one.
pub fn drops_list(path: &Path) -> io::Result<()> {
    let path = CString::new(path.as_os_str().as_bytes())?;
    match List::of(&path)? {
        Some(_) => List::empty()?.stands_at(&path),
        None => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::PathBuf;
    use std::process::Command;

    use super::*;

    struct Folder(PathBuf);

    impl Folder {
        fn new(name: &str) -> Self {
            let name = format!("cyfr-list-{name}-{}", std::process::id());
            let folder = std::env::temp_dir().join(name);
            fs::create_dir(&folder).unwrap();
            Self(folder)
        }

        fn file(&self, name: &str) -> PathBuf {
            let file = self.0.join(name);
            fs::write(&file, "one").unwrap();
            file
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn chmod(args: &[&str], at: &Path) {
        let mut chmod = Command::new("/bin/chmod");
        assert!(chmod.args(args).arg(at).status().unwrap().success());
    }

    /// Who is let to what, as the system's own program reads it.
    fn lists(at: &Path) -> Vec<String> {
        let said = Command::new("/bin/ls").arg("-le").arg(at).output().unwrap();
        let said = String::from_utf8(said.stdout).unwrap();
        said.lines().skip(1).map(|it| it.trim().into()).collect()
    }

    #[test]
    fn what_a_folder_gives_every_new_file_is_not_given_where_the_old_one_had_none() {
        let folder = Folder::new("later");
        let from = folder.file("from");
        chmod(&["+a", "nobody allow read,file_inherit"], &folder.0);
        let to = folder.file("to");
        assert_eq!(lists(&from), [""; 0]);
        assert_eq!(lists(&to), ["0: user:nobody inherited allow read"]);
        keeps_list(&from, &to).unwrap();
        assert_eq!(lists(&to), [""; 0]);
    }

    #[test]
    fn whoever_a_file_shuts_out_stays_out_whether_it_inherited_that_or_not() {
        let folder = Folder::new("ban");
        chmod(&["+a", "nobody deny read,file_inherit"], &folder.0);
        let from = folder.file("from");
        chmod(&["-N"], &folder.0);
        chmod(&["+a", "daemon deny write"], &from);
        chmod(&["+a", "nobody allow write,file_inherit"], &folder.0);
        let to = folder.file("to");
        keeps_list(&from, &to).unwrap();
        let has = [
            "0: user:daemon deny write",
            "1: user:nobody inherited deny read",
        ];
        assert_eq!(lists(&from), has);
        assert_eq!(lists(&to), has);
    }
}
