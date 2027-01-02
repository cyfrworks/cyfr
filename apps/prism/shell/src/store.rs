// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The folder of what the device keeps (`prism_host::store`), which is for the person
//! alone who runs the program.

use std::fs;
use std::io::{self, ErrorKind, Write as _};
use std::path::{Path, PathBuf};

use prism_host::store::Folder;
use prism_platform::own;

pub(crate) struct OnDisk(pub(crate) PathBuf);

/// The same, and where it says that it was not done that is for whoever looks why.
fn said<T>(what: &str, came: io::Result<T>) -> io::Result<T> {
    came.inspect_err(|why| eprintln!("what this app keeps could not be {what}: {why}"))
}

impl OnDisk {
    fn puts(&self, name: &str, bytes: &[u8]) -> io::Result<()> {
        own::folder(&self.0)?;
        // One that a program before this left half written.
        gone(&self.0.join(name))?;
        let mut file = own::file(&self.0.join(name))?;
        file.write_all(bytes)?;
        file.sync_all()
    }

    fn names(&self, of: &str, by: &str) -> io::Result<()> {
        fs::rename(self.0.join(of), self.0.join(by))?;
        // That it has a new name has to be on the disk too. Windows opens no
        // folder to have that said, and does it by itself.
        #[cfg(unix)]
        fs::File::open(&self.0)?.sync_all()?;
        Ok(())
    }
}

impl Folder for OnDisk {
    fn read(&self, name: &str) -> io::Result<Option<Vec<u8>>> {
        match fs::read(self.0.join(name)) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(why) if why.kind() == ErrorKind::NotFound => Ok(None),
            Err(why) => said("read", Err(why)),
        }
    }

    fn write(&self, name: &str, bytes: &[u8]) -> io::Result<()> {
        said("written", self.puts(name, bytes))
    }

    fn rename(&self, of: &str, by: &str) -> io::Result<()> {
        said("named", self.names(of, by))
    }

    fn remove(&self, name: &str) -> io::Result<()> {
        said("taken away", gone(&self.0.join(name)))
    }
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
    use prism_host::kept::{Kept, Owed, There, Unread};
    use prism_host::prima::json;
    use prism_host::signin::Account;
    use prism_host::store::Store;

    const FILE: &str = "kept.json";
    const NEXT: &str = "kept.json.next";
    const ASIDE: &str = "kept.json.aside";

    /// A folder of this test's own, which is not there yet.
    struct Own(PathBuf);

    impl Own {
        fn new(name: &str) -> Self {
            let own = format!("prism-store-{}-{name}", std::process::id());
            Self(std::env::temp_dir().join(own).join(prism_host::app::NAME))
        }

        fn open(&self) -> (Store<OnDisk>, Result<Kept, Unread>) {
            Store::open(OnDisk(self.0.clone()))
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

    impl Drop for Own {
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
        let folder = Own::new("kept");
        let (store, first) = folder.open();
        assert_eq!(first, Ok(Kept::default()));
        assert!(
            !folder.0.exists(),
            "nothing is written before there is anything"
        );
        // One that a program before this left half written.
        fs::create_dir_all(&folder.0).unwrap();
        fs::write(folder.0.join(NEXT), "{").unwrap();
        store.keep(&account(true, 1));
        store.keep(&account(true, 2));
        assert_eq!(folder.open().1, Ok(account(true, 2)));
        assert_eq!(folder.names(), [FILE]);
    }

    #[cfg(unix)]
    #[test]
    fn it_is_for_its_person_alone() {
        use std::os::unix::fs::PermissionsExt as _;
        let folder = Own::new("alone");
        folder.open().0.keep(&account(true, 1));
        let mode = |at: &Path| fs::metadata(at).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&folder.0), 0o700);
        assert_eq!(mode(&folder.0.join(FILE)), 0o600);
    }

    #[test]
    fn a_file_that_does_not_read_is_nobodys_and_stands_until_the_next() {
        let folder = Own::new("unread");
        folder.open().0.keep(&account(true, 1));
        let whole = fs::read(folder.0.join(FILE)).unwrap();
        let half = &whole[..whole.len() / 2];
        fs::write(folder.0.join(FILE), half).unwrap();
        let (store, read) = folder.open();
        assert_eq!(read, Err(Unread));
        assert_eq!(fs::read(folder.0.join(FILE)).unwrap(), half);
        store.keep(&account(true, 1));
        assert_eq!(folder.open().1, Ok(account(true, 1)));
    }

    /// Nor is what is there and can't be opened taken for nothing. It is found once it
    /// can be, and is what was written last from then on.
    #[test]
    fn what_cannot_be_opened_is_found_once_it_can_be() {
        let folder = Own::new("found");
        folder.open().0.keep(&account(true, 1));
        let (file, away) = (folder.0.join(FILE), folder.0.join("away"));
        fs::rename(&file, &away).unwrap();
        fs::create_dir(&file).unwrap();
        let (store, read) = folder.open();
        assert_eq!((read, store.reads()), (Err(Unread), Err(Unread)));
        fs::remove_dir(&file).unwrap();
        fs::rename(&away, &file).unwrap();
        assert_eq!(store.reads(), Ok(account(true, 1)));
        folder.stuck();
        let aside = account(true, 1).aside();
        assert_eq!(store.keep(&account(false, 2)), There::is(aside.clone()));
        assert_eq!(folder.open().1, Ok(aside));
    }

    #[test]
    fn where_nothing_can_be_written_nobody_comes_back_who_signed_out() {
        let folder = Own::new("stuck");
        let (store, _) = folder.open();
        let comes_to = |next: Kept, is: Kept| {
            assert_eq!(store.keep(&next), There::is(is.clone()));
            assert_eq!(folder.open().1, Ok(is));
        };
        comes_to(account(true, 1), account(true, 1));
        folder.stuck();
        comes_to(account(true, 2), account(true, 1));
        let aside = account(true, 1).aside();
        comes_to(account(false, 2), aside.clone());
        // Nor does whoever came in again since, and nothing is lost of anybody.
        comes_to(account(true, 3), aside);
        // It is tried again, and is there once it can be. What was set aside is not.
        fs::remove_dir(folder.0.join(NEXT)).unwrap();
        comes_to(account(false, 2), account(false, 2));
        assert_eq!(folder.names(), [FILE]);
        // The program may end between the two: what was written last counts.
        fs::write(folder.0.join(ASIDE), account(true, 1).write()).unwrap();
        assert_eq!(folder.open().1, Ok(account(false, 2)));
    }

    /// What is set aside removes nothing either. Where nothing can be, that is what is
    /// there, and a file that is replaced is, whether or not the folder can be tidied.
    #[test]
    fn what_a_write_came_to_is_what_is_on_the_disk() {
        let folder = Own::new("stays");
        let mut removes = account(true, 1);
        removes.owed = Some(Owed::Removal);
        let (store, _) = folder.open();
        store.keep(&account(true, 1));
        // What is in the way there cannot be taken away.
        fs::create_dir(folder.0.join(ASIDE)).unwrap();
        assert_eq!(store.keep(&removes), There::is(removes.clone()));
        folder.stuck();
        let stays = There::is(removes.clone());
        assert_eq!(store.keep(&account(true, 1)), stays);
        // That everything is gone is what it was to do.
        fs::remove_dir(folder.0.join(ASIDE)).unwrap();
        assert_eq!(store.keep(&Kept::default()), stays);
        assert_eq!(folder.open().1, Ok(removes));
        let aside = account(true, 1).aside();
        assert_eq!(store.keep(&account(true, 1)), There::is(aside.clone()));
        assert_eq!(folder.open().1, Ok(aside));
    }
}
