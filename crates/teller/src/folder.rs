// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The teller's own folder, held by one teller at a time.
//!
//! Every file is reached from the folder's own descriptor, so what was
//! checked when it was opened is what is read and written after.

use std::fs::{DirEntry, File};
use std::io::{self, Read as _, Write as _};
use std::os::fd::{AsRawFd as _, OwnedFd};
use std::path::{Path, PathBuf};

use rustix::fs::{AtFlags, FlockOperation, Mode, OFlags};
use rustix::io::Errno;
use zeroize::Zeroizing;

use crate::{Refused, Stop};

/// More than any file here holds.
pub(crate) const MAX_FILE_BYTES: u64 = 1024 * 1024;

/// The one mode the folder has.
const MODE: u32 = 0o700;

/// What is no file or folder is opened too, and is waited for by nobody.
const READ: OFlags = OFlags::RDONLY
    .union(OFlags::NONBLOCK)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

pub(crate) struct Folder(OwnedFd);

impl Folder {
    /// The folder at `path`, which must be the user `own`'s, whole, and
    /// nobody else's to read: 0700 and no other mode.
    pub(crate) fn open(path: &Path, own: u32) -> Result<Self, Stop> {
        match Self::reach(path, own)? {
            (folder, true) => Ok(folder),
            (_, false) => Err(Stop::Failed("another teller holds --dir".to_owned())),
        }
    }

    /// `open`, and whether this process holds it. Where it does not, another
    /// teller does, and nothing in it is this one's to read or to change.
    pub(crate) fn reach(path: &Path, own: u32) -> Result<(Self, bool), Stop> {
        let folder = rustix::fs::open(path, READ | OFlags::DIRECTORY, Mode::empty())
            .map_err(|why| Refused::Folder(format!("cannot be opened: {why}")))?;
        let stat = rustix::fs::fstat(&folder).map_err(Stop::failed("reading --dir"))?;
        if stat.st_uid != own {
            return Err(Refused::Folder("is another user's".to_owned()).into());
        }
        let mode = stat.st_mode & 0o7777;
        if mode != MODE {
            return Err(Refused::Folder(format!("is {mode:04o}: it must be 0700")).into());
        }
        match rustix::fs::flock(&folder, FlockOperation::NonBlockingLockExclusive) {
            Ok(()) => Ok((Self(folder), true)),
            Err(Errno::WOULDBLOCK) => Ok((Self(folder), false)),
            Err(why) => Err(Stop::failed("holding --dir")(why)),
        }
    }

    /// The folder at `path` as one that is read and that nothing makes last: the
    /// system syncs nothing by such a descriptor.
    #[cfg(test)]
    pub(crate) fn unsynced(path: &Path) -> Self {
        let flags = OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC;
        Self(rustix::fs::open(path, flags, Mode::empty()).unwrap())
    }

    /// Where `name` is, for what takes a path: by the folder's own descriptor,
    /// and so short enough for a socket's wherever the folder is.
    pub(crate) fn at(&self, name: &str) -> PathBuf {
        format!("/proc/self/fd/{}/{name}", self.0.as_raw_fd()).into()
    }

    /// The name of everything in it.
    pub(crate) fn names(&self) -> Result<Vec<String>, Stop> {
        let name = |it: io::Result<DirEntry>| Ok(it?.file_name().to_string_lossy().into_owned());
        let all = std::fs::read_dir(self.at("")).and_then(|all| all.map(name).collect());
        all.map_err(Stop::failed("listing --dir"))
    }

    /// Takes `name` away, if it is there, for good once this answers. One that
    /// is gone already may have been taken away by a process that was ended
    /// before that would survive a power cut.
    pub(crate) fn remove(&self, name: &str) -> io::Result<()> {
        self.unlink(name)?;
        self.settle()
    }

    fn unlink(&self, name: &str) -> io::Result<()> {
        match rustix::fs::unlinkat(&self.0, name, AtFlags::empty()) {
            Ok(()) | Err(Errno::NOENT) => Ok(()),
            Err(why) => Err(why.into()),
        }
    }

    /// Has the names that are in it, and those that are not any more, survive
    /// a power cut.
    pub(crate) fn settle(&self) -> io::Result<()> {
        Ok(rustix::fs::fsync(&self.0)?)
    }

    /// What `name` holds, or none when there is nothing of that name. What is
    /// no file is refused.
    pub(crate) fn read(&self, name: &str) -> io::Result<Option<Zeroizing<Vec<u8>>>> {
        let file = match rustix::fs::openat(&self.0, name, READ, Mode::empty()) {
            Ok(file) => File::from(file),
            Err(Errno::NOENT) => return Ok(None),
            Err(why) => return Err(why.into()),
        };
        let about = file.metadata()?;
        if !about.is_file() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let length = about.len();
        if length > MAX_FILE_BYTES {
            return Err(io::ErrorKind::FileTooLarge.into());
        }
        // Room for one byte more, so that the last read finds the end and
        // the buffer never moves.
        let mut bytes = Zeroizing::new(Vec::with_capacity(length as usize + 1));
        file.take(length).read_to_end(&mut bytes)?;
        Ok(Some(bytes))
    }

    /// Puts `bytes` in the place of what `name` held, whole or not at all,
    /// and answers once they would survive a power cut.
    pub(crate) fn replace(&self, name: &str, bytes: &[u8], mode: u32) -> io::Result<()> {
        let new = format!("{name}.new");
        self.unlink(&new)?;
        let flags =
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let file = rustix::fs::openat(&self.0, &new, flags, Mode::from_raw_mode(mode))?;
        let mut file = File::from(file);
        file.write_all(bytes)?;
        file.sync_all()?;
        rustix::fs::renameat(&self.0, &new, &self.0, name)?;
        self.settle()
    }
}

#[cfg(test)]
mod tests {
    use std::fs::Permissions;
    use std::os::unix::fs::PermissionsExt as _;

    use super::*;
    use crate::testing::{Scratch, own_user};

    #[test]
    fn a_folder_of_any_mode_but_its_own_is_refused() {
        let scratch = Scratch::new();
        for mode in [0o500, 0o600, 0o750, 0o701, 0o704, 0o777, 0o1700, 0o2700] {
            std::fs::set_permissions(scratch.path(), Permissions::from_mode(mode)).unwrap();
            assert!(
                matches!(
                    Folder::open(scratch.path(), own_user()),
                    Err(Stop::Refused(Refused::Folder(_)))
                ),
                "{mode:o}"
            );
        }
        std::fs::set_permissions(scratch.path(), Permissions::from_mode(0o700)).unwrap();
        assert!(matches!(
            Folder::open(scratch.path(), own_user() + 1),
            Err(Stop::Refused(Refused::Folder(_)))
        ));
        assert!(matches!(
            Folder::open(&scratch.path().join("none"), own_user()),
            Err(Stop::Refused(Refused::Folder(_)))
        ));
        assert!(Folder::open(scratch.path(), own_user()).is_ok());
    }

    #[test]
    fn one_teller_holds_a_folder() {
        let scratch = Scratch::new();
        let held = scratch.folder();
        assert!(matches!(
            Folder::open(scratch.path(), own_user()),
            Err(Stop::Failed(_))
        ));
        drop(held);
        scratch.folder();
    }

    /// Nobody writes to it, and nobody waits until somebody does.
    #[test]
    fn what_is_no_file_is_refused_at_once() {
        use rustix::fs::{CWD, FileType, mknodat};
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let at = |name: &str| scratch.path().join(name);
        mknodat(CWD, at("policy.json"), FileType::Fifo, Mode::RUSR, 0).unwrap();
        std::fs::create_dir(at("floor")).unwrap();
        std::os::unix::fs::symlink("/dev/null", at("import.json")).unwrap();
        let _socket = std::os::unix::net::UnixListener::bind(at("keyring.json")).unwrap();
        let began = std::time::Instant::now();
        for name in ["policy.json", "floor", "import.json", "keyring.json"] {
            assert!(folder.read(name).is_err(), "{name}");
        }
        assert!(began.elapsed() < std::time::Duration::from_secs(1));
    }

    #[test]
    fn a_file_is_replaced_whole() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        assert!(folder.read("floor").unwrap().is_none());
        // What a teller that was cut off left behind is in nobody's way.
        std::fs::write(scratch.path().join("floor.new"), "half").unwrap();
        for text in ["first", "second"] {
            folder.replace("floor", text.as_bytes(), 0o400).unwrap();
            assert_eq!(**folder.read("floor").unwrap().unwrap(), *text.as_bytes());
        }
        let mode = std::fs::metadata(scratch.path().join("floor")).unwrap();
        assert_eq!(mode.permissions().mode() & 0o777, 0o400);
        assert!(!scratch.path().join("floor.new").exists());
    }
}
