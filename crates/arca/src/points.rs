// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every place at which the home's folder changes. Nothing changes it but
//! what takes one of these (`Db::commit`, `Db::fold` and `disk`), so that
//! the crash suite, which ends a process at each of them, knows them all.

macro_rules! points {
    ($($(#[$of:meta])* $name:ident),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum Point {
            $($(#[$of])* $name),+
        }

        #[cfg(feature = "testkit")]
        impl Point {
            pub const ALL: &[Self] = &[$(Self::$name),+];
        }
    };
}

points! {
    /// A folder of the home is made.
    FolderMade,
    /// The home's lock or its file is made, empty.
    FileMade,
    /// The home's lock is put in the place of one whose holder lost it.
    LockTaken,
    /// The commit by which an opening gets the home.
    Take,
    /// A commit of an opening that has it: a migration, an index.
    Prepare,
    /// The commit that says that the file was put back from a snapshot.
    Declare,
    /// What another opening was still writing is cleared away.
    Clear,
    /// The reserve is written beside its place.
    ReserveWritten,
    /// It is put in its place.
    ReserveMade,
    /// It is let go of.
    ReserveFreed,
    /// The commit of what a domain wrote.
    Write,
    /// The commit that deletes the records nobody is owed any more.
    Prune,
    /// The commit that holds room on the disk for what was charged.
    Charge,
    /// The commit that renews the lease or lets it go.
    Lease,
    /// The journal is folded into the file.
    Fold,
    /// The commit that counts a blob before its bytes are written.
    Stage,
    /// A blob is written beside its place.
    ObjectWritten,
    /// It is put in its place.
    ObjectMade,
    /// The commit that gives back the room it was promised.
    Staged,
    /// A commit that lets go of what nothing refers to.
    Drop,
    /// A blob that nobody holds is deleted, before its rows are.
    ObjectGone,
    /// The commit that deletes the rows of blobs that are gone.
    Collect,
    /// The folder of a scope that holds nothing is deleted.
    FolderGone,
    /// Some of a file is written beside its place, as object storage has it.
    PulledSome,
    /// It is put in its place.
    Pulled,
}

impl Point {
    /// Makes one change of the folder. A process that a test ends here ends
    /// right before it or right after.
    pub(crate) fn passing<T>(self, change: impl FnOnce() -> T) -> T {
        #[cfg(feature = "testkit")]
        ending::at(self, false);
        let changed = change();
        #[cfg(feature = "testkit")]
        ending::at(self, true);
        changed
    }
}

#[cfg(feature = "testkit")]
pub(crate) mod ending {
    use std::fs::File;
    use std::io::Write as _;
    use std::sync::{Mutex, PoisonError};

    use rustix::process::{Signal, getpid, kill_process};

    use super::Point;

    /// Where the process ends: before or after which change, and how many
    /// times it goes past that first.
    static END: Mutex<Option<(Point, bool, u32)>> = Mutex::new(None);

    pub(crate) fn set(point: Point, after: bool, passes: u32) {
        *END.lock().unwrap_or_else(PoisonError::into_inner) = Some((point, after, passes));
    }

    /// Where each change is written down once it is made.
    static CHANGES: Mutex<Option<File>> = Mutex::new(None);

    pub(crate) fn note(changes: File) {
        *CHANGES.lock().unwrap_or_else(PoisonError::into_inner) = Some(changes);
    }

    pub(super) fn at(point: Point, after: bool) {
        let mut changes = CHANGES.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(changes) = changes.as_mut().filter(|_| after) {
            // Whoever reads them misses one that could not be written.
            let _ = writeln!(changes, "{}", point as usize);
        }
        let mut end = END.lock().unwrap_or_else(PoisonError::into_inner);
        match &mut *end {
            Some((at, when, 0)) if (*at, *when) == (point, after) => {
                // Nothing of the process runs after this: no destructor, and
                // no other thread.
                let _ = kill_process(getpid(), Signal::KILL);
                loop {
                    std::thread::park();
                }
            }
            Some((at, when, passes)) if (*at, *when) == (point, after) => *passes -= 1,
            _ => {}
        }
    }
}
