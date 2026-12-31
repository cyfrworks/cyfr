// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The files of a home's folder. Each is for its user alone, and each change
//! of one is a `Point`.

use std::fs::{DirBuilder, File, Metadata, OpenOptions, Permissions, TryLockError};
use std::io::{self, ErrorKind, Write as _};
use std::os::unix::fs::{
    DirBuilderExt as _, FileExt as _, MetadataExt as _, OpenOptionsExt as _, PermissionsExt as _,
};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

use rustix::fs::{FallocateFlags, fallocate};
use rustix::io::Errno;

use crate::points::Point;

/// Makes `folder` for this user alone, if it is not there. One that is there
/// and is not is no folder of the home's.
pub(crate) fn folder(folder: &Path) -> io::Result<()> {
    if !is_there(folder)? {
        let made = Point::FolderMade.passing(|| {
            DirBuilder::new().mode(FOLDER).create(folder)?;
            // Whatever the process was started with takes away, and the folder
            // it is made in hands on.
            std::fs::set_permissions(folder, Permissions::from_mode(FOLDER))
        });
        match made {
            Err(why) if why.kind() == ErrorKind::AlreadyExists => {}
            made => made?,
        }
    }
    if is_private(folder)? {
        Ok(())
    } else {
        Err(ErrorKind::PermissionDenied.into())
    }
}

/// Whether anything has this name, a link to nothing too.
pub(crate) fn is_there(path: &Path) -> io::Result<bool> {
    match path.symlink_metadata() {
        Err(why) if why.kind() == ErrorKind::NotFound => Ok(false),
        found => found.map(|_| true),
    }
}

/// What a folder of a home may be used for, and by whom: its user alone.
const FOLDER: u32 = 0o700;
/// And a file, which nobody runs.
const FILE: u32 = 0o600;

/// Whether `found` is this user's, and for them alone as it should be: with
/// nothing more, such as a group it hands on or a user it is run as.
fn is_own(found: &Metadata, mode: u32) -> bool {
    found.uid() == rustix::process::geteuid().as_raw() && found.mode() & 0o7777 == mode
}

/// Whether `folder` is one, this user's, and shut to every other.
pub(crate) fn is_private(folder: &Path) -> io::Result<bool> {
    let found = folder.metadata()?;
    Ok(found.is_dir() && is_own(&found, FOLDER))
}

/// Whether each of `names` in `folder` that is there is a file of this user's
/// alone.
pub(crate) fn are_private(
    folder: &Path,
    names: impl IntoIterator<Item: AsRef<Path>>,
) -> io::Result<bool> {
    for name in names {
        match folder.join(name).metadata() {
            Err(why) if why.kind() == ErrorKind::NotFound => {}
            Err(why) => return Err(why),
            Ok(found) => {
                if !found.is_file() || !is_own(&found, FILE) {
                    return Ok(false);
                }
            }
        }
    }
    Ok(true)
}

/// Shuts a file that is being made to every other user, whatever the process
/// was started with leaves open.
fn shut(file: &File) -> io::Result<()> {
    file.set_permissions(Permissions::from_mode(FILE))
}

/// The file at `path`, made empty if it is not there.
pub(crate) fn file(path: &Path) -> io::Result<File> {
    let mut open = OpenOptions::new();
    let open = open.read(true).write(true).mode(FILE);
    match open.open(path) {
        Err(why) if why.kind() == ErrorKind::NotFound => Point::FileMade.passing(|| {
            let file = open.create(true).open(path)?;
            shut(&file)?;
            Ok(file)
        }),
        found => found,
    }
}

/// A handle by which this process may have locked a file. It lets go of the
/// lock as it goes, and not only of the handle: a process that was started
/// meanwhile has the same one until it runs its own program, and would keep
/// the lock for as long.
struct Locking(File);

impl Drop for Locking {
    fn drop(&mut self) {
        // One that cannot be let go of goes with the last handle.
        let _ = self.0.unlock();
    }
}

/// The lock of a home's folder. Whoever holds the file that has its name has
/// the folder, and lets go of it when the process ends, however it does.
///
/// An opening that takes the home from one that is alive and stopped
/// answering cannot have the lock that one holds. It puts one of its own in
/// its place, in the very transaction that takes the home: so the file that
/// has the name is always the last holder's, and whoever gets hold of it
/// knows that the last holder is gone.
pub(crate) struct Lock {
    path: PathBuf,
    file: Locking,
    held: bool,
}

/// What a lock is called before it has its place.
pub(crate) const LOCK_PART: &str = "lock.part";

impl Lock {
    /// Holds the lock of the home in `folder` if nobody else does.
    pub(crate) fn of(folder: &Path) -> io::Result<Self> {
        let path = folder.join("lock");
        let file = Locking(file(&path)?);
        let held = file.0.try_lock().is_ok();
        Ok(Self { path, file, held })
    }

    /// Whether this is the folder's, and held. One that another opening
    /// replaced meanwhile says nothing of who has the home now.
    pub(crate) fn holds(&self) -> bool {
        let same = |now: Metadata| {
            let own = self.file.0.metadata();
            own.is_ok_and(|own| (own.dev(), own.ino()) == (now.dev(), now.ino()))
        };
        self.held && self.path.metadata().is_ok_and(same)
    }

    /// Puts a lock that this process holds in its place. Whoever calls it is
    /// taking the home, and holds off every other that would.
    pub(crate) fn replace(&mut self) -> io::Result<()> {
        let folder = self.path.parent().unwrap_or(&self.path);
        let part = folder.join(LOCK_PART);
        delete(&part, Point::Clear)?;
        let own = Locking(file(&part)?);
        own.0.try_lock().map_err(io::Error::from)?;
        let named = alone(folder, || name(&part, &self.path, Point::LockTaken))?;
        // Someone who had the lock is at what comes with it still.
        named.ok_or(ErrorKind::WouldBlock)?;
        (self.file, self.held) = (own, true);
        Ok(())
    }

    /// Makes `change` if this holds the folder, and says whether it does. No
    /// other puts its own lock in the place of this one before it is made.
    pub(crate) fn while_held(&self, change: impl FnOnce() -> io::Result<()>) -> io::Result<bool> {
        let folder = self.path.parent().unwrap_or(&self.path);
        let made = alone(folder, || {
            let holds = self.holds();
            if holds {
                change()?;
            }
            Ok(holds)
        });
        Ok(made?.unwrap_or(false))
    }
}

/// How long whoever is at the lock of a folder is waited for. What they do
/// takes no time, unless their process sleeps.
const PATIENCE: Duration = Duration::from_millis(250);

/// Runs `work` while nobody else runs any on `folder`, which its own handle
/// says, whichever file is its lock. None if someone does for too long.
fn alone<T>(folder: &Path, work: impl FnOnce() -> io::Result<T>) -> io::Result<Option<T>> {
    let handle = Locking(File::open(folder)?);
    let until = Instant::now() + PATIENCE;
    loop {
        match handle.0.try_lock() {
            Ok(()) => return work().map(Some),
            Err(TryLockError::WouldBlock) if Instant::now() < until => {
                thread::sleep(Duration::from_millis(1));
            }
            Err(TryLockError::WouldBlock) => return Ok(None),
            Err(TryLockError::Error(why)) => return Err(why),
        }
    }
}

/// Deletes what others were making in `folder` when they ended, or lost it.
pub(crate) fn clear(folder: &Path, begun: &str) -> io::Result<()> {
    for found in std::fs::read_dir(folder)? {
        let found = found?;
        if found.file_name().to_string_lossy().starts_with(begun) {
            delete(&found.path(), Point::Clear)?;
        }
    }
    Ok(())
}

/// What a file is to hold.
pub(crate) enum Content<'b> {
    Bytes(&'b [u8]),
    /// Nothing that is read: this much of the disk, kept from others.
    Room(u64),
}

/// Puts a file at `place`, whole or not at all. It is written at `beside`,
/// which is of the same filesystem, and is on the disk before it has its
/// name.
pub(crate) fn put(
    content: &Content<'_>,
    (beside, written): (&Path, Point),
    (place, named): (&Path, Point),
) -> io::Result<()> {
    let put = write(content, beside, written).and_then(|()| name(beside, place, named));
    if put.is_err() {
        // One that was put in its place is not there any more.
        let _ = delete(beside, Point::Clear);
    }
    put
}

/// Writes a file that has no place yet, and has the disk keep it.
pub(crate) fn write(content: &Content<'_>, at: &Path, point: Point) -> io::Result<()> {
    point.passing(|| write_whole(content, at))
}

fn write_whole(content: &Content<'_>, at: &Path) -> io::Result<()> {
    let mut open = OpenOptions::new();
    let open = open.write(true).create(true).truncate(true).mode(FILE);
    let mut file = open.open(at)?;
    shut(&file)?;
    match content {
        Content::Bytes(bytes) => file.write_all(bytes)?,
        Content::Room(length) => match fallocate(&file, FallocateFlags::empty(), 0, *length) {
            // The filesystem keeps no room for what was not written.
            Err(Errno::OPNOTSUPP) => file.write_all(&noise(*length))?,
            kept => kept?,
        },
    }
    file.sync_all()
}

/// This many bytes that no filesystem makes less of (xorshift64*). Zeros take
/// no room on one that packs what it writes.
fn noise(length: u64) -> Vec<u8> {
    let mut state = 0x9e37_79b9_7f4a_7c15_u64;
    let words = (0..length.div_ceil(8)).flat_map(|_| {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        state.wrapping_mul(0x2545_f491_4f6c_dd1d).to_le_bytes()
    });
    let length = usize::try_from(length).unwrap_or(usize::MAX);
    words.take(length).collect()
}

/// Whether the file at `path` is this long and the disk has given it all its
/// room. One can be as long and have none.
pub(crate) fn has_room(path: &Path, length: u64) -> bool {
    path.symlink_metadata().is_ok_and(|found| {
        // A block is this long to whoever asks, whatever the disk's are.
        let given = found.blocks().saturating_mul(512);
        found.is_file() && found.len() == length && given >= length
    })
}

/// A file that is made a piece at a time, in any order, beside its place. What
/// is there of it already stays.
pub(crate) struct Beside(File);

impl Beside {
    pub(crate) fn begin(path: &Path) -> io::Result<Self> {
        file(path).map(Self)
    }

    pub(crate) fn read(&self, start: u64, length: u64) -> io::Result<Vec<u8>> {
        let length = usize::try_from(length).map_err(|_| ErrorKind::FileTooLarge)?;
        let mut bytes = vec![0; length];
        self.0.read_exact_at(&mut bytes, start)?;
        Ok(bytes)
    }

    pub(crate) fn write(&self, start: u64, bytes: &[u8]) -> io::Result<()> {
        Point::PulledSome.passing(|| self.0.write_all_at(bytes, start))
    }

    /// Has it be `length` bytes long, and the disk keep it.
    pub(crate) fn end(&self, length: u64) -> io::Result<()> {
        Point::PulledSome.passing(|| self.0.set_len(length))?;
        self.0.sync_all()
    }
}

/// Puts the file at `from` in its place. Both are in one folder.
pub(crate) fn name(from: &Path, to: &Path, at: Point) -> io::Result<()> {
    at.passing(|| std::fs::rename(from, to))?;
    settle(to.parent().unwrap_or(to))
}

/// Has the disk keep which names `folder` holds.
pub(crate) fn settle(folder: &Path) -> io::Result<()> {
    File::open(folder)?.sync_all()
}

/// Deletes the file at `path`. One that is not there is deleted, and that is
/// no change.
pub(crate) fn delete(path: &Path, at: Point) -> io::Result<()> {
    if !is_there(path)? {
        return Ok(());
    }
    match at.passing(|| std::fs::remove_file(path)) {
        Err(why) if why.kind() == ErrorKind::NotFound => Ok(()),
        gone => gone,
    }
}

/// Deletes `folder` if it is there and holds nothing.
pub(crate) fn delete_empty(folder: &Path) -> io::Result<()> {
    if !is_there(folder)? || std::fs::read_dir(folder)?.next().is_some() {
        return Ok(());
    }
    Point::FolderGone.passing(|| std::fs::remove_dir(folder))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A folder of a test's own, gone with it.
    struct Home(PathBuf);

    impl Drop for Home {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// One that opened the file before another took its place may get hold of
    /// it after: whoever had it is gone, and is not who has the home.
    #[test]
    fn a_lock_that_was_replaced_says_nothing_of_who_has_the_home() {
        let name = format!("arca-lock-{}", std::process::id());
        let home = Home(std::env::temp_dir().join(name));
        folder(&home.0).unwrap();
        let first = Lock::of(&home.0).unwrap();
        assert!(first.holds());
        let mut early = Lock::of(&home.0).unwrap();
        let mut second = Lock::of(&home.0).unwrap();
        assert!(!early.holds() && !second.holds());
        second.replace().unwrap();
        assert!(second.holds() && !first.holds());
        drop(first);
        // It is held, and is not the home's.
        early.held = early.file.0.try_lock().is_ok();
        assert!(early.held && !early.holds());
        assert!(!Lock::of(&home.0).unwrap().holds());
        // The one that has it lets go of it as it goes.
        drop(second);
        assert!(Lock::of(&home.0).unwrap().holds());
    }

    /// A process that is being started has every handle of the one that starts
    /// it, until it runs its own program.
    #[test]
    fn a_lock_is_let_go_of_though_another_process_has_its_handle() {
        let name = format!("arca-inherited-{}", std::process::id());
        let home = Home(std::env::temp_dir().join(name));
        folder(&home.0).unwrap();
        let first = Lock::of(&home.0).unwrap();
        assert!(first.holds());
        // What a fork copies is the handle and not the lock, as this does.
        let inherited = first.file.0.try_clone().unwrap();
        drop(first);
        let mut second = Lock::of(&home.0).unwrap();
        assert!(second.holds());
        // Nor is one kept that never got its place.
        let replaced = second.replace();
        assert!(replaced.is_ok() && second.holds());
        drop(inherited);
        assert!(second.holds());
    }

    /// Whichever comes first is through before the other begins.
    #[test]
    fn a_lock_is_not_replaced_while_its_holder_is_at_the_folder() {
        let name = format!("arca-alone-{}", std::process::id());
        let home = Home(std::env::temp_dir().join(name));
        folder(&home.0).unwrap();
        let first = Lock::of(&home.0).unwrap();
        let mut second = Lock::of(&home.0).unwrap();
        let mut refused = None;
        let changed = first.while_held(|| {
            refused = second.replace().err().map(|why| why.kind());
            assert!(first.holds());
            Ok(())
        });
        assert!(changed.unwrap());
        assert_eq!(refused, Some(ErrorKind::WouldBlock));
        // It is waited for a while, and not refused at once.
        let (began, begun) = std::sync::mpsc::channel();
        let replaced = thread::scope(|scope| {
            let replaces = scope.spawn(move || {
                begun.recv().unwrap();
                second.replace()
            });
            let slow = first.while_held(|| {
                began.send(()).unwrap();
                thread::sleep(Duration::from_millis(20));
                Ok(())
            });
            assert!(slow.unwrap());
            replaces.join().unwrap()
        });
        replaced.unwrap();
        let after = first.while_held(|| panic!("it is another's folder"));
        assert!(!after.unwrap());
    }
}
