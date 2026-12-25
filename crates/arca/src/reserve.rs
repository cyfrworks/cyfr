// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Room on the disk that is kept from everything else, so that a right can
//! still be taken away once the disk is full.
//!
//! A file holds the room. Once the disk is nearly full the latch turns, and
//! only then is the file let go of: what it held is there for the commits
//! the latch lets through.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use std::{io, thread};

use crate::disk::{self, Content};
use crate::engine::Machine;
use crate::points::Point;
use crate::store::ReserveState;

/// How often the disk is looked at.
pub(crate) const EVERY: Duration = Duration::from_secs(5);

/// What is kept free.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Marks {
    /// With less than this free, the home takes on nothing more.
    pub(crate) mark: u64,
    /// How long the file is.
    pub(crate) reserve: u64,
}

impl Marks {
    pub(crate) const HOME: Self = Self {
        mark: 64 * 1024 * 1024,
        reserve: 64 * 1024 * 1024,
    };

    /// What has to be free for a home to take on more again. What the file
    /// gave back does not count as room.
    pub(crate) fn clear(self) -> u64 {
        self.mark.saturating_add(self.reserve)
    }
}

/// What to do after a look at the disk.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Next {
    /// It is as it should be.
    Hold,
    /// Turn the latch, and let go of the file after.
    Trip,
    /// There is room again. The file is made if it is not there, and the
    /// latch turns back once it is.
    Clear,
}

/// `free` is none where the disk did not say. `whole` is whether the file is
/// there as it should be.
fn next(was: ReserveState, free: Option<u64>, whole: bool, marks: Marks) -> Next {
    let free = free.unwrap_or(0);
    match was {
        ReserveState::Ok if free >= marks.mark && whole => Next::Hold,
        ReserveState::Ok => Next::Trip,
        ReserveState::Depleted if free >= marks.clear() => Next::Clear,
        // A file whose letting go failed is let go of now.
        ReserveState::Depleted if whole => Next::Trip,
        ReserveState::Depleted => Next::Hold,
    }
}

/// Where the reserve is.
enum Kept {
    /// `reserve` in the home's folder.
    Folder(PathBuf),
    /// Of a home that has no folder: whether it would be there.
    #[cfg(feature = "testkit")]
    Memory(AtomicBool),
}

const FILE: &str = "reserve";
const PART: &str = "reserve.part";

pub(crate) struct Reserve {
    kept: Kept,
    machine: Arc<dyn Machine>,
    pub(crate) marks: Marks,
    depleted: AtomicBool,
    /// One look at a time.
    looking: Mutex<()>,
}

impl Reserve {
    /// The reserve of the home in `folder`. One whose file is there held its
    /// room until now, and one without it has none.
    pub(crate) fn of(folder: &Path, machine: Arc<dyn Machine>, marks: Marks) -> Self {
        let kept = Kept::Folder(folder.to_owned());
        Self::new(kept, machine, marks)
    }

    #[cfg(feature = "testkit")]
    pub(crate) fn memory(machine: Arc<dyn Machine>, marks: Marks) -> Self {
        Self::new(Kept::Memory(AtomicBool::new(false)), machine, marks)
    }

    fn new(kept: Kept, machine: Arc<dyn Machine>, marks: Marks) -> Self {
        let reserve = Self {
            kept,
            machine,
            marks,
            depleted: AtomicBool::new(false),
            looking: Mutex::default(),
        };
        let depleted = !reserve.whole();
        reserve.depleted.store(depleted, Ordering::SeqCst);
        reserve
    }

    pub(crate) fn state(&self) -> ReserveState {
        if self.depleted.load(Ordering::SeqCst) {
            ReserveState::Depleted
        } else {
            ReserveState::Ok
        }
    }

    /// What the disk has free now.
    pub(crate) fn free(&self) -> io::Result<u64> {
        self.machine.free(match &self.kept {
            Kept::Folder(folder) => folder,
            #[cfg(feature = "testkit")]
            Kept::Memory(_) => Path::new(""),
        })
    }

    fn looks(&self) -> MutexGuard<'_, ()> {
        self.looking.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Lets go of the reserve if the disk has no room without it. An opening
    /// writes before it can make one, and may need what it held.
    pub(crate) fn ease(&self) {
        let _one = self.looks();
        match &self.kept {
            // What an opening that ended was making.
            Kept::Folder(folder) => {
                let _ = disk::delete(&folder.join(PART), Point::Clear);
            }
            #[cfg(feature = "testkit")]
            Kept::Memory(_) => {}
        }
        let free = self.free().ok();
        if self.whole() && next(ReserveState::Ok, free, true, self.marks) == Next::Trip {
            self.trip();
        }
    }

    /// Looks at the disk, and does what follows from it.
    pub(crate) fn look(&self) {
        let _one = self.looks();
        match next(self.state(), self.free().ok(), self.whole(), self.marks) {
            Next::Hold => {}
            Next::Trip => self.trip(),
            Next::Clear => {
                if self.whole() || self.make().is_ok() {
                    self.depleted.store(false, Ordering::SeqCst);
                }
            }
        }
    }

    /// The latch turns first. The room the file gives back is never taken
    /// for room to take on more.
    fn trip(&self) {
        self.depleted.store(true, Ordering::SeqCst);
        match &self.kept {
            // One that stays is let go of at the next look.
            Kept::Folder(folder) => {
                let _ = disk::delete(&folder.join(FILE), Point::ReserveFreed);
            }
            #[cfg(feature = "testkit")]
            Kept::Memory(there) => there.store(false, Ordering::SeqCst),
        }
    }

    fn whole(&self) -> bool {
        match &self.kept {
            Kept::Folder(folder) => folder
                .join(FILE)
                .symlink_metadata()
                .is_ok_and(|found| found.is_file() && found.len() == self.marks.reserve),
            #[cfg(feature = "testkit")]
            Kept::Memory(there) => there.load(Ordering::SeqCst),
        }
    }

    fn make(&self) -> io::Result<()> {
        match &self.kept {
            Kept::Folder(folder) => disk::put(
                &Content::Room(self.marks.reserve),
                (&folder.join(PART), Point::ReserveWritten),
                (&folder.join(FILE), Point::ReserveMade),
            ),
            #[cfg(feature = "testkit")]
            Kept::Memory(there) => {
                there.store(true, Ordering::SeqCst);
                Ok(())
            }
        }
    }
}

/// Looks at the disk every few seconds, on a thread of its own: the writer
/// may be held up by the very disk that is full.
pub(crate) struct Monitor {
    ends: mpsc::Sender<()>,
    thread: thread::JoinHandle<()>,
}

impl Monitor {
    pub(crate) fn start(reserve: Arc<Reserve>, every: Duration) -> io::Result<Self> {
        let (ends, ended) = mpsc::channel();
        let thread = thread::Builder::new().name("arca-reserve".to_owned());
        let thread = thread.spawn(move || {
            while ended.recv_timeout(every) == Err(RecvTimeoutError::Timeout) {
                reserve.look();
            }
        })?;
        Ok(Self { ends, thread })
    }

    /// Answers once it looks no more: the folder may be another opening's
    /// after.
    pub(crate) fn end(self) {
        drop(self.ends);
        let _ = self.thread.join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ReserveState::{Depleted, Ok as Held};

    const MARKS: Marks = Marks {
        mark: 100,
        reserve: 50,
    };

    #[test]
    fn the_latch_turns_at_the_mark_and_back_past_what_the_file_gave() {
        for (was, free, whole, then) in [
            (Held, Some(100), true, Next::Hold),
            (Held, Some(99), true, Next::Trip),
            // The disk does not say, and the file is gone.
            (Held, None, true, Next::Trip),
            (Held, Some(1_000), false, Next::Trip),
            (Depleted, Some(149), false, Next::Hold),
            (Depleted, Some(150), false, Next::Clear),
            (Depleted, None, false, Next::Hold),
            // The file could not be let go of, or is there again.
            (Depleted, Some(149), true, Next::Trip),
            (Depleted, Some(150), true, Next::Clear),
        ] {
            assert_eq!(
                next(was, free, whole, MARKS),
                then,
                "{was:?} {free:?} {whole}"
            );
        }
    }

    /// It looks by itself, and no more once it was ended.
    #[cfg(feature = "testkit")]
    #[test]
    fn the_disk_is_looked_at_again_and_again_until_the_home_closes() {
        let clock = crate::testkit::clock();
        clock.leave_free(MARKS.clear());
        let reserve = Arc::new(Reserve::memory(Arc::new(clock.clone()), MARKS));
        let monitor = Monitor::start(reserve.clone(), Duration::from_millis(1)).unwrap();
        for (free, state) in [
            (MARKS.clear(), Held),
            (MARKS.mark - 1, Depleted),
            (MARKS.clear(), Held),
        ] {
            clock.leave_free(free);
            let began = std::time::Instant::now();
            while reserve.state() != state {
                assert!(began.elapsed() < Duration::from_secs(20), "{state:?}");
                thread::yield_now();
            }
        }
        monitor.end();
        assert_eq!(Arc::strong_count(&reserve), 1);
    }

    /// Freeing the file gives back as much as it held. Whatever is free
    /// after that alone does not turn the latch back.
    #[test]
    fn what_the_file_gave_back_never_turns_the_latch_back() {
        for free in 0..MARKS.mark {
            assert_eq!(next(Held, Some(free), true, MARKS), Next::Trip);
            let after = Some(free + MARKS.reserve);
            assert_eq!(next(Depleted, after, false, MARKS), Next::Hold, "{free}");
        }
    }
}
