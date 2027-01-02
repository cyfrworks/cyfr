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
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;
use std::{io, thread};

use prima::Activation;

use crate::disk::{self, Content};
use crate::engine::Machine;
use crate::points::Point;
use crate::store::{Lane, ReserveState};

/// How often the disk is looked at.
pub(crate) const EVERY: Duration = Duration::from_secs(5);

/// What is kept free.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Marks {
    /// With less than this free, the home takes on nothing more.
    pub(crate) mark: u64,
    /// How long the file is.
    pub(crate) reserve: u64,
    /// How much of what the file gave back is for taking authority away alone.
    /// What gives room back is done above that.
    pub(crate) kept: u64,
    /// The most that one write takes of the disk after the last look at it: what
    /// SQLite holds of it until it commits, which is its page cache
    /// (`db::CACHE_KIB`), and what a statement writes between two looks
    /// (`db::STEPS`): a few rows, each no longer than a build's log.
    pub(crate) write: u64,
}

impl Marks {
    pub(crate) const HOME: Self = Self {
        mark: 64 * 1024 * 1024,
        reserve: 64 * 1024 * 1024,
        kept: 32 * 1024 * 1024,
        write: 16 * 1024 * 1024,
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
    /// `reserve` in the home's folder, and what this opening calls one it is
    /// making.
    Folder { file: PathBuf, part: PathBuf },
    /// Of a home that has no folder: whether it would be there.
    #[cfg(feature = "testkit")]
    Memory(AtomicBool),
}

const FILE: &str = "reserve";
/// What the name of one that is being made begins with. Its opening's name
/// is the rest, so that no two write the same.
pub(crate) const PART: &str = "reserve.part";

/// Changes the file of a home that is this opening's, while no other can take
/// it, and says whether it did. An opening that lost the home changes
/// nothing: the file is another's by then.
pub(crate) type Fence<'f> = &'f dyn Fn(Change) -> bool;
pub(crate) type Change = Box<dyn FnOnce() -> io::Result<()> + Send>;

pub(crate) struct Reserve {
    kept: Kept,
    machine: Arc<dyn Machine>,
    pub(crate) marks: Marks,
    depleted: AtomicBool,
    /// One look at a time.
    looking: Mutex<()>,
}

/// Lets go of what the last opening of the home in `folder` kept, if the disk
/// has no room without it. Whoever calls it is taking the home, and holds
/// off every other that would.
pub(crate) fn ease(folder: &Path, machine: &dyn Machine, marks: Marks) -> io::Result<()> {
    if is_low(folder, machine, marks) {
        free(folder)?;
    }
    Ok(())
}

/// Whether the disk has no room without the reserve. One that does not say
/// has none.
pub(crate) fn is_low(folder: &Path, machine: &dyn Machine, marks: Marks) -> bool {
    machine.free(folder).map_or(true, |free| free < marks.mark)
}

/// Lets go of the reserve in `folder`.
pub(crate) fn free(folder: &Path) -> io::Result<()> {
    disk::delete(&folder.join(FILE), Point::ReserveFreed)
}

impl Reserve {
    /// The reserve of the home in `folder`, which is this opening's. One
    /// whose file is there held its room until now, and one without it has
    /// none.
    pub(crate) fn of(
        folder: &Path,
        opening: Activation,
        machine: Arc<dyn Machine>,
        marks: Marks,
    ) -> Self {
        let kept = Kept::Folder {
            file: folder.join(FILE),
            part: folder.join(format!("{PART}.{opening}")),
        };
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

    /// Whether anything is written in `lane` now: while the latch is turned only what
    /// takes authority away, and what gives room back as long as more is free
    /// than what is kept for the first and what one write may take yet. A disk that
    /// does not say has no more.
    pub(crate) fn takes(&self, lane: Lane) -> bool {
        match lane {
            Lane::Control => true,
            _ if self.state() == ReserveState::Ok => true,
            Lane::Room => self
                .free()
                .is_ok_and(|free| free > self.marks.kept + self.marks.write),
            Lane::Normal | Lane::Audit => false,
        }
    }

    /// What the disk has free now.
    pub(crate) fn free(&self) -> io::Result<u64> {
        self.machine.free(match &self.kept {
            Kept::Folder { file, .. } => file.parent().unwrap_or(file),
            #[cfg(feature = "testkit")]
            Kept::Memory(_) => Path::new(""),
        })
    }

    /// Looks at the disk, and does what follows from it. The latch is of this
    /// opening alone and turns at once. The file is the home's, and only
    /// whoever has the home changes it.
    pub(crate) fn look(&self, fence: Fence<'_>) {
        let _one = self.looking.lock().unwrap_or_else(PoisonError::into_inner);
        match next(self.state(), self.free().ok(), self.whole(), self.marks) {
            Next::Hold => {}
            Next::Trip => {
                // The room the file gives back is never taken for room to
                // take on more. One that stays is let go of at the next look.
                self.depleted.store(true, Ordering::SeqCst);
                self.free_file(fence);
            }
            Next::Clear => {
                if self.whole() || self.make(fence) {
                    self.depleted.store(false, Ordering::SeqCst);
                }
            }
        }
    }

    fn free_file(&self, fence: Fence<'_>) {
        match &self.kept {
            Kept::Folder { file, .. } => {
                let file = file.clone();
                fence(Box::new(move || disk::delete(&file, Point::ReserveFreed)));
            }
            #[cfg(feature = "testkit")]
            Kept::Memory(there) => there.store(false, Ordering::SeqCst),
        }
    }

    fn whole(&self) -> bool {
        match &self.kept {
            Kept::Folder { file, .. } => disk::has_room(file, self.marks.reserve),
            #[cfg(feature = "testkit")]
            Kept::Memory(there) => there.load(Ordering::SeqCst),
        }
    }

    /// Writes one beside its place, which takes a while and holds nobody up,
    /// and has it put there.
    fn make(&self, fence: Fence<'_>) -> bool {
        match &self.kept {
            Kept::Folder { file, part } => {
                let room = Content::Room(self.marks.reserve);
                let made = disk::write(&room, part, Point::ReserveWritten).is_ok() && {
                    let (part, file) = (part.clone(), file.clone());
                    fence(Box::new(move || {
                        disk::name(&part, &file, Point::ReserveMade)
                    }))
                };
                if !made {
                    let _ = disk::delete(part, Point::Clear);
                }
                made
            }
            #[cfg(feature = "testkit")]
            Kept::Memory(there) => {
                there.store(true, Ordering::SeqCst);
                true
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
    /// `look` is one look.
    pub(crate) fn start(look: impl Fn() + Send + 'static, every: Duration) -> io::Result<Self> {
        let (ends, ended) = mpsc::channel();
        let thread = thread::Builder::new().name("arca-reserve".to_owned());
        let thread = thread.spawn(move || {
            while ended.recv_timeout(every) == Err(RecvTimeoutError::Timeout) {
                look();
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
        kept: 25,
        write: 5,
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
        let looks = reserve.clone();
        let look = move || looks.look(&|change| change().is_ok());
        let monitor = Monitor::start(look, Duration::from_millis(1)).unwrap();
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

    /// What is kept for taking authority away is there for nothing else, however
    /// little is free, and what gives room back is done above it.
    #[cfg(feature = "testkit")]
    #[test]
    fn what_gives_room_back_leaves_what_is_kept_for_taking_authority_away() {
        let clock = crate::testkit::clock();
        clock.leave_free(MARKS.clear());
        let reserve = Reserve::memory(Arc::new(clock.clone()), MARKS);
        let lanes = [Lane::Control, Lane::Room, Lane::Normal, Lane::Audit];
        reserve.look(&|change| change().is_ok());
        assert_eq!(lanes.map(|lane| reserve.takes(lane)), [true; 4]);
        for (free, room) in [(MARKS.mark - 1, true), (31, true), (30, false), (0, false)] {
            clock.leave_free(free);
            reserve.look(&|change| change().is_ok());
            let takes = lanes.map(|lane| reserve.takes(lane));
            assert_eq!(takes, [true, room, false, false], "{free}");
        }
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
