// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's one file: opening it, holding it, and running transactions on
//! it.

use std::path::Path;
use std::pin::pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
#[cfg(feature = "testkit")]
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use prima::{Activation, Generation, HomeId, RestoreId};
use rustix::time::{ClockId, clock_gettime};
use serde::{Deserialize, Serialize};
use tokio::sync::{oneshot, watch};

use crate::blob::{Blobs, Quota};
use crate::domain::DomainSpec;
use crate::engine::{Engine, Heads, Times};
use crate::error::StoreError;
use crate::event::Head;
use crate::lease::Claim;
use crate::open::{self, Terms};
use crate::queue::{Queue, Refused};
use crate::tx::{ReadTx, WriteTx};
use crate::wait::{Alarms, within};
use crate::witness::SecurityCap;

/// How long a transaction may run. A renewal of the lease waits for one at
/// most, and has many times as long.
const BUDGET: Duration = Duration::from_millis(250);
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
    /// The folder is another home's. Nothing was written.
    AnotherHome,
    /// The file is older than one already served. Nothing was written.
    RolledBack {
        row: Generation,
        floor: Generation,
    },
    /// A newer release wrote the file, or one of its migrations changed.
    UnknownMigration {
        domain: String,
        name: String,
    },
    /// A migration is due and the disk has no room for it.
    Full,
    /// A statement or table of a domain is not what this release allows.
    Refused {
        statement: &'static str,
    },
    Failed(StoreError),
}

/// Which of the writer's queues a transaction waits in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Lane {
    /// The lease, revocations and shutdown: always first.
    Control,
    Normal,
    /// Decision records.
    Audit,
}

/// Whether the home may take on more than it gives up.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReserveState {
    Ok,
    /// Only reads, and what takes authority away.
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

/// Who runs a home's transactions.
pub(crate) enum Workers {
    /// Threads that each have a connection: the one that writes, and those
    /// that read.
    Threads {
        writer: Arc<Queue<Job>>,
        reading: Arc<Queue<Job>>,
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
    fn ask(&self, lane: Lane, reads: bool, job: Job) -> Result<(), StoreError> {
        match self {
            Self::Threads { writer, reading } => {
                let queue = if reads { reading } else { writer };
                queue.push(lane, job).map_err(|why| match why {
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

    /// Takes no more. What was asked for is still done.
    fn close(&self) {
        match self {
            Self::Threads { writer, .. } => writer.close(),
            #[cfg(feature = "testkit")]
            Self::Asker(held) => {
                held.lock().unwrap_or_else(PoisonError::into_inner).take();
            }
        }
    }
}

/// The home's file, held by this process.
#[derive(Clone)]
pub struct Store(Arc<Inner>);

pub(crate) struct Inner {
    pub(crate) home: HomeId,
    pub(crate) claim: Claim,
    pub(crate) times: Arc<dyn Times>,
    pub(crate) heads: Arc<Heads>,
    pub(crate) workers: Workers,
    pub(crate) alarms: Alarms,
    /// Ends once every connection is closed.
    pub(crate) closed: watch::Receiver<()>,
}

/// Nobody can ask for more.
impl Drop for Inner {
    fn drop(&mut self) {
        self.workers.close();
    }
}

/// The machine this process runs on.
struct Machine {
    boot_id: String,
}

impl Machine {
    fn new() -> Result<Self, OpenError> {
        let boot_id = std::fs::read_to_string("/proc/sys/kernel/random/boot_id")
            .map_err(|_| OpenError::Failed(StoreError::Unavailable))?;
        Ok(Self {
            boot_id: boot_id.trim().to_owned(),
        })
    }
}

impl Times for Machine {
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
}

fn random() -> [u8; 10] {
    let mut bytes = [0; 10];
    rustix::rand::getrandom(&mut bytes, rustix::rand::GetRandomFlags::empty())
        .expect("the kernel gives ten bytes once it has started");
    bytes
}

impl Store {
    /// Opens `home` in `folder`, made there if there is none. `floor` is the
    /// highest generation known
    /// to have been served, and a file below it that declares no restore is
    /// refused before anything is written. `domains` are in layer order.
    pub async fn open(
        folder: &Path,
        home: HomeId,
        floor: Option<Generation>,
        domains: &'static [DomainSpec],
    ) -> Result<Opening, OpenError> {
        let terms = Terms {
            home,
            floor,
            domains,
            times: Arc::new(Machine::new()?),
            budget: Some(BUDGET),
            random,
        };
        let folder = folder.to_owned();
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
        opened.await.unwrap_or(ended)
    }

    pub(crate) fn new(inner: Inner) -> Self {
        Self(Arc::new(inner))
    }

    /// Runs `f` as one transaction of the writer. It commits when `f`
    /// answers `Ok`, even if nobody waits for it any more.
    ///
    /// `f` has a quarter of a second. One that takes longer is undone and
    /// answers `Timeout`, whatever it says itself. It is stopped at a
    /// statement: between two, nothing can stop it, and the writer does
    /// nothing else until it returns. So `f` works on its rows and waits
    /// for nothing: no file, no lock, no other task.
    pub async fn write<T, E, F>(&self, lane: Lane, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        self.ask(lane, false, move |engine| engine.transact(f))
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
        self.ask(Lane::Normal, true, move |engine| engine.look(f))
            .await
    }

    /// Has `work` done by whoever has a connection, in one piece. One that
    /// nobody answers was asked of a home that is closed.
    pub(crate) async fn ask<T, E>(
        &self,
        lane: Lane,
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
        self.0.workers.ask(lane, reads, Box::new(job))?;
        answer.await.unwrap_or(Err(StoreError::NotOwner.into()))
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
        Blobs { quota }
    }

    /// Rises each time what `head` counts does. A reader that missed some
    /// reads again from its own place.
    pub fn signal(&self, head: Head) -> watch::Receiver<u64> {
        self.0.heads.of(head).subscribe()
    }

    pub fn home(&self) -> HomeId {
        self.0.home
    }

    /// The time, as a transaction opened now has it.
    pub fn now(&self) -> WallTime {
        self.0.times.wall()
    }

    /// Which opening this is.
    pub fn activation(&self) -> Activation {
        self.0.claim.activation
    }

    pub fn generation(&self) -> Generation {
        self.0.claim.generation
    }

    /// Whether the disk has room, from memory.
    pub fn reserve(&self) -> ReserveState {
        ReserveState::Ok
    }
}

/// Another opening holds the home, or this one could not renew in time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LeaseLost;

/// Renews the home's lease until it is lost or let go.
pub struct LeaseKeeper {
    pub(crate) store: Store,
    /// When this opening takes the home for lost, by the machine's clock:
    /// a second before the lease runs out.
    pub(crate) until: u64,
}

impl LeaseKeeper {
    /// Renews once. `cyfrd` calls it every few seconds and ends the process
    /// when it fails.
    ///
    /// It fails once the home is another's, and once the time has come to
    /// take it for lost, though the writer be busy still or the disk full.
    /// It never renews after that: neither goes back.
    pub async fn renew(&mut self) -> Result<(), LeaseLost> {
        loop {
            // Read before the row is written, so that the time it takes to
            // write it is time already spent.
            let asked = self.in_time()?;
            let renew = move |engine: &Engine| engine.renew(asked);
            let mut renewing = pin!(self.store.ask(Lane::Control, false, renew));
            let renewed = loop {
                // An alarm does not count while the machine sleeps, so the
                // clock is read again and again.
                match within(renewing.as_mut(), self.tick()).await {
                    Some(renewed) => break renewed,
                    None => self.in_time()?,
                };
            };
            match renewed {
                Ok(until) => {
                    self.until = until;
                    // Whoever asked may come back to it long after.
                    return self.in_time().map(drop);
                }
                Err(StoreError::NotOwner) => return Err(LeaseLost),
                Err(_) => self.tick().await,
            }
        }
    }

    /// Waits a while, and not past the time to take the home for lost.
    async fn tick(&self) {
        let left = self.until.saturating_sub(self.store.0.times.boot_ms());
        let wait = TICK.min(Duration::from_millis(left));
        self.store.later(wait).await;
    }

    /// The time, while the home is still taken for this opening's.
    fn in_time(&self) -> Result<u64, LeaseLost> {
        let now = self.store.0.times.boot_ms();
        if now < self.until {
            Ok(now)
        } else {
            Err(LeaseLost)
        }
    }

    /// Lets the home go: the next opening need not wait. It answers once
    /// every file is closed.
    pub async fn release(self) -> Result<(), LeaseLost> {
        let release = self.store.ask(Lane::Control, false, Engine::release);
        let released = release.await;
        self.store.0.workers.close();
        self.store.closed().await;
        released.map_err(|_| LeaseLost)
    }
}
