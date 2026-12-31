// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one file of what the device keeps (`prism_host::kept`), for the
//! person who runs the program alone. It is read as the program starts, and
//! written whole or not at all: a program that ends in the middle leaves the
//! one that was there.

use std::fs::{self, DirBuilder, OpenOptions};
use std::io::{self, ErrorKind, Write as _};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use prism_host::kept::{Kept, Unread};

const FILE: &str = "kept.json";
/// Written beside it, and then put in its place.
const NEXT: &str = "kept.json.next";

pub(crate) struct Store {
    folder: PathBuf,
    /// What is in the file.
    written: Mutex<Kept>,
}

impl Store {
    /// What is kept in `folder`: nothing yet, where there is no file. Of one
    /// that does not read nothing is taken, and it stands until the next is
    /// written.
    pub(crate) fn open(folder: PathBuf) -> (Self, Result<Kept, Unread>) {
        let read = match fs::read(folder.join(FILE)) {
            Ok(bytes) => Kept::read(&bytes),
            Err(why) if why.kind() == ErrorKind::NotFound => Ok(Kept::default()),
            Err(why) => {
                eprintln!("what this app keeps could not be read: {why}");
                Err(Unread)
            }
        };
        let written = Mutex::new(read.clone().unwrap_or_default());
        (Self { folder, written }, read)
    }

    /// Keeps `kept` in the place of all before, and answers whether it could
    /// be written. Where it could not, the next start goes by what was there
    /// before, but never by one that would sign somebody in who has signed
    /// out: it is taken away then, which needs no room.
    pub(crate) fn keep(&self, kept: Kept) -> bool {
        // It is held while the file is written: what is written last is what
        // was kept last.
        let written = &self.written;
        let mut written = written.lock().unwrap_or_else(PoisonError::into_inner);
        let Err(why) = put(&self.folder, kept.write().as_bytes()) else {
            *written = kept;
            return true;
        };
        eprintln!("what this app keeps could not be written: {why}");
        if kept.signs_out(&written) {
            match gone(&self.folder.join(FILE)) {
                Ok(()) => *written = Kept::default(),
                Err(why) => eprintln!("nor could what was there be taken away: {why}"),
            }
        }
        false
    }
}

/// Puts `bytes` in the file's place, once all of them are on the disk.
fn put(folder: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut made = DirBuilder::new();
    made.recursive(true);
    let mut opened = OpenOptions::new();
    opened.write(true).create_new(true);
    // On Windows what a person's local data holds is for them alone already.
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
        made.mode(0o700);
        opened.mode(0o600);
    }
    made.create(folder)?;
    let next = folder.join(NEXT);
    // One that a program before this left half written.
    gone(&next)?;
    let mut file = opened.open(&next)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
    fs::rename(&next, folder.join(FILE))?;
    // That it has a new name has to be on the disk too. Windows opens no
    // folder to have that said, and does it by itself.
    #[cfg(unix)]
    fs::File::open(folder)?.sync_all()?;
    Ok(())
}

/// Takes the file `at` away, where there is one.
fn gone(at: &Path) -> io::Result<()> {
    match fs::remove_file(at) {
        Err(why) if why.kind() != ErrorKind::NotFound => Err(why),
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use prism_host::prima::json;
    use prism_host::signin::Account;

    /// A folder of this test's own, which is not there yet.
    struct Folder(PathBuf);

    impl Folder {
        fn new(name: &str) -> Self {
            let own = format!("prism-store-{}-{name}", std::process::id());
            Self(std::env::temp_dir().join(own).join("run.cyfr.app"))
        }

        fn open(&self) -> (Store, Result<Kept, Unread>) {
            Store::open(self.0.clone())
        }

        fn names(&self) -> Vec<String> {
            let entries = fs::read_dir(&self.0).unwrap();
            entries
                .map(|it| it.unwrap().file_name().into_string().unwrap())
                .collect()
        }

        /// Has nothing written here from now on: what is in the way is a
        /// folder.
        fn stuck(&self) {
            fs::create_dir(self.0.join(NEXT)).unwrap();
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(self.0.parent().unwrap());
        }
    }

    /// What is kept for a person who is signed in, or has signed out.
    fn account(signed_in: bool, seq: u64) -> Kept {
        let digit = "7".repeat(64);
        let account = format!(
            r#"{{"identifier": "per_{digit}", "handle": "alice", "seq": {seq}, "head": "sha256:{digit}", "signed_in": {signed_in}}}"#
        );
        let account = Account::read(&json::read(account.as_bytes()).unwrap());
        let mut kept = Kept::default();
        kept.account = Some(account.unwrap());
        kept
    }

    #[test]
    fn what_is_kept_is_there_at_the_next_start() {
        let folder = Folder::new("kept");
        let (store, first) = folder.open();
        assert_eq!(first, Ok(Kept::default()));
        assert!(
            !folder.0.exists(),
            "nothing is written before there is anything"
        );
        // One that a program before this left half written.
        fs::create_dir_all(&folder.0).unwrap();
        fs::write(folder.0.join(NEXT), "{").unwrap();
        store.keep(account(true, 1));
        store.keep(account(true, 2));
        assert_eq!(folder.open().1, Ok(account(true, 2)));
        assert_eq!(folder.names(), [FILE]);
    }

    #[cfg(unix)]
    #[test]
    fn it_is_for_its_person_alone() {
        use std::os::unix::fs::PermissionsExt as _;
        let folder = Folder::new("alone");
        folder.open().0.keep(account(true, 1));
        let mode = |at: &Path| fs::metadata(at).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&folder.0), 0o700);
        assert_eq!(mode(&folder.0.join(FILE)), 0o600);
    }

    #[test]
    fn a_file_that_does_not_read_is_nobodys_and_stands_until_the_next() {
        let folder = Folder::new("unread");
        folder.open().0.keep(account(true, 1));
        let whole = fs::read(folder.0.join(FILE)).unwrap();
        let half = &whole[..whole.len() / 2];
        fs::write(folder.0.join(FILE), half).unwrap();
        let (store, read) = folder.open();
        assert_eq!(read, Err(Unread));
        assert_eq!(fs::read(folder.0.join(FILE)).unwrap(), half);
        store.keep(account(true, 1));
        assert_eq!(folder.open().1, Ok(account(true, 1)));
        // Nor is what is there and cannot be opened taken for nothing.
        fs::remove_file(folder.0.join(FILE)).unwrap();
        fs::create_dir(folder.0.join(FILE)).unwrap();
        assert_eq!(folder.open().1, Err(Unread));
    }

    #[test]
    fn where_nothing_can_be_written_nobody_comes_back_who_signed_out() {
        let folder = Folder::new("stuck");
        let (store, _) = folder.open();
        store.keep(account(true, 1));
        folder.stuck();
        assert!(!store.keep(account(true, 2)));
        assert_eq!(folder.open().1, Ok(account(true, 1)), "as it was");
        assert!(!store.keep(account(false, 2)));
        assert_eq!(folder.open().1, Ok(Kept::default()));
        // It is tried again, and is there once it can be.
        fs::remove_dir(folder.0.join(NEXT)).unwrap();
        assert!(store.keep(account(false, 2)));
        assert_eq!(folder.open().1, Ok(account(false, 2)));
    }
}
