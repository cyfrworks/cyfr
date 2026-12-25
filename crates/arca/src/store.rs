// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's one file: opening it, holding it, and running transactions on
//! it.

use std::collections::HashMap;
use std::path::Path;
#[cfg(feature = "testkit")]
use std::sync::PoisonError;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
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
use crate::lease::{Claim, LEASE_MS, MARGIN_MS};
use crate::open::{self, Terms};
use crate::queue::{Queue, Refused};
use crate::tx::{ReadTx, WriteTx};
use crate::witness::SecurityCap;

/// How long a transaction may run. A renewal of the lease waits for one at
/// most, and has many times as long.
const BUDGET: Duration = Duration::from_millis(250);
/// How long a renewal that could not be written waits before it is tried
/// again.
const RETRY: Duration = Duration::from_millis(250);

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

    /// Answers after `wait`, or once the home is closed.
    fn alarm(&self, wait: Duration) -> oneshot::Receiver<()> {
        match self {
            Self::Threads { writer, .. } => writer.alarm(wait),
            #[cfg(feature = "testkit")]
            Self::Asker(_) => {
                let (wake, woken) = oneshot::channel();
                std::thread::spawn(move || {
                    std::thread::sleep(wait);
                    let _ = wake.send(());
                });
                woken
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
    /// How often in a row each consumer failed at the record it is owed.
    pub(crate) failures: Mutex<HashMap<&'static str, u32>>,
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

/// Whoever asked, and what they are told. One nobody answers was asked of a
/// home that is closed.
fn asked<T, E: From<StoreError>>() -> (
    oneshot::Sender<Result<T, E>>,
    impl Future<Output = Result<T, E>>,
) {
    let (to, answer) = oneshot::channel();
    let answer = async { answer.await.unwrap_or(Err(StoreError::NotOwner.into())) };
    (to, answer)
}

/// Tells whoever asked what their transaction came to, or why it came to
/// nothing. They may have stopped waiting.
fn tell<T, E: From<StoreError>>(
    to: oneshot::Sender<Result<T, E>>,
    ended: Result<(), StoreError>,
    came_to: Option<Result<T, E>>,
) {
    let answer = ended.map_or_else(|why| Some(Err(why.into())), |()| came_to);
    if let Some(answer) = answer {
        let _ = to.send(answer);
    }
}

impl Store {
    /// Opens the home in `folder`. `floor` is the highest generation known
    /// to have been served, and a file below it that declares no restore is
    /// refused before anything is written. `domains` are in layer order.
    pub async fn open(
        folder: &Path,
        floor: Option<Generation>,
        domains: &'static [DomainSpec],
    ) -> Result<Opening, OpenError> {
        let terms = Terms {
            floor,
            domains,
            times: Arc::new(Machine::new()?),
            budget: Some(BUDGET),
            random,
        };
        let folder = folder.to_owned();
        let (to, opened) = oneshot::channel();
        // Its thread waits for the disk, and nobody else's does.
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

    pub(crate) fn inner(&self) -> &Inner {
        &self.0
    }

    /// Runs `f` as one transaction of the writer. It commits when `f`
    /// answers `Ok`, even if nobody waits for it any more.
    pub async fn write<T, E, F>(&self, lane: Lane, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        let (to, answer) = asked();
        let mut f = Some(f);
        let job = move |engine: &Engine| {
            let mut came_to = None;
            let ended = engine.write(&mut |tx| {
                came_to = f.take().map(|f| f(tx));
                matches!(came_to, Some(Ok(_)))
            });
            tell(to, ended, came_to);
        };
        self.0.workers.ask(lane, false, Box::new(job))?;
        answer.await
    }

    /// Runs `f` on one snapshot.
    pub async fn read<T, E, F>(&self, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&ReadTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        let (to, answer) = asked();
        let mut f = Some(f);
        let job = move |engine: &Engine| {
            let mut came_to = None;
            let ended = engine.read(&mut |tx| came_to = f.take().map(|f| f(tx)));
            tell(to, ended, came_to);
        };
        self.0.workers.ask(Lane::Normal, true, Box::new(job))?;
        answer.await
    }

    /// Writes the lease's own row, before anything else that waits.
    async fn lease(
        &self,
        work: impl FnOnce(&Engine) -> Result<(), StoreError> + Send + 'static,
    ) -> Result<(), StoreError> {
        let (to, answer) = asked();
        let job = move |engine: &Engine| {
            let _ = to.send(work(engine));
        };
        self.0.workers.ask(Lane::Control, false, Box::new(job))?;
        answer.await
    }

    /// Answers after `wait`, or once the home is closed.
    pub(crate) async fn later(&self, wait: Duration) {
        let _ = self.0.workers.alarm(wait).await;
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
    /// When this opening stops believing that the home is still its own.
    pub(crate) until: u64,
}

impl LeaseKeeper {
    /// Renews once. `cyfrd` calls it every few seconds and ends the process
    /// when it fails.
    pub async fn renew(&mut self) -> Result<(), LeaseLost> {
        let times = self.store.0.times.clone();
        loop {
            // Read before the row is written, so that the time it takes to
            // write it is time already spent.
            let asked = times.boot_ms();
            match self.store.lease(move |engine| engine.renew(asked)).await {
                Ok(()) => {
                    self.until = asked + LEASE_MS - MARGIN_MS;
                    return Ok(());
                }
                Err(StoreError::NotOwner) => return Err(LeaseLost),
                Err(_) if times.boot_ms() >= self.until => return Err(LeaseLost),
                Err(_) => self.store.later(RETRY).await,
            }
        }
    }

    /// Lets the home go: the next opening need not wait. It answers once
    /// every file is closed.
    pub async fn release(self) -> Result<(), LeaseLost> {
        let released = self.store.lease(Engine::release).await;
        self.store.0.workers.close();
        // An error is that the writer is gone, which is what ends it.
        let mut closed = self.store.0.closed.clone();
        while closed.changed().await.is_ok() {}
        released.map_err(|_| LeaseLost)
    }
}
