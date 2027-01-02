// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A connection that belongs to an opening. Every transaction of it begins
//! by reading that the opening still holds the home.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeSet, HashMap};
use std::fs::File;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, Instant};

use prima::{Activation, Generation, HomeId, Mark, PersonId, RestoreId, ScopeId, Seq};
use rusqlite::types::ValueRef;
use rusqlite::{ffi, params};
use tokio::sync::watch;

use crate::blob::Depot;
use crate::db::{Db, defect, failed};
use crate::disk::Lock;
use crate::domain::{Statement, TableScope};
use crate::error::StoreError;
use crate::event::{Head, OutboxRecord, RECORDS_KEPT};
use crate::guard::{Mode, Reach};
use crate::lease::{Claim, Here, Lease};
use crate::log::Log;
use crate::parked::LOG_KEPT;
use crate::plan::{Plan, Plans, Purge};
use crate::points::Point;
use crate::replica::{Read, Shared, Tail};
use crate::reserve::Reserve;
use crate::schema::{ARCA, RELEASE, number};
use crate::store::{Lane, LeaseLost, OpeningId, WallTime};
use crate::tx::{Changed, Params, Purged, ReadTx, Row, Value, WriteTx};

/// What an opening asks of the machine it runs on.
pub(crate) trait Machine: Send + Sync {
    fn wall(&self) -> WallTime;
    /// Milliseconds since the machine started, asleep or not.
    fn boot_ms(&self) -> u64;
    /// Which start of the machine it is.
    fn boot_id(&self) -> &str;
    /// How much of the disk `folder` is on is free to its user.
    fn free(&self, folder: &Path) -> std::io::Result<u64>;
}

/// The counters whoever reads on watches.
#[derive(Default)]
pub(crate) struct Heads(Mutex<Watched>);

#[derive(Default)]
struct Watched {
    everywhere: HashMap<Head, watch::Sender<u64>>,
    /// Who watches a head, within one scope or without, for as long as anybody
    /// does.
    watched: HashMap<Head, BTreeSet<u64>>,
    /// The counter of each of those, which rises with any head they watch.
    watchers: HashMap<u64, watch::Sender<u64>>,
    /// The last of them.
    last: u64,
}

impl Heads {
    fn held(&self) -> MutexGuard<'_, Watched> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn everywhere(&self, head: Head) -> watch::Receiver<u64> {
        let mut held = self.held();
        let sender = held.everywhere.entry(head);
        sender.or_insert_with(|| watch::Sender::new(0)).subscribe()
    }

    /// Tells whoever watches `head`.
    fn rises(&self, head: Head) {
        let mut held = self.held();
        if !head.is_scoped() {
            let sender = held.everywhere.entry(head);
            let sender = sender.or_insert_with(|| watch::Sender::new(0));
            sender.send_modify(|count| *count += 1);
        }
        let watching = held.watched.get(&head).into_iter().flatten();
        for sender in watching.filter_map(|watcher| held.watchers.get(watcher)) {
            sender.send_modify(|count| *count += 1);
        }
    }
}

/// Watches any number of heads, each within one scope or everywhere, by one
/// counter: what it costs to wait does not grow with them. It lets go of them
/// as it goes.
pub struct Watch {
    watcher: u64,
    of: BTreeSet<Head>,
    rose: watch::Receiver<u64>,
    /// None is left once the store is closed, and nothing rises any more.
    heads: Weak<Heads>,
}

impl Watch {
    pub(crate) fn new(heads: &Arc<Heads>) -> Self {
        let mut held = heads.held();
        held.last += 1;
        let (watcher, sender) = (held.last, watch::Sender::new(0));
        let rose = sender.subscribe();
        held.watchers.insert(watcher, sender);
        Self {
            watcher,
            of: BTreeSet::new(),
            rose,
            heads: Arc::downgrade(heads),
        }
    }

    /// Watches `heads` from now on, and no other. What rose of one that is
    /// watched still is heard.
    pub fn of(&mut self, heads: impl IntoIterator<Item = Head>) {
        let now: BTreeSet<Head> = heads.into_iter().collect();
        if let Some(all) = self.heads.upgrade() {
            let mut held = all.held();
            for head in now.difference(&self.of) {
                held.watched.entry(*head).or_default().insert(self.watcher);
            }
            for head in self.of.difference(&now) {
                held.lets_go(*head, self.watcher);
            }
        }
        self.of = now;
    }

    /// Waits until one of them has risen since this was asked last. False once
    /// the store is closed.
    pub async fn rises(&mut self) -> bool {
        self.rose.changed().await.is_ok()
    }

    /// Whether one has, and is not heard of yet. Asking hears of it, and of
    /// none that rises meanwhile without saying so: both are one look.
    pub fn has_risen(&mut self) -> bool {
        self.rose.borrow_and_update().has_changed()
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        let Some(all) = self.heads.upgrade() else {
            return;
        };
        let mut held = all.held();
        held.watchers.remove(&self.watcher);
        for head in &self.of {
            held.lets_go(*head, self.watcher);
        }
    }
}

impl Watched {
    fn lets_go(&mut self, head: Head, watcher: u64) {
        if let Some(watching) = self.watched.get_mut(&head) {
            watching.remove(&watcher);
            if watching.is_empty() {
                self.watched.remove(&head);
            }
        }
    }
}

/// How long after a panic another at the same statement ends the opening.
const PANIC_MS: u64 = 60_000;

/// How long the journal grows before it is folded into the file.
const LONG_JOURNAL: u64 = 4 * 1024 * 1024;

/// How often the writer looks for records to delete, by what it is asked for
/// meanwhile: whoever keeps the lease does so more often.
const PRUNE_MS: u64 = 60_000;

/// How many records one transaction deletes.
pub(crate) const PRUNED: usize = 256;

/// The folder a home is in, as its writer has it.
pub(crate) struct Folder {
    /// It is held from the transaction that took the home on, and let go of
    /// with the last connection.
    pub(crate) _lock: Lock,
    pub(crate) journal: PathBuf,
    /// The home's file, where it is copied while the home is at work. It is
    /// closed after the last connection: what SQLite locks of it goes with the
    /// first handle of this process that is.
    pub(crate) file: Option<Arc<File>>,
}

impl Folder {
    fn journal_is_long(&self) -> bool {
        let journal = self.journal.metadata();
        journal.is_ok_and(|journal| journal.len() >= LONG_JOURNAL)
    }
}

/// Whose rows a transaction is at.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Place {
    Athanor(ScopeId),
    Shared(ScopeId, PersonId),
    /// The home's own, of one domain.
    Home,
    Security,
}

impl Place {
    pub(crate) fn scope(self) -> Option<ScopeId> {
        match self {
            Self::Athanor(scope) | Self::Shared(scope, _) => Some(scope),
            Self::Home | Self::Security => None,
        }
    }

    /// Whether a statement of this reach is run here. One domain's own rows
    /// of the home are beside whichever others it is at.
    pub(crate) fn admits(self, reach: Reach) -> bool {
        let own = match self {
            Self::Athanor(scope) | Self::Shared(scope, _) => Reach::by(scope),
            Self::Home => Reach::default(),
            Self::Security => Reach::of(TableScope::Security),
        };
        own.and(Reach::of(TableScope::Home)).covers(reach)
    }
}

pub(crate) struct Engine {
    pub(crate) db: Db,
    pub(crate) plans: Arc<Plans>,
    pub(crate) opening: OpeningId,
    pub(crate) claim: Claim,
    pub(crate) machine: Arc<dyn Machine>,
    pub(crate) heads: Arc<Heads>,
    /// What this opening knows of the bytes it stores.
    pub(crate) depot: Arc<Depot>,
    pub(crate) reserve: Arc<Reserve>,
    /// How long a transaction may run.
    pub(crate) budget: Option<Duration>,
    /// Where it says a line of the home's log.
    pub(crate) log: Log,
    /// How much longer each statement takes, on a test's slow machine.
    #[cfg(feature = "testkit")]
    pub(crate) slow: Cell<Duration>,
    /// The writer's alone, unless its rows are of this process.
    pub(crate) folder: Option<Folder>,
    /// The claim of a home that is kept in object storage as well.
    pub(crate) replica: Option<Arc<Shared>>,
    /// How far its journal was read, which the writer alone does.
    pub(crate) tail: Option<RefCell<Tail>>,
    /// How often in a row each consumer failed at the record it is owed.
    pub(crate) failures: RefCell<HashMap<&'static str, u32>>,
    /// Whether it committed since it was last asked about its journal, and
    /// whether a fold of that is already waiting its turn.
    pub(crate) wrote: Cell<bool>,
    pub(crate) folding: Cell<bool>,
    /// When since the machine started it next deletes what records nobody is
    /// owed.
    pub(crate) prunes_at: Cell<u64>,
    /// Why the transaction that is open can come to nothing any more.
    pub(crate) broken: RefCell<Option<StoreError>>,
    /// When the lease that the open transaction began under is taken for
    /// lost, since the machine started.
    pub(crate) until: Cell<u64>,
    /// That lease's fence, as the transaction that is open read it.
    pub(crate) fence: Cell<u64>,
    /// Changes before this transaction, plus its temporary quota bookkeeping.
    pub(crate) had_changed: Cell<u64>,
    /// Whether this opening holds the home for nobody any more, on every
    /// connection it has.
    pub(crate) ended: Arc<AtomicBool>,
    /// How many commits took authority away by what was known outside the file
    /// as it was opened. None of one that has the home aside, and counts none.
    pub(crate) reduced_before: Option<u64>,
    pub(crate) faults: Faults,
}

/// A part of the open transaction, as it began.
pub(crate) struct Part {
    /// How many rows were changed before it.
    changed: u64,
}

/// A statement by its domain and its name. Two domains may each have one of a
/// name.
type At = (&'static str, &'static str);

/// What this connection's transactions panicked at.
#[derive(Default)]
pub(crate) struct Faults {
    /// The statement that is run or was run last, in the one that is open.
    at: Cell<At>,
    /// Whether that one panicked.
    now: Cell<bool>,
    /// When since the machine started one last did at each statement.
    last: RefCell<HashMap<At, u64>>,
}

/// What came of a transaction that did all it was to, and was not stopped or
/// lost. Of any other it is why not.
const WRITTEN: &str = "written";
const REFUSED: &str = "undone, as it answered";
const ANSWERED: &str = "answered";

/// What the home's log says of a transaction that took longer than the time
/// it had: what it was, how long it took of that time, the last statement of
/// its own that it began, and what `came` of it. Each is the code's own name
/// or a duration, and none is of a row.
fn took_longer(
    what: &str,
    (domain, statement): At,
    times: (Duration, Duration),
    came: &str,
) -> String {
    let (took, budget) = (times.0.as_millis(), times.1.as_millis());
    let at = match statement {
        "" => "before its first statement".to_owned(),
        _ => format!("at {domain}{statement}"),
    };
    format!("arca: {what} took {took} ms of {budget} ms, {at}: {came}")
}

/// Whether `line` is what `took_longer` says of one that was only slow.
#[cfg(feature = "testkit")]
pub(crate) fn is_only_slow(line: &str) -> bool {
    let what = ["arca: a write (", "arca: a read took "];
    let came = [WRITTEN, REFUSED, ANSWERED];
    let took = line.split_once(" took ").map(|(_, took)| took);
    let took = took.and_then(|took| took.split_once(" ms, "));
    what.iter().any(|what| line.starts_with(what))
        && took.is_some_and(|(times, rest)| {
            let times = times.split_once(" ms of ");
            let is_number = |it: &str| it.parse::<u128>().is_ok();
            times.is_some_and(|(took, budget)| is_number(took) && is_number(budget))
                && rest
                    .split_once(": ")
                    .is_some_and(|(_, it)| came.contains(&it))
        })
}

pub(crate) fn here(machine: &dyn Machine, locked: bool) -> Here {
    Here {
        boot_id: machine.boot_id().to_owned(),
        boot_ms: machine.boot_ms(),
        wall_ms: machine.wall().0,
        locked,
    }
}

/// What was read back of a row, which every release writes so that it can
/// be.
pub(crate) fn read_back<T, E>(read: Result<T, E>) -> rusqlite::Result<T> {
    let corrupt = ffi::Error::new(ffi::SQLITE_CORRUPT);
    read.map_err(|_| rusqlite::Error::SqliteFailure(corrupt, None))
}

pub(crate) fn unsigned(row: &rusqlite::Row<'_>, at: usize) -> rusqlite::Result<u64> {
    read_back(u64::try_from(row.get::<_, i64>(at)?))
}

/// The lease to write, if it has an end. One without is refused as a number
/// is that SQLite cannot keep.
pub(crate) fn ending(lease: Option<Lease>) -> rusqlite::Result<Lease> {
    lease.ok_or_else(|| {
        let why = "the clock shows a time after which a lease has no end";
        rusqlite::Error::ToSqlConversionFailure(why.into())
    })
}

pub(crate) fn read_lease(db: &Db) -> rusqlite::Result<Option<Lease>> {
    db.row(
        "SELECT activation, generation, fence, boot_id, expires_boot_ms, expires_wall_ms \
         FROM leases WHERE id = 1",
        [],
        |row| {
            let holder: Option<String> = row.get(0)?;
            let holder = holder.map(|text| Activation::parse(&text)).transpose();
            Ok(Lease {
                holder: read_back(holder)?,
                // 0 of a home that nobody served.
                generation: Generation::new(unsigned(row, 1)?),
                fence: unsigned(row, 2)?,
                boot_id: row.get(3)?,
                expires_boot_ms: unsigned(row, 4)?,
                expires_wall_ms: unsigned(row, 5)?,
            })
        },
    )
}

pub(crate) fn write_lease(db: &Db, lease: &Lease) -> rusqlite::Result<()> {
    db.run(
        "INSERT INTO leases (id, activation, generation, fence, boot_id, \
         expires_boot_ms, expires_wall_ms, release) VALUES (1, ?, ?, ?, ?, ?, ?, ?) \
         ON CONFLICT (id) DO UPDATE SET activation = excluded.activation, \
         generation = excluded.generation, fence = excluded.fence, \
         boot_id = excluded.boot_id, expires_boot_ms = excluded.expires_boot_ms, \
         expires_wall_ms = excluded.expires_wall_ms, release = excluded.release",
        params![
            lease.holder.map(|holder| holder.to_string()),
            number(lease.generation.map_or(0, Generation::get))?,
            number(lease.fence)?,
            lease.boot_id,
            number(lease.expires_boot_ms)?,
            number(lease.expires_wall_ms)?,
            RELEASE,
        ],
    )?;
    Ok(())
}

pub(crate) fn read_home(db: &Db) -> rusqlite::Result<Option<HomeId>> {
    db.row("SELECT home_id FROM server_meta WHERE id = 1", [], |row| {
        read_back(HomeId::parse(&row.get::<_, String>(0)?))
    })
}

/// Has the connection go by the time alone again, however the write ends.
struct Looks<'e>(&'e Engine);

impl Drop for Looks<'_> {
    fn drop(&mut self) {
        self.0.db.looks(None);
    }
}

impl Engine {
    /// Runs `f` for a domain that asked for it in `lane`. It has `budget`,
    /// if it said how much it needs.
    ///
    /// One panic undoes its transaction. A second at the same statement so
    /// soon is no accident, whatever panicked in between, and what leads to it
    /// leads to a third: the opening holds the home for nobody from then on,
    /// to write or to read, and its keeper is told so at the next renewal.
    pub(crate) fn asked<T, E: From<StoreError>>(
        &self,
        lane: Lane,
        budget: Option<Duration>,
        f: impl for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E>,
    ) -> Result<T, E> {
        self.faults.now.set(false);
        let came_to = self.transact_in(Point::Write, lane, budget, f);
        if self.faults.now.take() {
            let now = self.machine.boot_ms();
            let mut last = self.faults.last.borrow_mut();
            last.retain(|_, when| now - *when < PANIC_MS);
            if last.insert(self.faults.at.get(), now).is_some() {
                self.ended.store(true, Ordering::SeqCst);
            }
        }
        came_to
    }

    /// Runs `f` as one transaction of Arca's own, or of a consumer. It stays
    /// if `f` answers `Ok` in time.
    pub(crate) fn transact<T, E: From<StoreError>>(
        &self,
        at: Point,
        lane: Lane,
        f: impl for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E>,
    ) -> Result<T, E> {
        self.transact_in(at, lane, None, f)
    }

    fn transact_in<T, E: From<StoreError>>(
        &self,
        at: Point,
        lane: Lane,
        budget: Option<Duration>,
        f: impl for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E>,
    ) -> Result<T, E> {
        let budget = budget.or(self.budget);
        let (mut f, mut came_to) = (Some(f), None);
        self.write((at, lane), budget, &mut |tx| {
            came_to = f.take().map(|f| f(tx));
            matches!(came_to, Some(Ok(_)))
        })?;
        came_to.unwrap_or_else(|| Err(StoreError::Internal.into()))
    }

    /// Runs `f` on one snapshot.
    pub(crate) fn look<T, E: From<StoreError>>(
        &self,
        f: impl for<'x> FnOnce(&ReadTx<'x>) -> Result<T, E>,
    ) -> Result<T, E> {
        let (mut f, mut came_to) = (Some(f), None);
        self.read(&mut |tx| came_to = f.take().map(|f| f(tx)))?;
        came_to.unwrap_or_else(|| Err(StoreError::Internal.into()))
    }

    /// Runs `work` as one transaction, which stays if it answers so.
    fn write(
        &self,
        (at, lane): (Point, Lane),
        budget: Option<Duration>,
        work: &mut dyn FnMut(&WriteTx<'_>) -> bool,
    ) -> Result<(), StoreError> {
        self.takes(lane)?;
        let _looks = self.looks(lane);
        self.begin("BEGIN IMMEDIATE")?;
        let tx = WriteTx::begin(self, lane);
        let worked = || {
            let keep = work(&tx);
            let own = Cell::new(self.faults.at.get());
            // The disk may have filled up since it began.
            let settled = || {
                tx.ends()?;
                own.set(self.faults.at.get());
                self.settled(&tx.claimed())?;
                self.takes(lane)
            };
            if keep && let Err(why) = settled() {
                self.broken.replace(Some(why));
            }
            // One that took longer than it had is told by the last statement
            // of its own, and not by what the writer did after it.
            self.faults.at.set(own.get());
            // What it did between two statements took time as well. One that
            // is at its end within the longest time a transaction may take is
            // what it says: nothing is gained by undoing what is done, and
            // the lease has room for that long.
            if self.db.late() {
                self.broken.replace(Some(StoreError::Timeout));
            }
            keep
        };
        let began = Instant::now();
        let kept = self.guarded(budget, worked);
        let last = self.faults.at.get();
        let kept = kept.and_then(|keep| {
            if keep {
                self.commit(at)?;
            }
            Ok(keep)
        });
        // One that was stopped since the disk filled up is told that.
        let kept = kept.map_err(|why| match lane {
            Lane::Room if why == StoreError::Timeout => {
                // What it left in the journal is room again once that is folded.
                self.wrote.set(true);
                self.takes(lane).err().unwrap_or(why)
            }
            _ => why,
        });
        self.rollback();
        // With its commit: one that a slow disk held is said as well.
        self.tells((began.elapsed(), budget), last, || {
            let came = match &kept {
                Ok(true) => WRITTEN.to_owned(),
                Ok(false) => REFUSED.to_owned(),
                Err(why) => format!("undone, {why}"),
            };
            (format!("a write ({at:?}, {lane:?})"), came)
        });
        if kept? {
            let (told, raised) = tx.owed();
            for tell in told {
                let _ = catch_unwind(AssertUnwindSafe(tell));
            }
            for head in raised {
                self.heads.rises(head);
            }
        }
        Ok(())
    }

    /// Has what is written in `lane` be held to the room there is at every step of
    /// it, where that is less than all: what is kept for taking authority away is
    /// held through the whole of a write, however much it turns out to be.
    fn looks(&self, lane: Lane) -> Option<Looks<'_>> {
        (lane == Lane::Room).then(|| {
            let reserve = self.reserve.clone();
            self.db.looks(Some(Arc::new(move || !reserve.takes(lane))));
            Looks(self)
        })
    }

    /// Runs `change` while no other opening can take the home, if it is this
    /// one's. It is of the folder and not of the rows.
    pub(crate) fn fenced(
        &self,
        change: impl FnOnce() -> std::io::Result<()>,
    ) -> Result<(), StoreError> {
        self.begin("BEGIN IMMEDIATE")?;
        let changed = change();
        self.rollback();
        changed.map_err(|_| StoreError::Unavailable)
    }

    /// Runs `work` on one snapshot.
    fn read(&self, work: &mut dyn FnMut(&ReadTx<'_>)) -> Result<(), StoreError> {
        self.begin("BEGIN DEFERRED")?;
        let began = Instant::now();
        let read = self.guarded(self.budget, || work(&ReadTx::begin(self)));
        self.rollback();
        self.tells((began.elapsed(), self.budget), self.faults.at.get(), || {
            let came = match &read {
                Ok(()) => ANSWERED.to_owned(),
                Err(why) => format!("not answered, {why}"),
            };
            ("a read".to_owned(), came)
        });
        read
    }

    /// Says in the home's log what came of a transaction that took longer
    /// than a statement has, its commit or its undoing included, once that
    /// is so. The line goes through a thread of the log's own (`Log`), so
    /// nothing that becomes of it holds up the writer or changes an answer.
    fn tells(
        &self,
        (took, budget): (Duration, Option<Duration>),
        last: At,
        came: impl FnOnce() -> (String, String),
    ) {
        if let Some(budget) = budget.filter(|budget| took > *budget) {
            let (what, came) = came();
            let line = took_longer(&what, last, (took, budget), &came);
            self.log.says(line);
        }
    }

    /// Runs what a domain wrote, for as long as a transaction may. One that
    /// panicked or was stopped comes to nothing, whatever it says.
    fn guarded<T>(
        &self,
        budget: Option<Duration>,
        work: impl FnOnce() -> T,
    ) -> Result<T, StoreError> {
        self.db.limit(budget);
        self.faults.at.set(At::default());
        // What a panic left half done is rolled back, and nothing it had is
        // used after it.
        let done = catch_unwind(AssertUnwindSafe(work));
        self.db.limit(None);
        self.faults.now.set(done.is_err());
        // Whatever it comes to is not this opening's to say any more.
        self.owns()?;
        match (done, self.broken.take()) {
            (Err(_), _) => Err(StoreError::Internal),
            (Ok(_), Some(why)) => Err(why),
            (Ok(done), None) => Ok(done),
        }
    }

    /// Opens a transaction in which the home is this opening's. What it
    /// reads next is of the same moment, and for one that writes no other
    /// can take the home before it ends.
    fn begin(&self, how: &str) -> Result<(), StoreError> {
        self.broken.take();
        self.rollback();
        self.had_changed.set(self.db.changed());
        if let Err(why) = self.db.run(how, []) {
            // Whoever keeps it from beginning may be the one that has the home
            // now. Its rows say so, and are read whoever writes.
            let lost = self.db.run("BEGIN DEFERRED", []).is_ok() && self.is_lost();
            self.rollback();
            return Err(if lost {
                StoreError::NotOwner
            } else {
                failed("begin", &why)
            });
        }
        let held = read_lease(&self.db).map(|lease| {
            let lease = lease.filter(|lease| lease.is_of(self.claim));
            self.fence
                .set(lease.as_ref().map_or(0, |lease| lease.fence));
            self.until.set(lease.map_or(0, |lease| lease.until()));
            self.owns().is_ok()
        });
        let refused = match held {
            Ok(true) => return Ok(()),
            Ok(false) => StoreError::NotOwner,
            Err(why) => failed("leases", &why),
        };
        self.rollback();
        Err(refused)
    }

    /// Whether the rows say that the home is this opening's no more, or its
    /// time is up. What cannot be read says neither.
    fn is_lost(&self) -> bool {
        let ended = self.ended.load(Ordering::SeqCst);
        ended
            || read_lease(&self.db).is_ok_and(|lease| {
                let now = self.machine.boot_ms();
                !lease.is_some_and(|lease| lease.held_by(self.claim, now))
            })
    }

    /// Fails once the time has come to take the home for lost, by the lease
    /// that the open transaction began under. Nobody else can take it before
    /// that ends, and what ends later than that is not kept all the same.
    ///
    /// Where the home is kept in object storage as well another node can take
    /// it, whatever the lease in this file says: so the claim there is asked
    /// too, and whether all that is committed gets there in time.
    fn owns(&self) -> Result<(), StoreError> {
        let ended = self.ended.load(Ordering::SeqCst);
        let claimed = self.replica.as_ref().map_or(Ok(()), |it| it.holds());
        if ended || claimed.is_err() || self.machine.boot_ms() >= self.until.get() {
            Err(StoreError::NotOwner)
        } else {
            Ok(())
        }
    }

    /// Whether the open transaction changed any row.
    pub(crate) fn has_changed(&self) -> bool {
        self.db.changed() != self.had_changed.get()
    }

    fn commit(&self, at: Point) -> Result<(), StoreError> {
        self.owns()?;
        if self.replica.is_some() && self.has_changed() {
            // So that of two files of the home each says which has more of it,
            // whatever was committed in between.
            let raises = "UPDATE leases SET fence = fence + 1 WHERE id = 1";
            let raised = self.db.run(raises, []);
            raised.map_err(|why| failed("leases", &why))?;
        }
        self.clear_byte_totals()?;
        self.keep(at)
    }

    fn keep(&self, at: Point) -> Result<(), StoreError> {
        if let Some(replica) = &self.replica {
            // From before it is made, so that it has no more time than that.
            let counts = !matches!(at, Point::Lease);
            replica.commits(self.machine.boot_ms(), counts);
        }
        let committed = self.db.commit(at);
        self.wrote.set(true);
        committed.map_err(|why| failed("commit", &why))
    }

    /// Undoes what is open, if anything still is: a commit that worked ended
    /// it, and so does SQLite by itself after some failures.
    fn rollback(&self) {
        // Where this fails, the next transaction does not begin.
        if self.db.in_transaction() {
            let _ = self.db.run("ROLLBACK", []);
        }
    }

    /// Fails once nothing more can come of the transaction that is open: a
    /// statement of it was stopped, or it is not at its end by the longest
    /// time one may take, and begins no statement after that.
    fn going(&self) -> Result<(), StoreError> {
        if self.db.late() {
            self.broken.replace(Some(StoreError::Timeout));
        }
        self.broken.borrow().clone().map_or(Ok(()), Err)
    }

    /// `why` the statement failed. Once SQLite has ended the transaction,
    /// what follows would run in none, so nothing does.
    fn broke(&self, statement: &'static str, why: &rusqlite::Error) -> StoreError {
        let why = failed(statement, why);
        if why == StoreError::Timeout || !self.db.in_transaction() {
            self.broken.replace(Some(why.clone()));
        }
        why
    }

    /// Begins a part of the open transaction.
    pub(crate) fn part(&self) -> Result<Part, StoreError> {
        self.apart("SAVEPOINT apart")?;
        Ok(Part {
            changed: self.db.changed() - self.had_changed.get(),
        })
    }

    /// Has what was done since the last part began be the transaction's own.
    pub(crate) fn keeps(&self) -> Result<(), StoreError> {
        self.apart("RELEASE apart")
    }

    /// Undoes all that was done since `part` began.
    pub(crate) fn undoes(&self, part: &Part) -> Result<(), StoreError> {
        // What broke it was too many bytes of rows that are undone here.
        let quota = |why: &mut StoreError| *why == StoreError::StorageQuota;
        self.broken.borrow_mut().take_if(quota);
        self.apart("ROLLBACK TO apart")?;
        self.apart("RELEASE apart")?;
        self.had_changed.set(self.db.changed() - part.changed);
        Ok(())
    }

    /// Where a part cannot be begun or ended nothing of the transaction is good
    /// any more. It is no statement that a panic is counted at.
    fn apart(&self, how: &'static str) -> Result<(), StoreError> {
        self.going()?;
        let done = self.db.batch(how).map_err(|why| self.broke("apart", &why));
        done.inspect_err(|why| {
            self.broken.replace(Some(why.clone()));
        })
    }

    /// One of Arca's own statements, inside a transaction.
    pub(crate) fn own<T>(
        &self,
        statement: &'static str,
        run: impl FnOnce(&Db) -> rusqlite::Result<T>,
    ) -> Result<T, StoreError> {
        self.going()?;
        self.faults.at.set((ARCA, statement));
        #[cfg(feature = "testkit")]
        std::thread::sleep(self.slow.get());
        run(&self.db).map_err(|why| self.broke(statement, &why))
    }

    /// Runs `statement` of `domain` at `place`, and hands `each` every row.
    /// It says how many rows it changed.
    pub(crate) fn declared(
        &self,
        domain: &'static str,
        statement: &Statement,
        place: Place,
        params: &dyn Params,
        each: &mut dyn FnMut(&Row<'_>) -> Result<(), StoreError>,
    ) -> Result<Changed, StoreError> {
        let Some(plan) = self.plans.of(domain, statement) else {
            return Err(defect(
                statement.name,
                "this home was opened without its domain",
            ));
        };
        // A statement that is not begun is none that it came to.
        self.going()?;
        self.faults.at.set((domain, plan.statement.name));
        self.run(plan, place, params, each)
    }

    pub(crate) fn run(
        &self,
        plan: &Plan,
        place: Place,
        params: &dyn Params,
        each: &mut dyn FnMut(&Row<'_>) -> Result<(), StoreError>,
    ) -> Result<Changed, StoreError> {
        let name = plan.statement.name;
        self.going()?;
        if !place.admits(plan.reach) {
            let why = format!("it reaches {:?} and is run at {place:?}", plan.reach);
            return Err(defect(name, &why));
        }
        let bound = bind(plan, place, params)?;
        let scope = place.scope().map(|scope| scope.to_string());
        let mut stopped = None;
        #[cfg(feature = "testkit")]
        std::thread::sleep(self.slow.get());
        let ran = self.db.under(plan.mode.clone(), scope.as_deref(), |conn| {
            let mut prepared = conn.prepare_cached(&plan.sql)?;
            for (at, value) in (1..).zip(&bound) {
                prepared.raw_bind_parameter(at, value)?;
            }
            if plan.columns.is_empty() {
                return prepared.raw_execute();
            }
            let mut rows = prepared.raw_query();
            while let Some(row) = rows.next()? {
                let mut columns = Vec::with_capacity(plan.columns.len());
                for (at, column) in plan.columns.iter().enumerate() {
                    let value = value(row.get_ref(at)?);
                    let Some(value) = value else {
                        stopped = Some(defect(name, &format!("{column} is no value")));
                        return Ok(0);
                    };
                    columns.push((column.as_str(), value));
                }
                if let Err(why) = each(&Row::of(&columns)) {
                    stopped = Some(why);
                    return Ok(0);
                }
            }
            Ok(0)
        });
        match (ran, stopped) {
            (Err(why), _) => Err(self.broke(name, &why)),
            (Ok(_), Some(why)) => Err(why),
            (Ok(changed), None) => Ok(Changed(changed as u64)),
        }
    }

    pub(crate) fn emit(
        &self,
        scope: Option<ScopeId>,
        record: &OutboxRecord,
        now: WallTime,
    ) -> Result<Seq, StoreError> {
        let kind = record.kind.name();
        if !self.plans.emits.contains(&kind) {
            return Err(defect(kind, "no domain of this home emits it"));
        }
        self.own("outbox", |db| {
            db.run(
                "INSERT INTO outbox (scope_id, kind, source_id, source_revision, payload, at) \
                 VALUES (?, ?, ?, ?, ?, ?)",
                params![
                    scope.map(|scope| scope.to_string()),
                    kind,
                    record.source_id,
                    number(record.source_revision.0)?,
                    record.payload.to_string(),
                    number(now.0)?,
                ],
            )?;
            Ok(Seq(db.last_rowid().unsigned_abs()))
        })
    }

    /// The place of the last record there was, kept still or not. The table
    /// itself says so of none that is gone: SQLite keeps it beside.
    pub(crate) fn last_record(&self) -> Result<Seq, StoreError> {
        let last = self.own("outbox", |db| {
            let sql = "SELECT seq FROM sqlite_sequence WHERE name = 'outbox'";
            db.row(sql, [], |row| unsigned(row, 0))
        })?;
        Ok(Seq(last.unwrap_or(0)))
    }

    /// Whether it is time to delete records again, and nobody was told so yet.
    /// A home that is gone with its process keeps them all.
    pub(crate) fn owes_a_prune(&self) -> bool {
        let now = self.machine.boot_ms();
        let owes = self.folder.is_some() && now >= self.prunes_at.get();
        if owes {
            self.prunes_at.set(now + PRUNE_MS);
        }
        owes
    }

    /// Deletes some of the records that nobody is owed any more. It goes on
    /// behind whatever was asked for meanwhile, and what is not deleted now is
    /// the next time.
    pub(crate) fn prune(&self) {
        let pruned = self.transact(Point::Prune, Lane::Normal, |tx| self.prune_some(tx.now()));
        if pruned == Ok(PRUNED) {
            self.prunes_at.set(0);
        }
    }

    /// Deletes up to `PRUNED` records that every consumer of their kind has
    /// passed, that nobody has parked and that are older than `RECORDS_KEPT`,
    /// and says how many. One of a kind that nobody hears is owed to nobody.
    /// What was written down of records that were given up on goes with
    /// them, once it is older than `LOG_KEPT`.
    pub(crate) fn prune_some(&self, now: WallTime) -> Result<usize, StoreError> {
        let kept = u64::try_from(LOG_KEPT.as_millis()).unwrap_or(u64::MAX);
        if let Some(before) = now.0.checked_sub(kept) {
            self.own("outbox_log", |db| {
                db.run(
                    &self.plans.prune.log,
                    params![number(before)?, PRUNED as i64],
                )
            })?;
        }
        let kept = u64::try_from(RECORDS_KEPT.as_millis()).unwrap_or(u64::MAX);
        let Some(before) = now.0.checked_sub(kept) else {
            return Ok(0);
        };
        let prune = &self.plans.prune;
        let kinds = self.own("outbox", |db| {
            db.rows(&prune.kinds, [], |row| row.get::<_, String>(0))
        })?;
        let mut pruned = 0;
        for kind in kinds {
            let mut passed = i64::MAX;
            for owed in self.plans.hearing(&kind) {
                let place = self.own(owed.spec.cursors, |db| {
                    db.row(&owed.place, [owed.spec.name], |row| row.get(0))
                })?;
                passed = passed.min(place.unwrap_or(0));
            }
            pruned += self.own("outbox", |db| {
                let most = (PRUNED - pruned) as i64;
                db.run(&prune.sql, params![kind, passed, number(before)?, most])
            })?;
        }
        Ok(pruned)
    }

    /// Deletes up to `limit` of the rows `scope` has in `domain`'s tables,
    /// and lets go of the blobs that nothing refers to without them. It fails
    /// where some are left that cannot go first, as each refers to another of
    /// them: they are not gone, and no later round deletes them.
    pub(crate) fn purge(
        &self,
        domain: &'static str,
        scope: ScopeId,
        limit: u32,
    ) -> Result<Purged, StoreError> {
        let Some(purges) = self.plans.purge(domain) else {
            return Err(defect(domain, "this home was opened without it"));
        };
        let theirs = purges
            .iter()
            .filter(|purge| Reach::by(scope).covers(Reach::of(purge.table.scope)));
        let whose = scope.to_string();
        let mut left = i64::from(limit);
        for purge in theirs {
            // A row others of its table refer to goes in a later round.
            loop {
                if left == 0 {
                    return Ok(Purged::More);
                }
                self.going()?;
                self.faults.at.set((domain, purge.table.name));
                let mode = Mode::Change(domain);
                let gone = self.db.under(mode, Some(&whose), |conn| {
                    conn.prepare_cached(&purge.sql)?.execute([left])
                });
                let gone = gone.map_err(|why| self.broke(purge.table.name, &why))?;
                if gone == 0 {
                    break self.gone(domain, purge, &whose)?;
                }
                left -= i64::try_from(gone).unwrap_or(left);
            }
        }
        if self.unrefer(scope, left)? == left {
            return Ok(Purged::More);
        }
        Ok(Purged::Done)
    }

    /// Fails if the scope `whose` has a row left in the table of `purge`.
    fn gone(&self, domain: &'static str, purge: &Purge, whose: &str) -> Result<(), StoreError> {
        let left = self.db.under(Mode::Change(domain), Some(whose), |conn| {
            let mut left = conn.prepare_cached(&purge.left)?;
            left.query_row([], |row| row.get::<_, bool>(0))
        });
        match left {
            Ok(false) => Ok(()),
            Ok(true) => Err(defect(
                purge.table.name,
                "rows of it that refer to each other in a ring are left",
            )),
            Err(why) => Err(self.broke(purge.table.name, &why)),
        }
    }

    /// Counts one more commit that takes authority away, past every one there
    /// was: also past those a file that was put back does not have. It answers
    /// how far the home comes with it.
    ///
    /// One that has the home aside counts none, as it raises no generation: a
    /// number that rose there could hide that the file is old. Whoever serves
    /// the home next tells of it as it finds it.
    pub(crate) fn reduces(&self) -> Result<Option<Mark>, StoreError> {
        let Some((known, generation)) = self.reduced_before.zip(self.claim.generation) else {
            return Ok(None);
        };
        self.own("server_meta", |db| {
            let raises = "UPDATE server_meta SET authority_rev = max(authority_rev, ?) + 1 \
                          WHERE id = 1";
            db.run(raises, [number(known)?])
        })?;
        let authority_rev = self.authority_rev()?;
        Ok(Some(Mark {
            generation,
            authority_rev,
        }))
    }

    /// How many commits took authority away, as the transaction that is open
    /// has it.
    pub(crate) fn authority_rev(&self) -> Result<u64, StoreError> {
        let read = self.own("server_meta", |db| {
            let counts = "SELECT authority_rev FROM server_meta WHERE id = 1";
            db.row(counts, [], |row| unsigned(row, 0))
        })?;
        read.ok_or(StoreError::Corrupt {
            statement: "server_meta",
        })
    }

    /// Takes the restore `id` for done.
    pub(crate) fn restored(&self, id: RestoreId) -> Result<(), StoreError> {
        let done = self.own("server_meta", |db| {
            db.run(
                "UPDATE server_meta SET restore_marker = NULL, last_restore_id = ?1 \
                 WHERE id = 1 AND restore_marker = ?1",
                [id.to_string()],
            )
        })?;
        if done == 1 {
            Ok(())
        } else {
            Err(defect(
                "server_meta",
                "the home does not declare this restore",
            ))
        }
    }

    /// Holds the home from `asked` on, if it is still this opening's, and
    /// says until when.
    pub(crate) fn renew(&self, asked: u64) -> Result<u64, StoreError> {
        self.lease(|lease, here| {
            let here = Here {
                boot_ms: asked,
                ..here
            };
            lease.renewed(&here)
        })
    }

    /// Lets the home go. Whoever opens it next need not wait, and whoever
    /// still reads here reads what is another's by then.
    pub(crate) fn release(&self) -> Result<(), StoreError> {
        self.lease(|lease, _| lease.released()).map(drop)
    }

    /// Whether the journal grew long by what was just written, and nobody
    /// was told so yet.
    pub(crate) fn owes_a_fold(&self) -> bool {
        let long = |folder: &Folder| folder.journal_is_long();
        self.wrote.take()
            && !self.folding.get()
            && self.folder.as_ref().is_some_and(long)
            && !self.folding.replace(true)
    }

    /// Folds the journal into the file, while the home is this opening's:
    /// whoever has it next has the journal too. This is the one place that
    /// does, and what does not fold now does after a later write.
    ///
    /// Where the home is kept in object storage as well, that waits until all
    /// of the journal is acknowledged there: the file alone has nothing that
    /// is not, and SQLite begins the journal anew only where all of it was
    /// read. Whoever sends it has this be tried again then.
    pub(crate) fn fold(&self) {
        self.folding.set(false);
        if let (Some(replica), Some(tail)) = (&self.replica, &self.tail) {
            // The journal is asked too, and not only who counts its commits.
            let committed = self.db.committed();
            let may = replica.standing.is_whole() && tail.borrow_mut().folds(committed) == Ok(true);
            if !may {
                return replica.asks_for_a_fold();
            }
        }
        if self.begin("BEGIN DEFERRED").is_ok() {
            self.rollback();
            let folded = self.db.fold();
            if let Some(replica) = &self.replica
                && folded.is_ok()
            {
                replica.folded();
            }
        }
    }

    /// What was committed since this was last asked, for whoever sends it. The
    /// writer reads it, between two transactions, so nothing is committed and
    /// nothing folded meanwhile.
    pub(crate) fn changes(&self) -> Result<Read, StoreError> {
        let (Some(replica), Some(tail)) = (&self.replica, &self.tail) else {
            return Err(StoreError::Internal);
        };
        let lease = read_lease(&self.db).map_err(|why| failed("leases", &why))?;
        let lease = lease.ok_or(StoreError::Internal)?;
        let Ok(changes) = tail.borrow_mut().read(self.db.committed()) else {
            // What is missing is missing for good, and is never sent as if it
            // were not. The next opening begins from what is there.
            replica.standing.loses(LeaseLost::Unshipped);
            return Err(StoreError::NotOwner);
        };
        replica.standing.reads();
        Ok(Read {
            changes,
            generation: lease.generation.ok_or(StoreError::Internal)?,
            fence: lease.fence,
        })
    }

    /// Writes the lease as `next` has it, and says until when it is held.
    fn lease(&self, next: impl FnOnce(&Lease, Here) -> Option<Lease>) -> Result<u64, StoreError> {
        self.begin("BEGIN IMMEDIATE")?;
        let here = here(&*self.machine, false);
        let now = here.wall_ms;
        let written = read_lease(&self.db).and_then(|lease| {
            // `begin` read that there is one.
            let lease = ending(next(&read_back(lease.ok_or(()))?, here))?;
            write_lease(&self.db, &lease)?;
            if lease.holder.is_none() {
                let close = "UPDATE server_meta SET last_close = ? WHERE id = 1";
                self.db.run(close, [number(now)?])?;
            }
            Ok(lease)
        });
        let ended = written.map_err(|why| failed("leases", &why));
        let ended = ended.and_then(|lease| {
            self.owns()?;
            if lease.holder.is_none() {
                // Before another can have it: a reader that ends between the
                // two would answer with rows that are not the last any more.
                self.ended.store(true, Ordering::SeqCst);
            }
            self.keep(Point::Lease).map(|()| lease.until())
        });
        if ended.is_err() {
            self.rollback();
        }
        ended
    }
}

/// Every value `plan` takes, by its place. Each is given once, by its name,
/// and none that the statement does not take.
fn bind(plan: &Plan, place: Place, params: &dyn Params) -> Result<Vec<Bound>, StoreError> {
    const SEAT: &str = "seat";
    let name = plan.statement.name;
    let mut bound: Vec<Option<Bound>> = vec![None; plan.params.len()];
    let mut wrong = None;
    params.each(&mut |param, value| {
        let at = plan.params.iter().position(|it| it == param);
        match at {
            Some(at) if param != SEAT && bound[at].is_none() => bound[at] = Some(owned(value)),
            _ => wrong = Some(param),
        }
    });
    if let Some(param) = wrong {
        return Err(defect(
            name,
            &format!(":{param} is not for its caller to bind"),
        ));
    }
    if let Some(at) = plan.params.iter().position(|it| it == SEAT)
        && let Place::Shared(_, person) = place
    {
        bound[at] = Some(rusqlite::types::Value::Text(person.to_string()));
    }
    let unbound = bound.iter().position(Option::is_none);
    if let Some(at) = unbound {
        return Err(defect(name, &format!(":{} is not bound", plan.params[at])));
    }
    Ok(bound.into_iter().flatten().collect())
}

type Bound = rusqlite::types::Value;

fn owned(value: Value<'_>) -> Bound {
    match value {
        Value::Null => Bound::Null,
        Value::Integer(number) => Bound::Integer(number),
        Value::Text(text) => Bound::Text(text.to_owned()),
        Value::Blob(bytes) => Bound::Blob(bytes.to_owned()),
    }
}

/// A column as a domain reads it. A real number is none a domain keeps.
fn value(column: ValueRef<'_>) -> Option<Value<'_>> {
    match column {
        ValueRef::Null => Some(Value::Null),
        ValueRef::Integer(number) => Some(Value::Integer(number)),
        ValueRef::Real(_) => None,
        ValueRef::Text(text) => std::str::from_utf8(text).ok().map(Value::Text),
        ValueRef::Blob(bytes) => Some(Value::Blob(bytes)),
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicUsize;

    use super::*;

    const HEAD: Head = Head::new("note.changed");

    /// The line of a transaction that took longer than it had names what it
    /// was, by how much, the last statement of its own that it began, or that
    /// it began none, and what came of it.
    #[test]
    fn a_transaction_that_took_longer_is_told_by_what_it_was_and_what_came_of_it() {
        let times = (Duration::from_micros(312_900), Duration::from_millis(250));
        let write = "a write (Write, Normal)";
        let told = took_longer(write, ("aqua_", "ADD_TURN"), times, "written");
        let line = "arca: a write (Write, Normal) took 312 ms of 250 ms, at aqua_ADD_TURN: written";
        assert_eq!(told, line);
        let came = format!("not answered, {}", StoreError::Timeout);
        let told = took_longer("a read", At::default(), times, &came);
        let line = "arca: a read took 312 ms of 250 ms, before its first statement: not \
                    answered, the transaction ran past its time";
        assert_eq!(told, line);
    }

    /// Whoever holds a program to saying nothing leaves out the line of a
    /// transaction that was only slow, and no other line of the store or of
    /// anybody else.
    #[cfg(feature = "testkit")]
    #[test]
    fn only_the_line_of_one_that_was_slow_is_left_out() {
        use crate::testkit::besides_slowness;
        let times = (Duration::from_millis(312), Duration::from_millis(250));
        let of = |what: &str, came: &str| took_longer(what, ("aqua_", "ADD_TURN"), times, came);
        let (read, write) = ("a read", "a write (Write, Normal)");
        let slow = [of(write, WRITTEN), of(write, REFUSED), of(read, ANSWERED)];
        let slow = [
            &slow[..],
            &[took_longer(read, At::default(), times, ANSWERED)],
        ]
        .concat();
        let lost = format!("undone, {}", StoreError::Timeout);
        let others = [
            of(write, &lost),
            of(read, &format!("not answered, {}", StoreError::Timeout)),
            "arca: aqua_ADD_TURN: it is no statement".to_owned(),
            format!("cyfrd: {}", of(write, WRITTEN)),
            "arca: a write (Write, Normal) took long: written".to_owned(),
            "cyfrd: nobody knows".to_owned(),
            String::new(),
        ];
        assert_eq!(besides_slowness(&format!("{}\n", slow.join("\n"))), "");
        for other in others {
            let said = format!("{}\n{other}\n{}", slow[0], slow[1]);
            assert_eq!(besides_slowness(&said), format!("{other}\n"));
        }
        assert_eq!(besides_slowness("no end of a line"), "no end of a line");
    }

    fn scope(nth: u8) -> ScopeId {
        ScopeId::Shared(prima::SharedThreadId::mint(1, [nth; 10]))
    }

    /// One counter rises with any head it is of, and with no other. What
    /// nobody watches any more is not held.
    #[test]
    fn a_watch_rises_with_its_heads_alone_and_leaves_none_behind() {
        let heads = Arc::new(Heads::default());
        let [mut one, mut other] = [Watch::new(&heads), Watch::new(&heads)];
        one.of((0..100).map(|nth| HEAD.within(scope(nth))));
        other.of([HEAD.within(scope(7))]);
        heads.rises(HEAD.within(scope(3)));
        assert_eq!([one.has_risen(), other.has_risen()], [true, false]);
        heads.rises(HEAD.within(scope(7)));
        assert_eq!([one.has_risen(), other.has_risen()], [true, true]);
        heads.rises(HEAD);
        heads.rises(HEAD.within(scope(200)));
        assert_eq!([one.has_risen(), other.has_risen()], [false, false]);
        // One that is of no scope rises by itself, and with nothing that is.
        other.of([HEAD]);
        heads.rises(HEAD.within(scope(7)));
        assert!(one.has_risen() && !other.has_risen());
        heads.rises(HEAD);
        assert_eq!([one.has_risen(), other.has_risen()], [false, true]);
        other.of([HEAD.within(scope(7))]);
        // It watches others from here on, and hears still what rose before.
        heads.rises(HEAD.within(scope(3)));
        one.of([HEAD.within(scope(200))]);
        assert!(one.has_risen());
        heads.rises(HEAD.within(scope(3)));
        assert!(!one.has_risen());
        assert_eq!(heads.held().watched.len(), 2);
        drop((one, other));
        let held = heads.held();
        assert_eq!((held.watched.len(), held.watchers.len()), (0, 0));
    }

    /// Whoever comes as others go and as it rises hears of the next change,
    /// and of nothing where there is none.
    #[test]
    fn whoever_begins_to_watch_as_it_rises_hears_of_the_next_change_and_no_more() {
        let heads = Arc::new(Heads::default());
        let head = HEAD.within(scope(1));
        let done = AtomicBool::new(false);
        std::thread::scope(|threads| {
            threads.spawn(|| {
                while !done.load(Ordering::Relaxed) {
                    heads.rises(head);
                }
            });
            for _ in 0..2_000 {
                let mut watch = Watch::new(&heads);
                watch.of([head]);
            }
            done.store(true, Ordering::Relaxed);
        });
        let mut watch = Watch::new(&heads);
        watch.of([head]);
        assert!(!watch.has_risen());
        heads.rises(head);
        assert!(watch.has_risen() && !watch.has_risen());
    }

    /// What rises as somebody asks is said then or the next time: they ask
    /// without a pause for as long as it takes to rise.
    #[test]
    fn none_that_rises_while_it_is_asked_is_lost() {
        const ROUNDS: usize = 5_000;
        let heads = Arc::new(Heads::default());
        let head = HEAD.within(scope(1));
        let mut watch = Watch::new(&heads);
        watch.of([head]);
        let (begun, risen) = (AtomicUsize::new(0), AtomicUsize::new(0));
        std::thread::scope(|threads| {
            threads.spawn(|| {
                for round in 1..=ROUNDS {
                    while begun.load(Ordering::SeqCst) != round {
                        std::hint::spin_loop();
                    }
                    // Not at the same place of their asking each time.
                    for _ in 0..round % 97 {
                        std::hint::spin_loop();
                    }
                    heads.rises(head);
                    risen.store(round, Ordering::SeqCst);
                }
            });
            let mut heard = 0;
            for round in 1..=ROUNDS {
                begun.store(round, Ordering::SeqCst);
                let mut has_risen = false;
                while risen.load(Ordering::SeqCst) != round {
                    has_risen |= watch.has_risen();
                }
                heard += usize::from(has_risen | watch.has_risen());
            }
            assert_eq!(heard, ROUNDS);
        });
    }

    #[tokio::test]
    async fn a_watch_ends_with_the_store() {
        let heads = Arc::new(Heads::default());
        let mut watch = Watch::new(&heads);
        watch.of([HEAD.within(scope(1))]);
        heads.rises(HEAD.within(scope(1)));
        assert!(watch.rises().await);
        drop(heads);
        assert!(!watch.rises().await);
    }
}
