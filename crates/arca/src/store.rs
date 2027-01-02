// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's one file: opening it, holding it, and running transactions on
//! it.

use std::path::{Path, PathBuf};
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc;
#[cfg(feature = "testkit")]
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use prima::{Activation, Generation, HomeId, Mark, RestoreId};
use rustix::time::{ClockId, clock_gettime};
use serde::{Deserialize, Serialize};
use tokio::sync::{oneshot, watch};

use crate::blob::{Blobs, Depot, Quota};
use crate::domain::DomainSpec;
use crate::engine::{Engine, Heads, Machine, Watch};
use crate::error::StoreError;
use crate::event::Head;
use crate::holding;
use crate::lease::{Claim, LEASE_MS, MARGIN_MS};
use crate::open::{self, Terms};
use crate::plan::Plans;
use crate::queue::{Queue, Refused, Slot};
use crate::replica::{CopyStatus, Pace, Replica, Shared, Upkeep};
use crate::reserve::{Change, Marks, Reserve};
use crate::tx::{ReadTx, WriteTx};
use crate::wait::{Alarms, within};
use crate::witness::SecurityCap;

/// How long a statement of a transaction has from when it begins: one that
/// still runs then is stopped.
pub(crate) const BUDGET: Duration = Duration::from_millis(250);
/// How long one has that says it needs longer (`Store::write_within`), and by
/// when every one is at its end or comes to nothing. A renewal of the lease
/// waits for one at most, and has many times as long.
pub const LONGEST: Duration = Duration::from_secs(2);
/// How often at least whoever renews the lease looks at the clock while it
/// waits, and how long at most it waits before it tries again.
const TICK: Duration = Duration::from_millis(250);

/// Unix milliseconds, by the machine's clock.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct WallTime(pub u64);

/// What opening a home gives, once for each process.
pub struct Opening {
    /// The handle every part is given.
    pub store: Store,
    /// `cyfrd` hands it to Sanctum, and nobody else has one.
    pub cap: SecurityCap,
    /// `cyfrd` runs its renewal.
    pub lease: LeaseKeeper,
    pub standing: FileStanding,
}

/// What the file was when it was opened.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileStanding {
    /// There was none.
    Fresh,
    Continued,
    /// It was put back from a snapshot, and says so.
    RestoreDeclared(RestoreId),
}

/// Why a home does not open.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenError {
    /// Another process holds it.
    Held,
    /// This one had it, and took longer to open it than it is had for without
    /// a renewal. What it had begun is undone, and it has let go.
    Late,
    /// The folder is another home's. Nothing was written.
    AnotherHome,
    /// There is no home in the folder, where one is asked for that is there.
    Absent,
    /// The folder, or a folder or a file of the home in it, is another user's
    /// or is not for its user alone: a folder is `0700` and a file `0600`.
    /// Whoever set the home up says whose it is.
    Exposed,
    /// The machine does not let this user open or write a file of the home.
    Denied,
    /// The home is another node's, or may be: its claim says so.
    Elsewhere,
    /// The object storage the home is kept in does not answer, or not whether
    /// the home is this node's.
    Unreached,
    /// The next claim exceeds the wire limit, or a required copy failed.
    ClaimTooLarge,
    /// The home is kept in object storage as well, and opens by its claim
    /// there alone, which whoever opens it did not say how to reach.
    Unclaimed,
    /// The file has less than object storage was told of it. Nothing was
    /// written.
    Behind,
    /// Object storage has no whole copy of a home that this node has no file
    /// of, or no claim of one that was claimed.
    Unrestorable,
    /// A restore of the home is declared, and takes away what is made before
    /// the home has opened once: nobody has it aside until then. Nothing was
    /// written.
    RestoreDeclared,
    /// The file is older than one already served, or of before a commit that
    /// took authority away. Nothing was written.
    RolledBack {
        /// None of a file that was never served.
        row: Option<Mark>,
        floor: Mark,
    },
    /// A newer release wrote the file: it had a migration that this one does
    /// not know.
    UnknownMigration {
        domain: String,
        name: String,
    },
    /// The file had another migration by this name than this release has.
    ChangedMigration {
        domain: String,
        name: String,
    },
    /// The disk has no room for what the opening has to write, which this
    /// much free would be.
    Full {
        needs_bytes: u64,
    },
    /// A statement, a table or a migration of a domain is not what a home
    /// may have, and why. It is the release's fault, whatever the home.
    Refused {
        statement: &'static str,
        why: String,
    },
    Failed(StoreError),
}

/// Which of the writer's queues a transaction waits in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Lane {
    /// Shutdown, a declared restore, and whatever only takes authority away, with
    /// the few bytes that keep it from being asked for again:
    /// before the others, and done though the disk is nearly full
    /// (`ReserveState::Depleted`). The lease's renewal waits for none of it.
    Control,
    /// What gives room back and takes no authority away. It waits among
    /// everything else, and is done though the reserve is depleted for as long as
    /// what is kept of it for the first lane is untouched (`Marks::kept`): what is
    /// deleted may free nothing before later.
    Room,
    /// Everything else. It is refused while the reserve is depleted.
    Normal,
    /// Decision records, but for those of what only takes authority away.
    /// They are refused while the reserve is depleted, and only so many wait:
    /// whoever has one that is not taken says what becomes of it.
    Audit,
}

/// What waits in one queue of a home's.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Waits {
    pub jobs: usize,
    /// How long the first of them has waited.
    pub longest: Duration,
}

/// Whether the disk has room for the home to take on more than it gives up.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReserveState {
    Ok,
    /// Only reads, what takes authority away, and what gives room back.
    Depleted,
}

/// One opening of one file among all this process ever made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpeningId(u64);

impl OpeningId {
    pub(crate) fn next() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        Self(MADE.fetch_add(1, Ordering::Relaxed))
    }
}

/// Work for whoever has a connection. It answers whoever asked by itself.
pub(crate) type Job = Box<dyn FnOnce(&Engine) + Send>;
/// Work that waits for the disk and has no connection.
pub(crate) type Handling = Box<dyn FnOnce() + Send>;

/// Who runs a home's transactions.
pub(crate) enum Workers {
    /// Threads that each have a connection: the one that writes, and those
    /// that read. Those that handle blobs have none, and ask the others. Those
    /// that send them do that too, where the home is kept in object storage as
    /// well: they wait for the network, and hold up nobody who only reads.
    Threads {
        writer: Arc<Queue<Job>>,
        reading: Arc<Queue<Job>>,
        handling: Arc<Queue<Handling>>,
        sending: Option<Arc<Queue<Handling>>>,
    },
    /// Whoever asks, as they ask, on the one connection there is. What a
    /// test sees of such a home does not hang on how threads are scheduled.
    #[cfg(feature = "testkit")]
    Asker(Mutex<Option<Box<Whole>>>),
}

/// A home that is of one connection, while it is open.
#[cfg(feature = "testkit")]
pub(crate) struct Whole {
    pub(crate) engine: Engine,
    /// Whoever waits for the home to close hears of it as this goes.
    pub(crate) _closing: watch::Sender<()>,
}

impl Workers {
    pub(crate) fn ask(
        &self,
        slot: impl Into<Slot>,
        reads: bool,
        job: Job,
    ) -> Result<(), StoreError> {
        match self {
            Self::Threads {
                writer, reading, ..
            } => {
                let queue = if reads { reading } else { writer };
                queue.push(slot, job).map_err(|why| match why {
                    Refused::Full => StoreError::Unavailable,
                    Refused::Closed => StoreError::NotOwner,
                })
            }
            #[cfg(feature = "testkit")]
            Self::Asker(held) => {
                let held = held.lock().unwrap_or_else(PoisonError::into_inner);
                job(&held.as_ref().ok_or(StoreError::NotOwner)?.engine);
                Ok(())
            }
        }
    }

    /// The same for a thread that waits for the answer.
    pub(crate) fn ask_now<T: Send + 'static>(
        &self,
        slot: impl Into<Slot>,
        reads: bool,
        work: impl FnOnce(&Engine) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        let (to, answer) = mpsc::channel();
        let job = move |engine: &Engine| drop(to.send(work(engine)));
        self.ask(slot, reads, Box::new(job))?;
        answer.recv().unwrap_or(Err(StoreError::NotOwner))
    }

    /// Changes the home's folder, if the home is this opening's still, and
    /// says whether it did.
    pub(crate) fn fenced(&self, change: Change) -> bool {
        let fenced = |engine: &Engine| engine.fenced(change);
        self.ask_now(Lane::Control, false, fenced).is_ok()
    }

    /// `sends` is whether it stores what object storage is to have as well.
    fn handle(&self, sends: bool, job: Handling) -> Result<(), StoreError> {
        match self {
            Self::Threads {
                handling, sending, ..
            } => {
                let queue = sending.as_ref().filter(|_| sends).unwrap_or(handling);
                let pushed = queue.push(Lane::Normal, job);
                pushed.map_err(|_| StoreError::NotOwner)
            }
            #[cfg(feature = "testkit")]
            Self::Asker(_) => {
                job();
                Ok(())
            }
        }
    }

    /// Takes no more. What was asked for is still done.
    pub(crate) fn close(&self) {
        match self {
            Self::Threads {
                writer,
                handling,
                sending,
                ..
            } => {
                writer.close();
                handling.close();
                if let Some(sending) = sending {
                    sending.close();
                }
            }
            #[cfg(feature = "testkit")]
            Self::Asker(held) => {
                held.lock().unwrap_or_else(PoisonError::into_inner).take();
            }
        }
    }
}

/// The home's file, held by this process.
#[derive(Clone)]
pub struct Store(pub(crate) Arc<Inner>);

pub(crate) struct Inner {
    pub(crate) home: HomeId,
    pub(crate) opening: OpeningId,
    pub(crate) claim: Claim,
    pub(crate) machine: Arc<dyn Machine>,
    pub(crate) plans: Arc<Plans>,
    pub(crate) heads: Arc<Heads>,
    pub(crate) depot: Arc<Depot>,
    pub(crate) reserve: Arc<Reserve>,
    /// The claim of a home that is kept in object storage as well.
    pub(crate) replica: Option<Arc<Shared>>,
    pub(crate) workers: Arc<Workers>,
    pub(crate) alarms: Alarms,
    /// Ends once every connection is closed.
    pub(crate) closed: watch::Receiver<()>,
    #[cfg(feature = "testkit")]
    pub(crate) runs_over: crate::testkit::RunsOver,
}

/// Nobody can ask for more.
impl Drop for Inner {
    fn drop(&mut self) {
        self.workers.close();
    }
}

/// The machine this process runs on.
struct ThisMachine {
    boot_id: String,
}

impl ThisMachine {
    fn new() -> Result<Self, OpenError> {
        let boot_id = std::fs::read_to_string("/proc/sys/kernel/random/boot_id")
            .map_err(|_| OpenError::Failed(StoreError::Unavailable))?;
        Ok(Self {
            boot_id: boot_id.trim().to_owned(),
        })
    }
}

impl Machine for ThisMachine {
    fn wall(&self) -> WallTime {
        let since = SystemTime::now().duration_since(UNIX_EPOCH);
        let since = since.unwrap_or_default().as_millis();
        WallTime(u64::try_from(since).unwrap_or(u64::MAX))
    }

    fn boot_ms(&self) -> u64 {
        let now = clock_gettime(ClockId::Boottime);
        let (seconds, nanos) = (now.tv_sec.unsigned_abs(), now.tv_nsec.unsigned_abs());
        seconds * 1_000 + nanos / 1_000_000
    }

    fn boot_id(&self) -> &str {
        &self.boot_id
    }

    fn free(&self, folder: &Path) -> std::io::Result<u64> {
        let disk = rustix::fs::statvfs(folder)?;
        Ok(disk.f_bavail.saturating_mul(disk.f_frsize))
    }
}

fn random(_: Option<Generation>) -> [u8; 10] {
    let mut bytes = [0; 10];
    rustix::rand::getrandom(&mut bytes, rustix::rand::GetRandomFlags::empty())
        .expect("the kernel gives ten bytes once it has started");
    bytes
}

impl Store {
    /// Opens `home` in `folder`, made there if there is none. `floor` is how
    /// far the home is known to have come by whoever is told of it outside its
    /// file, and a file that is behind it in either number and declares no
    /// restore is refused before anything is written. `domains` are in layer order.
    /// `replica` is how the home reaches the object storage it is kept in as
    /// well, if it is: it is claimed there first, and a home that ever was
    /// opens in no other way.
    pub async fn open(
        folder: &Path,
        home: HomeId,
        floor: Option<Mark>,
        domains: &'static [DomainSpec],
        replica: Option<&Replica>,
    ) -> Result<Opening, OpenError> {
        let terms = Terms {
            replica: replica.cloned(),
            ..Self::terms(home, floor, domains)?
        };
        Self::open_by(folder.to_owned(), terms).await
    }

    /// What a home on this machine is opened by, to be served.
    pub(crate) fn terms<'d>(
        home: HomeId,
        floor: Option<Mark>,
        domains: &'d [DomainSpec],
    ) -> Result<Terms<'d>, OpenError> {
        Ok(Terms {
            home,
            floor,
            domains,
            machine: Arc::new(ThisMachine::new()?),
            budget: Some(BUDGET),
            random,
            marks: Marks::HOME,
            serves: true,
            replica: None,
            pace: Pace::HOME,
        })
    }

    /// Opens a home by `terms`, for whoever may come back to it long after it
    /// is open. One that was lost meanwhile is not given out, and is closed
    /// whole before that is said.
    pub(crate) async fn open_by(
        folder: PathBuf,
        terms: Terms<'static>,
    ) -> Result<Opening, OpenError> {
        let (to, opened) = oneshot::channel();
        // Its thread waits for the disk, and nobody else's does.
        #[expect(
            clippy::disallowed_methods,
            reason = "Arca's own thread: it ends once the folder is open or refused, and whoever opens waits for that"
        )]
        std::thread::spawn(move || {
            let opened = open::folder(&folder, &terms);
            let _ = to.send(opened.map_err(Into::into));
        });
        let ended = Err(OpenError::Failed(StoreError::Internal));
        let opening = opened.await.unwrap_or(ended)?;
        if opening.lease.in_time().is_ok() {
            return Ok(opening);
        }
        let Opening { store, lease, .. } = opening;
        drop(store);
        let _ = lease.release().await;
        Err(OpenError::Late)
    }

    pub(crate) fn new(inner: Inner) -> Self {
        Self(Arc::new(inner))
    }

    /// Runs `f` as one transaction of the writer. It commits when `f`
    /// answers `Ok`, even if nobody waits for it any more.
    ///
    /// Each statement of `f` has a quarter of a second from when it begins.
    /// One that still runs then is stopped, and `f` is undone and answers
    /// `Timeout`, whatever it says itself. `f` has two seconds for all it
    /// does: at its end within those it is what it says, however long its
    /// statements took together, since undoing what is done gains nothing.
    /// After them it begins no statement, and is undone. The home's log
    /// says each that took longer than a quarter of a second.
    ///
    /// Between two statements nothing can stop it, and the writer does
    /// nothing else until it returns. So `f` works on its rows and waits
    /// for nothing: no file, no lock, no other task.
    pub async fn write<T, E, F>(&self, lane: Lane, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        #[cfg(feature = "testkit")]
        let f = {
            let runs_over = self.0.runs_over.clone();
            move |tx: &WriteTx<'_>| f(tx).and_then(|done| Ok(runs_over.passes(done)?))
        };
        self.ask(lane, false, move |engine| engine.asked(lane, None, f))
            .await
    }

    /// `write` for one whose statements need longer, and how long. It has
    /// no longer than two seconds: a renewal of the lease may wait behind it.
    pub async fn write_within<T, E, F>(&self, lane: Lane, budget: Duration, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        let budget = Some(budget.min(LONGEST));
        self.ask(lane, false, move |engine| engine.asked(lane, budget, f))
            .await
    }

    /// Runs `f` on one snapshot. It is stopped at a statement as `write`'s
    /// is, once it took as long.
    pub async fn read<T, E, F>(&self, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&ReadTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        #[cfg(feature = "testkit")]
        let f = {
            let runs_over = self.0.runs_over.clone();
            move |tx: &ReadTx<'_>| f(tx).and_then(|done| Ok(runs_over.passes(done)?))
        };
        self.ask(Lane::Normal, true, move |engine| engine.look(f))
            .await
    }

    /// Has `work` done by whoever has a connection, in one piece. One that
    /// nobody answers was asked of a home that is closed.
    pub(crate) async fn ask<T, E>(
        &self,
        slot: impl Into<Slot>,
        reads: bool,
        work: impl FnOnce(&Engine) -> Result<T, E> + Send + 'static,
    ) -> Result<T, E>
    where
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        let (to, answer) = oneshot::channel();
        let job = move |engine: &Engine| {
            // Whoever asked may have stopped waiting.
            let _ = to.send(work(engine));
        };
        self.0.workers.ask(slot, reads, Box::new(job))?;
        answer.await.unwrap_or(Err(StoreError::NotOwner.into()))
    }

    /// `ask` for a thread of Arca's own, which waits for the answer.
    pub(crate) fn ask_now<T: Send + 'static>(
        &self,
        reads: bool,
        work: impl FnOnce(&Engine) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        self.0.workers.ask_now(Lane::Normal, reads, work)
    }

    /// Has `work` done by a thread that may wait for the disk. It is done
    /// though nobody waits for it any more.
    pub(crate) async fn handle<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Self) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        let (to, answer) = oneshot::channel();
        let store = self.clone();
        let job = move || drop(to.send(work(&store)));
        self.0.workers.handle(false, Box::new(job))?;
        answer.await.unwrap_or(Err(StoreError::Internal))
    }

    /// The same for what stores bytes, which may wait for object storage.
    pub(crate) async fn send<T: Send + 'static>(
        &self,
        work: impl FnOnce(&Self) -> Result<T, StoreError> + Send + 'static,
    ) -> Result<T, StoreError> {
        let (to, answer) = oneshot::channel();
        let store = self.clone();
        let job = move || drop(to.send(work(&store)));
        self.0.workers.handle(true, Box::new(job))?;
        answer.await.unwrap_or(Err(StoreError::Internal))
    }

    /// Answers after `wait`, whatever the writer is at.
    pub(crate) async fn later(&self, wait: Duration) {
        self.0.alarms.after(wait).await;
    }

    /// Answers once every connection of the home is closed.
    pub(crate) async fn closed(&self) {
        // An error is that whoever had them is gone, which is what ends it.
        let mut closed = self.0.closed.clone();
        while closed.changed().await.is_ok() {}
    }

    pub fn blobs(&self, quota: Arc<dyn Quota>) -> Blobs {
        Blobs {
            store: self.clone(),
            quota,
        }
    }

    /// Deletes the bytes that nobody holds: those let go of, those staged
    /// and never published, and those a crash left. It says how many blobs
    /// they were. `cyfrd` calls it once the home is open and now and then
    /// after. It goes a little at a time and lets others past, and it is
    /// done while the disk is nearly full as well: it is what frees it.
    pub async fn collect(&self) -> Result<u64, StoreError> {
        self.handle(holding::collect).await
    }

    /// What waits to be done just now, by the name of each queue there is.
    pub fn waits(&self) -> Vec<(&'static str, Waits)> {
        match &*self.0.workers {
            Workers::Threads {
                writer,
                reading,
                handling,
                ..
            } => vec![
                ("lease", writer.waits(Slot::Lease)),
                ("ships", writer.waits(Slot::Ships)),
                ("control", writer.waits(Lane::Control)),
                ("normal", writer.waits(Lane::Normal)),
                ("audit", writer.waits(Lane::Audit)),
                ("reads", reading.waits(Lane::Normal)),
                ("blobs", handling.waits(Lane::Normal)),
            ],
            // Whoever asks does it.
            #[cfg(feature = "testkit")]
            Workers::Asker(_) => Vec::new(),
        }
    }

    pub(crate) fn depot(&self) -> &Arc<Depot> {
        &self.0.depot
    }

    pub(crate) fn opening(&self) -> OpeningId {
        self.0.opening
    }

    /// Rises each time what `head` counts does. A reader that missed some
    /// reads again from its own place.
    /// One that is of a scope alone is watched by `watch`.
    pub fn signal(&self, head: Head) -> watch::Receiver<u64> {
        self.0.heads.everywhere(head)
    }

    /// Watches heads, within scopes (`Head::within`) or everywhere, none before
    /// it is told which.
    pub fn watch(&self) -> Watch {
        Watch::new(&self.0.heads)
    }

    pub fn home(&self) -> HomeId {
        self.0.home
    }

    /// The time, as a transaction opened now has it.
    pub fn now(&self) -> WallTime {
        self.0.machine.wall()
    }

    /// Which opening this is.
    pub fn activation(&self) -> Activation {
        self.0.claim.activation
    }

    /// Which opening that serves the home this is, counting from the first.
    /// One that has it aside is none, and says the last there was, or the
    /// first that there will be.
    pub fn generation(&self) -> Generation {
        self.0.claim.generation.unwrap_or(Generation::FIRST)
    }

    /// How far the home has come, by what is committed: what whoever keeps it
    /// outside the file is to be told.
    pub async fn mark(&self) -> Result<Mark, StoreError> {
        let generation = self.generation();
        let read = move |engine: &Engine| engine.look(|_| engine.authority_rev());
        let authority_rev = self.ask(Lane::Normal, true, read).await?;
        Ok(Mark {
            generation,
            authority_rev,
        })
    }

    /// What the home has to do in the object storage that it is kept in as well,
    /// if it is.
    pub fn upkeep(&self) -> Option<Upkeep> {
        self.0.replica.as_ref().map(|replica| replica.upkeep())
    }

    /// The claim and last copy of a home kept in object storage.
    pub fn copy_status(&self) -> Option<CopyStatus> {
        self.0.replica.as_ref().map(|replica| replica.copy_status())
    }

    /// Whether the disk has room, from memory. It is looked at every few
    /// seconds, and nothing is written of what is found.
    pub fn reserve(&self) -> ReserveState {
        self.0.reserve.state()
    }

    /// Whether the home takes what is written in `lane` now, by the same rule each
    /// transaction there is held to.
    pub fn takes(&self, lane: Lane) -> bool {
        self.0.reserve.takes(lane)
    }

    /// How much of the disk has to be free for a home that found it full to
    /// take on more again.
    pub fn room(&self) -> u64 {
        self.0.reserve.marks.clear()
    }
}

/// Why the home is an opening's no more.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LeaseLost {
    /// Another opening has the home's file.
    Taken,
    /// Nobody asked for the lease to be renewed until its time was over: this
    /// process did nothing for as long as `held`, or the machine slept.
    StoodStill { held: Duration },
    /// It was asked for in time, and the file was not written in time. `held`
    /// is how long that is since it last was, and `why` is what the last try
    /// failed with, or none where none was answered.
    Unrenewed {
        held: Duration,
        why: Option<StoreError>,
    },
    /// This opening gave the home up: a statement panicked, and once more
    /// soon after.
    GaveUp,
    /// It was to let the home go, and could not write that.
    Unreleased { why: StoreError },
    /// Another node has the home: its claim is not as this opening wrote it.
    Claimed,
    /// Object storage did not have what was committed in time, or this
    /// opening's claim.
    Unshipped,
}

/// Renews the home's lease until it is lost or let go.
pub struct LeaseKeeper {
    pub(crate) store: Store,
    /// When this opening takes the home for lost, by the machine's clock:
    /// a second before the lease runs out.
    pub(crate) until: u64,
    /// Whether this opening gave the home up by itself.
    pub(crate) gave_up: Arc<AtomicBool>,
}

impl LeaseKeeper {
    /// Renews once. `cyfrd` calls it every few seconds and ends the process
    /// when it fails.
    ///
    /// It fails once the home is another's, and once the time has come to
    /// take it for lost, though the writer be busy still or the disk full.
    /// It never renews after that: neither goes back.
    pub async fn renew(&mut self) -> Result<(), LeaseLost> {
        // Read before the row is written, so that the time it takes to write it
        // is time already spent.
        let (mut asked, mut why) = (self.in_time()?, None);
        loop {
            let renew = move |engine: &Engine| engine.renew(asked);
            let mut renewing = pin!(self.store.ask(Slot::Lease, false, renew));
            let renewed = loop {
                // An alarm does not count while the machine sleeps, so the
                // clock is read again and again.
                match within(renewing.as_mut(), self.tick()).await {
                    Some(renewed) => break renewed,
                    None => self.is_awaited(why.as_ref())?,
                };
            };
            match renewed {
                Ok(until) => {
                    self.until = until;
                    // Whoever asked may come back to it long after.
                    return self.in_time().map(drop);
                }
                Err(StoreError::NotOwner) => {
                    return Err(self.why(self.is_awaited(why.as_ref())));
                }
                Err(failed) => why = Some(failed),
            }
            self.tick().await;
            asked = self.is_awaited(why.as_ref())?;
        }
    }

    /// The time, while a renewal that was asked for in time still would be
    /// one. `why` is what the last try failed with.
    fn is_awaited(&self, why: Option<&StoreError>) -> Result<u64, LeaseLost> {
        self.in_time().map_err(|lost| match lost {
            LeaseLost::StoodStill { held } => LeaseLost::Unrenewed {
                held,
                why: why.cloned(),
            },
            lost => lost,
        })
    }

    /// Waits a while, and not past the time to take the home for lost.
    async fn tick(&self) {
        let left = self.until.saturating_sub(self.store.0.machine.boot_ms());
        let wait = TICK.min(Duration::from_millis(left));
        self.store.later(wait).await;
    }

    /// The time, while the home is still taken for this opening's.
    pub(crate) fn in_time(&self) -> Result<u64, LeaseLost> {
        let now = self.store.0.machine.boot_ms();
        if let Some(replica) = &self.store.0.replica {
            replica.holds()?;
        }
        if now < self.until {
            Ok(now)
        } else {
            // Since the lease was last asked for, and got.
            let since = self.until.saturating_sub(LEASE_MS - MARGIN_MS);
            Err(LeaseLost::StoodStill {
                held: Duration::from_millis(now - since),
            })
        }
    }

    /// Why the store takes the home for this opening's no more, which is or is
    /// not `in_time` still.
    fn why(&self, in_time: Result<u64, LeaseLost>) -> LeaseLost {
        if self.gave_up.load(Ordering::SeqCst) {
            LeaseLost::GaveUp
        } else {
            in_time.err().unwrap_or(LeaseLost::Taken)
        }
    }

    /// Lets the home go: the next opening need not wait. It answers once
    /// every file is closed.
    ///
    /// Where the home is kept in object storage as well, that has all that was
    /// committed by then, and says that the home is closed. It fails where that
    /// cannot be had: what is left is in the home's folder, and the next
    /// opening of this node sends it.
    pub async fn release(self) -> Result<(), LeaseLost> {
        let asked = self.in_time();
        let release = self.store.ask(Lane::Control, false, Engine::release);
        let mut released = release.await.map_err(|failed| match failed {
            StoreError::NotOwner => self.why(asked.and_then(|_| self.is_awaited(None))),
            why => LeaseLost::Unreleased { why },
        });
        if let Some(replica) = &self.store.0.replica
            && released.is_ok()
        {
            released = replica.closes().await;
        }
        self.store.0.workers.close();
        self.store.closed().await;
        released
    }
}
