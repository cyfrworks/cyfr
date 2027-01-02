// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one file of what the device keeps (`prism_host::kept`), for the
//! person who runs the program alone. It is read as the program starts, again where
//! it could not be, and written whole or not at all: a program that ends in the middle leaves the
//! one that was there. Where it can't be written, one whose person wants no more
//! what it has is set aside by another name, which needs no room.

use std::fs;
use std::io::{self, ErrorKind, Write as _};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use prism_host::kept::{Kept, Unread, Written};
use prism_platform::own;

const FILE: &str = "kept.json";
/// Written beside it, and then put in its place.
const NEXT: &str = "kept.json.next";
/// What it is called once it is set aside. It counts where there is no other.
const ASIDE: &str = "kept.json.aside";

pub(crate) struct Store {
    folder: PathBuf,
    /// What the next start finds.
    written: Mutex<Kept>,
}

impl Store {
    /// What is kept in `folder`: nothing yet, where there is no file. Of one
    /// that does not read nothing is taken, and it stands until the next is
    /// written.
    pub(crate) fn open(folder: PathBuf) -> (Self, Result<Kept, Unread>) {
        let written = Mutex::default();
        let store = Self { folder, written };
        let found = store.finds();
        (store, found)
    }

    /// The same as it is now, for a program that could not read it before.
    pub(crate) fn finds(&self) -> Result<Kept, Unread> {
        let written = &self.written;
        let mut written = written.lock().unwrap_or_else(PoisonError::into_inner);
        let read = found(&self.folder).unwrap_or_else(|why| {
            eprintln!("what this app keeps could not be read: {why}");
            Err(Unread)
        });
        *written = read.clone().unwrap_or_default();
        read
    }

    /// Keeps `kept` in the place of all before, and answers what came of it. Where
    /// it could not be written, the next start goes by what was there before, but
    /// never by one that would sign somebody in who has signed out, or remove what
    /// is to stay: that one is set aside.
    pub(crate) fn keep(&self, kept: Kept) -> Written {
        // It is held while the file is written: what is written last is what
        // was kept last.
        let written = &self.written;
        let mut written = written.lock().unwrap_or_else(PoisonError::into_inner);
        let Err(why) = put(&self.folder, kept.write().as_bytes()) else {
            *written = kept;
            return Written::Done;
        };
        eprintln!("what this app keeps could not be written: {why}");
        if !written.is_called_off_by(&kept) {
            return Written::Not;
        }
        if let Err(why) = named(&self.folder, FILE, ASIDE) {
            eprintln!("nor could what was there be set aside: {why}");
            return Written::Not;
        }
        *written = std::mem::take(&mut *written).aside();
        Written::Aside
    }
}

/// What the folder has, whichever of its names it is under.
fn found(folder: &Path) -> io::Result<Result<Kept, Unread>> {
    let read = |name| match fs::read(folder.join(name)) {
        Ok(bytes) => Ok(Some(Kept::read(&bytes))),
        Err(why) if why.kind() == ErrorKind::NotFound => Ok(None),
        Err(why) => Err(why),
    };
    if let Some(kept) = read(FILE)? {
        return Ok(kept);
    }
    let aside = read(ASIDE)?;
    Ok(aside.map_or_else(|| Ok(Kept::default()), |it| it.map(Kept::aside)))
}

/// Puts `bytes` in the file's place, once all of them are on the disk.
fn put(folder: &Path, bytes: &[u8]) -> io::Result<()> {
    own::folder(folder)?;
    let next = folder.join(NEXT);
    // One that a program before this left half written.
    gone(&next)?;
    let mut file = own::file(&next)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
    named(folder, NEXT, FILE)?;
    // It counts no more.
    gone(&folder.join(ASIDE))
}

/// Has the file `of` go by the name `by` from now on, in the place of one that did.
fn named(folder: &Path, of: &str, by: &str) -> io::Result<()> {
    fs::rename(folder.join(of), folder.join(by))?;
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
    use prism_host::kept::Owed;
    use prism_host::prima::json;
    use prism_host::signin::Account;

    /// A folder of this test's own, which is not there yet.
    struct Folder(PathBuf);

    impl Folder {
        fn new(name: &str) -> Self {
            let own = format!("prism-store-{}-{name}", std::process::id());
            Self(std::env::temp_dir().join(own).join(prism_host::app::NAME))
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
            r#"{{"identifier": "per_{digit}", "handle": "alice", "seq": {seq}, "head": "sha256:{digit}", "key": "sha256:{digit}", "signed_in": {signed_in}}}"#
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
    }

    /// Nor is what is there and can't be opened taken for nothing. It is found once it
    /// can be, and is what was written last from then on.
    #[test]
    fn what_cannot_be_opened_is_found_once_it_can_be() {
        let folder = Folder::new("found");
        folder.open().0.keep(account(true, 1));
        let (file, away) = (folder.0.join(FILE), folder.0.join("away"));
        fs::rename(&file, &away).unwrap();
        fs::create_dir(&file).unwrap();
        let (store, read) = folder.open();
        assert_eq!((read, store.finds()), (Err(Unread), Err(Unread)));
        fs::remove_dir(&file).unwrap();
        fs::rename(&away, &file).unwrap();
        assert_eq!(store.finds(), Ok(account(true, 1)));
        folder.stuck();
        assert_eq!(store.keep(account(false, 2)), Written::Aside);
        assert_eq!(folder.open().1, Ok(account(true, 1).aside()));
    }

    #[test]
    fn where_nothing_can_be_written_nobody_comes_back_who_signed_out() {
        let folder = Folder::new("stuck");
        let (store, _) = folder.open();
        store.keep(account(true, 1));
        folder.stuck();
        assert_eq!(store.keep(account(true, 2)), Written::Not);
        assert_eq!(folder.open().1, Ok(account(true, 1)), "as it was");
        assert_eq!(store.keep(account(false, 2)), Written::Aside);
        let aside = account(true, 1).aside();
        assert_eq!(folder.open().1, Ok(aside.clone()));
        // Nor does whoever came in again since, and nothing is lost of anybody.
        assert_eq!(store.keep(account(true, 3)), Written::Not);
        assert_eq!(folder.open().1, Ok(aside));
        // It is tried again, and is there once it can be. What was set aside is not.
        fs::remove_dir(folder.0.join(NEXT)).unwrap();
        assert_eq!(store.keep(account(false, 2)), Written::Done);
        assert_eq!(folder.open().1, Ok(account(false, 2)));
        assert_eq!(folder.names(), [FILE]);
        // The program may end between the two: what was written last counts.
        fs::write(folder.0.join(ASIDE), account(true, 1).write()).unwrap();
        assert_eq!(folder.open().1, Ok(account(false, 2)));
    }

    /// What is set aside removes nothing either, and where nothing can be set aside that
    /// is said.
    #[test]
    fn where_nothing_can_be_written_nothing_is_removed_that_is_to_stay() {
        let folder = Folder::new("stays");
        let mut removes = account(true, 1);
        removes.owed = Some(Owed::Removal);
        let (store, _) = folder.open();
        store.keep(removes.clone());
        folder.stuck();
        fs::create_dir(folder.0.join(ASIDE)).unwrap();
        assert_eq!(store.keep(account(true, 1)), Written::Not);
        assert_eq!(folder.open().1, Ok(removes.clone()));
        fs::remove_dir(folder.0.join(ASIDE)).unwrap();
        // That everything is gone is what it was to do.
        assert_eq!(store.keep(Kept::default()), Written::Not);
        assert_eq!(folder.open().1, Ok(removes));
        assert_eq!(store.keep(account(true, 1)), Written::Aside);
        assert_eq!(folder.open().1, Ok(account(true, 1).aside()));
    }
}
