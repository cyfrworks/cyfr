// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opening a home, in an order that writes nothing to a file until it is
//! found to be the one that was served last.

use std::cell::{Cell, RefCell};
use std::io::ErrorKind;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::Arc;
#[cfg(feature = "testkit")]
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use prima::{Activation, Generation, HomeId, Mark, RestoreId};
use rusqlite::{ErrorCode, params};
use tokio::sync::watch;

use crate::blob::Depot;
use crate::db::{Db, Site, failed};
use crate::disk::{self, Lock};
use crate::domain::DomainSpec;
use crate::engine::{
    Engine, Faults, Folder, Heads, Machine, ending, here, read_back, read_home, read_lease,
    unsigned, write_lease,
};
use crate::error::StoreError;
use crate::guard::Names;
use crate::holding;
use crate::lease::{self, Claim, Denied, Lease};
use crate::log::Log;
use crate::objects::Objects;
use crate::plan::Plans;
use crate::points::Point;
use crate::queue::Queue;
use crate::replica::{self, Kept, Pace, Replica, Shared, Tail};
use crate::reserve::{self, Marks, Monitor, Reserve};
use crate::schema::{self, ARCA, ARCA_MIGRATIONS, Problem, Strange, number};
use crate::store::{
    FileStanding, Handling, Inner, Job, Lane, LeaseKeeper, LeaseLost, OpenError, Opening,
    OpeningId, Store, Workers,
};
use crate::wait::Alarms;
use crate::witness::SecurityCap;

#[cfg(feature = "testkit")]
use crate::store::Whole;

/// The files of a home's folder that hold what is its own. What was being
/// made is cleared away, whoever's it is.
const FILES: &[&str] = &[
    "lock",
    "home.db",
    "home.db-wal",
    "home.db-shm",
    "reserve",
    "replicated",
    replica::PULLED,
    replica::REPAIR,
];

/// How many snapshots are read at a time.
const READERS: usize = 3;
/// How many blobs are written and read at a time. Each waits for the disk,
/// and for nobody who could wait for it.
const HANDLERS: usize = 2;
/// How many are sent at a time, of a home that is kept in object storage.
const SENDERS: usize = 4;

/// What an opening goes by.
pub(crate) struct Terms<'d> {
    /// Which home is opened. A file that is made is this one's.
    pub(crate) home: HomeId,
    /// How far it is known to have come by whoever is told of it outside its
    /// file.
    pub(crate) floor: Option<Mark>,
    pub(crate) domains: &'d [DomainSpec],
    pub(crate) machine: Arc<dyn Machine>,
    /// How long a transaction may run.
    pub(crate) budget: Option<Duration>,
    /// Ten random bytes for the id of the opening that gets this generation.
    pub(crate) random: fn(Option<Generation>) -> [u8; 10],
    /// What is kept free on the disk.
    pub(crate) marks: Marks,
    /// Whether the home is to be served. One that is not keeps its generation,
    /// or that it has none, and is opened by nobody but whoever has its lock.
    pub(crate) serves: bool,
    /// How the home is claimed that is kept in object storage as well.
    pub(crate) replica: Option<Replica>,
    pub(crate) pace: Pace,
}

impl Terms<'_> {
    fn full(&self) -> OpenError {
        OpenError::Full {
            needs_bytes: self.marks.clear(),
        }
    }

    /// Why SQLite did not do a step of the opening.
    pub(crate) fn stopped(&self, step: &'static str) -> impl Fn(rusqlite::Error) -> OpenError {
        let full = self.full();
        move |why| match why.sqlite_error_code() {
            Some(ErrorCode::DiskFull) => full.clone(),
            // Whoever is writing holds the home, or is taking it.
            Some(ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked) => OpenError::Held,
            Some(ErrorCode::CannotOpen | ErrorCode::ReadOnly | ErrorCode::PermissionDenied) => {
                OpenError::Denied
            }
            _ => OpenError::Failed(failed(step, &why)),
        }
    }

    pub(crate) fn unwritable(&self, why: std::io::Error) -> OpenError {
        match why.kind() {
            ErrorKind::StorageFull | ErrorKind::QuotaExceeded => self.full(),
            ErrorKind::PermissionDenied | ErrorKind::ReadOnlyFilesystem => OpenError::Denied,
            // Whoever is at the folder's lock may have the home.
            ErrorKind::WouldBlock => OpenError::Held,
            _ => OpenError::Failed(StoreError::Unavailable),
        }
    }
}

/// A home that is this opening's, before anyone has a handle to it.
pub(crate) struct Taken {
    claim: Claim,
    standing: FileStanding,
}

impl From<LeaseLost> for OpenError {
    fn from(why: LeaseLost) -> Self {
        match why {
            LeaseLost::Taken => Self::Held,
            LeaseLost::StoodStill { .. } | LeaseLost::Unrenewed { .. } => Self::Late,
            LeaseLost::GaveUp => Self::Failed(StoreError::Internal),
            LeaseLost::Unreleased { why } => Self::Failed(why),
            LeaseLost::Claimed => Self::Elsewhere,
            LeaseLost::Unshipped => Self::Unreached,
        }
    }
}

impl From<Denied> for OpenError {
    fn from(why: Denied) -> Self {
        match why {
            Denied::Held => Self::Held,
            Denied::RolledBack { row, floor } => Self::RolledBack { row, floor },
            Denied::Spent => Self::Failed(StoreError::Corrupt {
                statement: "leases",
            }),
        }
    }
}

/// Why a home does not open, with what `OpenError` has no place for.
#[derive(Debug)]
pub(crate) enum Fault {
    /// Its domains are at fault, wherever it is opened.
    Domain(Problem),
    Home(OpenError),
}

impl From<Problem> for Fault {
    fn from(problem: Problem) -> Self {
        Self::Domain(problem)
    }
}

impl From<OpenError> for Fault {
    fn from(why: OpenError) -> Self {
        Self::Home(why)
    }
}

impl From<Fault> for OpenError {
    fn from(fault: Fault) -> Self {
        match fault {
            Fault::Domain(problem) => Self::Refused {
                statement: problem.of,
                why: problem.why,
            },
            Fault::Home(why) => why,
        }
    }
}

/// Opens the home in `place`.
pub(crate) fn folder(place: &Path, terms: &Terms<'_>) -> Result<Opening, Fault> {
    schema::ordered(terms.domains)?;
    let unwritable = |why| terms.unwritable(why);
    if !disk::is_there(place).map_err(unwritable)? {
        disk::folder(place).map_err(unwritable)?;
    }
    if !is_shut(place).map_err(unwritable)? {
        return Err(OpenError::Exposed.into());
    }
    let blobs = place.join("blobs");
    let path = place.join("home.db");
    let mut lock = Lock::of(place).map_err(unwritable)?;
    let locked = lock.holds();
    // Another node would take the home over from one that stopped, and not a
    // second process of this one.
    if !locked && (!terms.serves || terms.replica.is_some()) {
        return Err(OpenError::Held.into());
    }
    let journal = place.join("home.db-wal");
    let names = Arc::new(Names::of(terms.domains));
    let (mut kept, claimed) = match &terms.replica {
        Some(replica) => {
            let (kept, claimed) = replica::claims(place, terms, &names, replica)?;
            (Some(kept), Some(claimed))
        }
        None if replica::is_marked(place).map_err(unwritable)? => {
            return Err(OpenError::Unclaimed.into());
        }
        None => {
            let look = if locked {
                site(&path)
            } else {
                Site::Snapshot(&path)
            };
            fit(&path, look, &names, terms, locked)?;
            (None, None)
        }
    };

    // It outlives every connection where whoever copies it reads it.
    let file = locked.then(|| disk::file(&path)).transpose();
    let file = file.map_err(unwritable)?.filter(|_| kept.is_some());
    let file = file.map(Arc::new);
    let had = |lock: &mut Lock| {
        let db = Db::open(Site::File(&path), names.clone()).map_err(terms.stopped("open"))?;
        // What is not acknowledged stays in the journal, however this ends.
        let folds = db.folds_as_it_closes(kept.is_none());
        folds.map_err(terms.stopped("open"))?;
        let taken = take(&db, terms, Some((place, lock)), claimed)?;
        Ok((db, taken))
    };
    let (db, taken) = match had(&mut lock) {
        // SQLite makes files of its own before it says who has the home, and
        // a disk may be too full for those.
        Err(why @ (OpenError::Full { .. } | OpenError::Failed(StoreError::Unavailable))) => {
            if !eased(place, terms, &lock).map_err(unwritable)? {
                return Err(why.into());
            }
            had(&mut lock)?
        }
        had => had?,
    };
    let plans = Arc::new(ready(&db, terms, taken.claim)?);
    let mut readers = Vec::new();
    for _ in 0..READERS {
        let db = Db::open(Site::Snapshot(&path), names.clone()).map_err(terms.stopped("open"))?;
        schema::views(&db, terms.domains).map_err(terms.stopped("views"))?;
        readers.push(db);
    }
    // Another may have taken it since, and the folder is that one's then.
    let mut objects = None;
    held(&db, terms, taken.claim, |_| {
        for begun in [
            reserve::PART,
            disk::LOCK_PART,
            replica::PULLED,
            replica::REPAIR,
        ] {
            disk::clear(place, begun).map_err(unwritable)?;
        }
        objects = Some(Objects::open(blobs).map_err(unwritable)?);
        Ok(())
    })?;
    let objects = objects.ok_or(OpenError::Failed(StoreError::Internal))?;
    let activation = taken.claim.activation;
    let reserve = Reserve::of(place, activation, terms.machine.clone(), terms.marks);
    // A reserve that cannot be made leaves the home depleted. Whether it is
    // this opening's still is asked after, whatever came of this.
    reserve.look(&|change| {
        let changed = |_: &Db| Ok(change().map_err(unwritable)?);
        held(&db, terms, taken.claim, changed).is_ok()
    });
    let shared = kept.as_ref().map(|kept| kept.shared.clone());
    let parts = Parts::new(plans, objects, activation, reserve, shared);
    let folder = Folder {
        _lock: lock,
        journal,
        file,
    };
    let until = believed(&db, taken.claim, terms)?;
    let db = Connections {
        writer: db,
        readers,
    };
    Ok(in_time(start(
        place, db, folder, parts, taken, until, terms, &mut kept,
    )?)?)
}

/// How the file at `path` is read where nobody has it open. One without a
/// journal has nothing left to fold in, and SQLite would make a journal to
/// read it, unless it is told so.
pub(crate) fn site(path: &Path) -> Site<'_> {
    if path.with_file_name("home.db-wal").exists() {
        Site::Snapshot(path)
    } else {
        Site::Still(path)
    }
}

/// Whether the folder `place` and all the home has in it is for its user
/// alone.
pub(crate) fn is_shut(place: &Path) -> std::io::Result<bool> {
    let own = disk::is_private(place)? && disk::are_private(place, FILES)?;
    Ok(own && Objects::kept(&place.join("blobs"))?)
}

/// The opening, unless the time to take the home for lost has come before
/// anyone got it. It lets go of all it has as it goes.
fn in_time(opening: Opening) -> Result<Opening, OpenError> {
    match opening.lease.in_time() {
        Ok(_) => Ok(opening),
        Err(why) => Err(why.into()),
    }
}

/// Lets go of the reserve in `place` before the home is taken, if the disk
/// needs it and what is kept there is the last holder's, and says whether it
/// did. It is for as long as this opening holds the lock that has the name:
/// one that was too slow finds another's there, and that one has the home and
/// what it keeps. Nobody takes the lock's place while it is let go of.
pub(crate) fn eased(place: &Path, terms: &Terms<'_>, lock: &Lock) -> std::io::Result<bool> {
    let low = reserve::is_low(place, &*terms.machine, terms.marks);
    Ok(low && lock.while_held(|| reserve::free(place))?)
}

/// What every connection of an opening shares.
#[derive(Clone)]
struct Parts {
    opening: OpeningId,
    plans: Arc<Plans>,
    depot: Arc<Depot>,
    reserve: Arc<Reserve>,
    heads: Arc<Heads>,
    /// The claim of a home that is kept in object storage as well.
    replica: Option<Arc<Shared>>,
    /// Whether the opening holds the home for nobody any more.
    ended: Arc<AtomicBool>,
}

impl Parts {
    fn new(
        plans: Arc<Plans>,
        objects: Objects,
        activation: Activation,
        reserve: Reserve,
        replica: Option<Arc<Shared>>,
    ) -> Self {
        let opening = OpeningId::next();
        Self {
            opening,
            plans,
            depot: Arc::new(Depot::new(objects, opening, activation)),
            reserve: Arc::new(reserve),
            heads: Arc::default(),
            replica,
            ended: Arc::default(),
        }
    }

    fn engine(&self, db: Db, folder: Option<Folder>, claim: Claim, terms: &Terms<'_>) -> Engine {
        let Self {
            opening,
            plans,
            depot,
            reserve,
            heads,
            replica,
            ended,
        } = self.clone();
        let reads = replica.as_ref().and(folder.as_ref());
        let tail = reads.map(|folder| RefCell::new(Tail::new(folder.journal.clone())));
        Engine {
            db,
            plans,
            opening,
            claim,
            machine: terms.machine.clone(),
            heads,
            depot,
            reserve,
            budget: terms.budget,
            log: Log::stderr(),
            #[cfg(feature = "testkit")]
            slow: Cell::default(),
            folder,
            replica,
            tail,
            failures: RefCell::default(),
            wrote: Cell::default(),
            folding: Cell::default(),
            prunes_at: Cell::default(),
            broken: RefCell::default(),
            until: Cell::default(),
            fence: Cell::default(),
            had_changed: Cell::default(),
            ended,
            reduced_before: terms
                .serves
                .then(|| terms.floor.map_or(0, |floor| floor.authority_rev)),
            faults: Faults::default(),
        }
    }
}

/// When this opening takes the home for lost, by the lease as it is in the
/// file: what came after it was written took time already. The home may be
/// another's by now.
fn believed(db: &Db, claim: Claim, terms: &Terms<'_>) -> Result<u64, OpenError> {
    let lease = read_lease(db).map_err(terms.stopped("leases"))?;
    let own = lease.filter(|lease| lease.is_of(claim));
    own.map(|lease| lease.until()).ok_or(OpenError::Held)
}

/// Opens a home that is of this process alone, and gone with it. Whoever
/// asks for a transaction runs it.
#[cfg(feature = "testkit")]
pub(crate) fn memory(terms: &Terms<'_>) -> Result<Opening, Fault> {
    schema::ordered(terms.domains)?;
    let (engine, taken) = bench(terms, "")?;
    let parts = Parts {
        opening: engine.opening,
        plans: engine.plans.clone(),
        depot: engine.depot.clone(),
        reserve: engine.reserve.clone(),
        heads: engine.heads.clone(),
        replica: None,
        ended: engine.ended.clone(),
    };
    let until = believed(&engine.db, taken.claim, terms)?;
    let (closing, closed) = watch::channel(());
    let workers = Arc::new(Workers::Asker(Mutex::new(Some(Box::new(Whole {
        engine,
        _closing: closing,
    })))));
    let opening = given(&parts, workers, closed, taken, until, terms);
    Ok(in_time(opening)?)
}

/// The connection of such a home. `rules` are statements run before its
/// domains' migrations.
#[cfg(feature = "testkit")]
pub(crate) fn bench(terms: &Terms<'_>, rules: &str) -> Result<(Engine, Taken), Fault> {
    let names = Arc::new(Names::of(terms.domains));
    let db = Db::open(Site::Memory, names).map_err(terms.stopped("open"))?;
    db.batch(rules).map_err(terms.stopped("open"))?;
    let taken = take(&db, terms, None, None)?;
    let plans = Arc::new(ready(&db, terms, taken.claim)?);
    let reserve = Reserve::memory(terms.machine.clone(), terms.marks);
    reserve.look(&|change| change().is_ok());
    let objects = Objects::Memory(Mutex::default());
    let parts = Parts::new(plans, objects, taken.claim.activation, reserve, None);
    Ok((parts.engine(db, None, taken.claim, terms), taken))
}

/// Fails unless the file may be opened, having written nothing: an opening
/// raises the generation, and one that did so on an old file would hide
/// that it is old.
pub(crate) fn fit(
    path: &Path,
    look: Site<'_>,
    names: &Arc<Names>,
    terms: &Terms<'_>,
    locked: bool,
) -> Result<(), OpenError> {
    let here = here(&*terms.machine, locked);
    let fits = |found: Option<&Found>| {
        let row = found.map(|found| &found.lease);
        let authority_rev = found.map_or(0, |found| found.authority_rev);
        let restored = found.is_some_and(|found| found.marker.is_some());
        Ok(lease::admit(row, authority_rev, terms.floor, restored, &here).map(drop)?)
    };
    seen(path, look, names, terms, fits).map(drop)
}

/// What the file at `path` says of itself, where it says anything. It has no
/// migration that this release does not know, is one that `fits`, and declares
/// no restore where it is not to be served.
pub(crate) fn seen(
    path: &Path,
    look: Site<'_>,
    names: &Arc<Names>,
    terms: &Terms<'_>,
    fits: impl FnOnce(Option<&Found>) -> Result<(), OpenError>,
) -> Result<Option<Found>, OpenError> {
    let empty = match path.metadata() {
        Ok(found) => found.len() == 0,
        Err(why) if why.kind() == ErrorKind::NotFound => true,
        Err(why) => return Err(terms.unwritable(why)),
    };
    if empty {
        return fits(None).map(|()| None);
    }
    let db = Db::open(look, names.clone()).map_err(terms.stopped("open"))?;
    let found = found(&db, terms)?;
    if !terms.serves && found.as_ref().is_some_and(|found| found.marker.is_some()) {
        return Err(OpenError::RestoreDeclared);
    }
    fits(found.as_ref())?;
    if found.is_some() {
        known(&db, terms)?;
    }
    Ok(found)
}

pub(crate) fn known(db: &Db, terms: &Terms<'_>) -> Result<(), OpenError> {
    let strange = schema::strange(db, terms.domains).map_err(terms.stopped("migrations"))?;
    Err(match strange {
        None => return Ok(()),
        Some(Strange {
            domain,
            name,
            changed: true,
        }) => OpenError::ChangedMigration { domain, name },
        Some(Strange { domain, name, .. }) => OpenError::UnknownMigration { domain, name },
    })
}

/// What a home's file says of itself.
pub(crate) struct Found {
    pub(crate) lease: Lease,
    /// How many commits of it took authority away.
    pub(crate) authority_rev: u64,
    /// The restore it declares.
    pub(crate) marker: Option<RestoreId>,
}

impl Found {
    /// How far it came. None of one that nobody served.
    pub(crate) fn mark(&self) -> Option<Mark> {
        let mark = |generation| Mark {
            generation,
            authority_rev: self.authority_rev,
        };
        self.lease.generation.map(mark)
    }
}

/// What the file says. One with nothing in it says nothing, and one with
/// other tables than a home's is none. Another home's is refused.
pub(crate) fn found(db: &Db, terms: &Terms<'_>) -> Result<Option<Found>, OpenError> {
    let stopped = |step| terms.stopped(step);
    let tables = "SELECT count(*), total(name = 'leases') FROM sqlite_schema";
    let counted = db.row(tables, [], |row| {
        Ok((row.get::<_, i64>(0)?, row.get::<_, f64>(1)? > 0.0))
    });
    match counted.map_err(stopped("sqlite_schema"))? {
        None | Some((0, _)) => return Ok(None),
        Some((_, true)) => {}
        Some((_, false)) => {
            return Err(OpenError::Failed(StoreError::Corrupt {
                statement: "leases",
            }));
        }
    }
    let lease = read_lease(db).and_then(|lease| read_back(lease.ok_or(())));
    let meta = db.row(
        "SELECT restore_marker, authority_rev FROM server_meta WHERE id = 1",
        [],
        |row| {
            let marker: Option<String> = row.get(0)?;
            let marker = marker.map(|text| RestoreId::parse(&text)).transpose();
            Ok((read_back(marker)?, unsigned(row, 1)?))
        },
    );
    let lease = lease.map_err(stopped("leases"))?;
    let home = read_home(db).and_then(|home| read_back(home.ok_or(())));
    if home.map_err(stopped("server_meta"))? != terms.home {
        return Err(OpenError::AnotherHome);
    }
    let meta = meta.map_err(stopped("server_meta"))?;
    let (marker, authority_rev) = meta.unwrap_or_default();
    Ok(Some(Found {
        lease,
        authority_rev,
        marker,
    }))
}

/// Takes the home in one commit: Arca's tables where there are none, and
/// the lease on a generation past every one that was served. `at` is its
/// folder and the lock on that, unless it has none, and `claimed` the
/// generation it was claimed for, if it was.
fn take(
    db: &Db,
    terms: &Terms<'_>,
    at: Option<(&Path, &mut Lock)>,
    claimed: Option<Generation>,
) -> Result<Taken, OpenError> {
    let begun = db.run("BEGIN IMMEDIATE", []);
    begun.map_err(terms.stopped("begin"))?;
    let taken = take_open(db, terms, at, claimed).and_then(|taken| {
        db.commit(Point::Take).map_err(terms.stopped("commit"))?;
        Ok(taken)
    });
    if taken.is_err() && db.in_transaction() {
        let _ = db.run("ROLLBACK", []);
    }
    taken
}

fn take_open(
    db: &Db,
    terms: &Terms<'_>,
    at: Option<(&Path, &mut Lock)>,
    claimed: Option<Generation>,
) -> Result<Taken, OpenError> {
    let stopped = |step| terms.stopped(step);
    let unwritable = |why| terms.unwritable(why);
    let locked = at.as_ref().is_none_or(|(_, lock)| lock.holds());
    let here = here(&*terms.machine, locked);
    // Read again: another opening may have come first, and been of another
    // release.
    let found = found(db, terms)?;
    if found.is_some() {
        known(db, terms)?;
    }
    let (row, marker) = match &found {
        Some(found) => (Some(&found.lease), found.marker),
        None => (None, None),
    };
    let generation = match claimed {
        // Whoever the row says has the home had it by an earlier claim, on
        // whichever machine that was. This one is past every generation there
        // was, and nobody else's: so one that has the home aside has it too.
        Some(claimed) => Some(claimed),
        None => {
            let authority_rev = found.as_ref().map_or(0, |found| found.authority_rev);
            let next = lease::admit(row, authority_rev, terms.floor, marker.is_some(), &here)?;
            let last = row.and_then(|row| row.generation);
            if terms.serves { Some(next) } else { last }
        }
    };
    if let Some((place, lock)) = at {
        // What follows writes, though the disk be full: that is what the last
        // opening kept room for.
        reserve::ease(place, &*terms.machine, terms.marks).map_err(unwritable)?;
        if !locked {
            lock.replace().map_err(unwritable)?;
        }
    }
    if found.is_none() {
        let first = (ARCA, 1, &ARCA_MIGRATIONS[0]);
        schema::migrate(db, first, here.wall_ms).map_err(stopped("migrations"))?;
        let home = terms.home;
        let made = number(here.wall_ms).and_then(|at| {
            db.run(
                "INSERT INTO server_meta (id, home_id, created_at) VALUES (1, ?, ?)",
                params![home.as_str(), at],
            )
        });
        made.map_err(stopped("server_meta"))?;
    }
    let claim = Claim {
        activation: Activation::mint(here.wall_ms, (terms.random)(generation)),
        generation,
    };
    let lease = ending(Lease::taken(row, claim, &here));
    let written = lease.and_then(|lease| write_lease(db, &lease));
    written.map_err(stopped("leases"))?;
    Ok(Taken {
        claim,
        standing: match (&found, marker) {
            (_, Some(id)) => FileStanding::RestoreDeclared(id),
            (Some(_), None) => FileStanding::Continued,
            (None, None) => FileStanding::Fresh,
        },
    })
}

/// Brings the file to this release and finds every statement of it fit to
/// run.
fn ready(db: &Db, terms: &Terms<'_>, claim: Claim) -> Result<Plans, Fault> {
    let stopped = |step| terms.stopped(step);
    schema::numbered(terms.domains)?;
    let pending = schema::pending(db, terms.domains).map_err(stopped("migrations"))?;
    if !pending.is_empty() {
        // An index follows its table by triggers, which a migration is
        // neither allowed nor meant to run. `index` makes it again.
        held(db, terms, claim, |db| {
            let changing = |domain: &str| pending.iter().any(|(of, ..)| *of == domain);
            Ok(schema::unindex(db, changing).map_err(stopped("sqlite_schema"))?)
        })?;
    }
    for migration in pending {
        let name = migration.2.name;
        held(db, terms, claim, |db| {
            let ran = schema::migrate(db, migration, terms.machine.wall().0);
            ran.map_err(|why| match why.sqlite_error_code() {
                Some(ErrorCode::DiskFull) => Fault::Home(terms.full()),
                _ => Fault::Domain(Problem::new(name, why)),
            })
        })?;
    }
    schema::check(db, terms.domains)?;
    held(db, terms, claim, |db| {
        schema::index(db, terms.domains)?;
        Ok(holding::keep(db, terms.marks).map_err(stopped("storage_reserve"))?)
    })?;
    schema::views(db, terms.domains).map_err(stopped("views"))?;
    crate::storage::track(db, db.names.row_bytes()).map_err(stopped("stored_bytes"))?;
    let plans = Plans::compile(db, terms.domains)?;
    match schema::whole(db).map_err(stopped("quick_check"))? {
        Ok(()) => Ok(plans),
        Err(statement) => Err(OpenError::Failed(StoreError::Corrupt { statement }).into()),
    }
}

/// Runs a step of an opening that already holds the home, and holds it for
/// as long again. No other can take it while the step runs. One that takes
/// longer than the opening has the home for is undone all the same, and what
/// is lost is not renewed.
fn held(
    db: &Db,
    terms: &Terms<'_>,
    claim: Claim,
    step: impl FnOnce(&Db) -> Result<(), Fault>,
) -> Result<(), Fault> {
    let stopped = |step| terms.stopped(step);
    let lease = || read_lease(db).and_then(|lease| read_back(lease.ok_or(())));
    db.run("BEGIN IMMEDIATE", []).map_err(stopped("begin"))?;
    let done = lease().map_err(stopped("leases")).map_err(Fault::Home);
    let done = done.and_then(|lease| {
        // Each look at the clock is held to the lease as it was found: what is
        // renewed is so from a time at which it was held.
        let in_time = || {
            let now = here(&*terms.machine, false);
            match lease.held_by(claim, now.boot_ms) {
                true => Ok(now),
                false if lease.is_of(claim) => Err(OpenError::Late),
                false => Err(OpenError::Held),
            }
        };
        in_time()?;
        step(db)?;
        let renewed = ending(lease.renewed(&in_time()?));
        let written = renewed.and_then(|lease| write_lease(db, &lease));
        written.map_err(stopped("leases"))?;
        in_time()?;
        db.commit(Point::Prepare).map_err(stopped("commit"))?;
        Ok(())
    });
    if done.is_err() && db.in_transaction() {
        let _ = db.run("ROLLBACK", []);
    }
    done
}

/// The connections of an opening.
struct Connections {
    writer: Db,
    readers: Vec<Db>,
}

/// Starts the threads that have the connections, and has `kept` send what they
/// write.
#[expect(
    clippy::too_many_arguments,
    reason = "each is one thing of the opening that is over as it is given out"
)]
fn start(
    place: &Path,
    db: Connections,
    folder: Folder,
    parts: Parts,
    taken: Taken,
    until: u64,
    terms: &Terms<'_>,
    kept: &mut Option<Kept>,
) -> Result<Opening, OpenError> {
    let engine = |db, folder| parts.engine(db, folder, taken.claim, terms);
    let writer = Arc::new(Queue::<Job>::default());
    let reading = Arc::new(Queue::<Job>::default());
    let handling = Arc::new(Queue::<Handling>::default());
    let sending = kept.is_some().then(Arc::<Queue<Handling>>::default);
    let spawn = |name: &str, work: Box<dyn FnOnce() + Send>| {
        let thread = thread::Builder::new().name(name.to_owned());
        thread.spawn(work).map_err(|why| terms.unwritable(why))
    };
    let mut threads = Vec::new();
    for db in db.readers {
        let (engine, jobs) = (engine(db, None), reading.clone());
        let work = move || serve(&jobs, &engine);
        threads.push(spawn("arca-reader", Box::new(work))?);
    }
    let handlers = std::iter::repeat_n((&handling, "arca-blobs"), HANDLERS);
    let senders = sending.iter().map(|sending| (sending, "arca-sends"));
    let senders = senders.flat_map(|one| std::iter::repeat_n(one, SENDERS));
    for (jobs, name) in handlers.chain(senders) {
        let jobs = jobs.clone();
        let work = move || {
            while let Some(job) = jobs.pop() {
                let _ = catch_unwind(AssertUnwindSafe(job));
            }
        };
        threads.push(spawn(name, Box::new(work))?);
    }
    let workers = Arc::new(Workers::Threads {
        writer: writer.clone(),
        reading: reading.clone(),
        handling,
        sending,
    });
    let (looks, asks) = (parts.reserve.clone(), workers.clone());
    let look = move || looks.look(&|change| asks.fenced(change));
    let monitor = Monitor::start(look, reserve::EVERY);
    let monitor = monitor.map_err(|why| terms.unwritable(why))?;
    let (closing, closed) = watch::channel(());
    let file = folder.file.clone();
    let (jobs, reads) = (writer.clone(), reading.clone());
    let engine = engine(db.writer, Some(folder));
    let (hands_over, handed_over) = mpsc::channel::<Kept>();
    let work = move || {
        serve(&jobs, &engine);
        // Nothing is waited for from outside any more: what was to be sent is,
        // or is not.
        let mut kept = handed_over.recv().ok();
        if let Some(kept) = &kept {
            kept.stops();
        }
        // The last to close folds the journal into the file, and only the
        // writer can. The lock goes with the engine, after everyone who is
        // at the folder.
        reads.close();
        for other in threads {
            let _ = other.join();
        }
        monitor.end();
        if let Some(kept) = &mut kept {
            kept.end();
        }
        drop(engine);
        drop(closing);
    };
    spawn("arca-writer", Box::new(work))?;
    // Whoever sends asks the writer, which is there by now.
    if let (Some(mut kept), Some(file)) = (kept.take(), file) {
        let begun = kept.begins(place, workers.clone(), parts.depot.clone(), file);
        let _ = hands_over.send(kept);
        if let Err(why) = begun {
            workers.close();
            return Err(terms.unwritable(why));
        }
    }
    drop(hands_over);
    Ok(given(&parts, workers, closed, taken, until, terms))
}

/// Does every job there is, until there are no more to come. What a domain
/// wrote is caught where it runs, and whatever else ends one job is not to
/// end those after it.
fn serve(jobs: &Queue<Job>, engine: &Engine) {
    while let Some(job) = jobs.pop() {
        let _ = catch_unwind(AssertUnwindSafe(|| job(engine)));
        if engine.owes_a_fold() {
            // It waits behind what is here already, and lets every renewal
            // past it. A queue that is closed is folded as its file closes.
            let _ = jobs.push(Lane::Normal, Box::new(Engine::fold));
        }
        if engine.owes_a_prune() {
            let _ = jobs.push(Lane::Normal, Box::new(Engine::prune));
        }
    }
}

/// The handles to a home that is open.
fn given(
    parts: &Parts,
    workers: Arc<Workers>,
    closed: watch::Receiver<()>,
    taken: Taken,
    until: u64,
    terms: &Terms<'_>,
) -> Opening {
    let store = Store::new(Inner {
        home: terms.home,
        opening: parts.opening,
        claim: taken.claim,
        machine: terms.machine.clone(),
        plans: parts.plans.clone(),
        heads: parts.heads.clone(),
        depot: parts.depot.clone(),
        reserve: parts.reserve.clone(),
        replica: parts.replica.clone(),
        workers,
        alarms: Alarms::default(),
        closed,
        #[cfg(feature = "testkit")]
        runs_over: crate::testkit::RunsOver::default(),
    });
    Opening {
        lease: LeaseKeeper {
            store: store.clone(),
            until,
            gave_up: parts.ended.clone(),
        },
        store,
        cap: SecurityCap::of(parts.opening),
        standing: taken.standing,
    }
}

#[cfg(all(test, feature = "testkit"))]
mod tests {
    use std::sync::atomic::{AtomicU64, Ordering};

    use super::*;
    use crate::store::WallTime;
    use crate::testkit::{self, Clock};

    /// A folder of a test's own, gone with this. It is not there yet.
    struct Gone(std::path::PathBuf);

    impl Gone {
        fn new(name: &str) -> Self {
            let name = format!("arca-{name}-{}", std::process::id());
            Self(std::env::temp_dir().join(name))
        }
    }

    impl Drop for Gone {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// A machine on which every look at the clock takes a tenth of a
    /// second.
    struct Slow(AtomicU64);

    impl Machine for Slow {
        fn wall(&self) -> WallTime {
            WallTime(1)
        }

        fn boot_ms(&self) -> u64 {
            self.0.fetch_add(100, Ordering::Relaxed)
        }

        fn boot_id(&self) -> &str {
            "slow"
        }

        fn free(&self, _folder: &Path) -> std::io::Result<u64> {
            Ok(u64::MAX)
        }
    }

    /// Which of these it is says whether starting the home again helps.
    #[test]
    fn what_stopped_an_opening_is_told_by_its_kind() {
        let terms = Terms {
            home: HomeId::mint([0; 10]),
            floor: None,
            domains: &[],
            machine: Arc::new(Slow(AtomicU64::new(0))),
            budget: None,
            random: |_| [0; 10],
            marks: Marks {
                mark: 3,
                reserve: 4,
                kept: 0,
                write: 0,
            },
            serves: true,
            replica: None,
            pace: Pace::HOME,
        };
        let full = OpenError::Full { needs_bytes: 7 };
        let corrupt = OpenError::Failed(StoreError::Corrupt { statement: "step" });
        for (code, why) in [
            (rusqlite::ffi::SQLITE_FULL, full.clone()),
            (rusqlite::ffi::SQLITE_BUSY, OpenError::Held),
            (rusqlite::ffi::SQLITE_CANTOPEN, OpenError::Denied),
            (rusqlite::ffi::SQLITE_READONLY, OpenError::Denied),
            (rusqlite::ffi::SQLITE_NOTADB, corrupt),
        ] {
            let failed = rusqlite::ffi::Error::new(code);
            let failed = rusqlite::Error::SqliteFailure(failed, None);
            assert_eq!(terms.stopped("step")(failed), why);
        }
        for (kind, why) in [
            (ErrorKind::StorageFull, full),
            (ErrorKind::PermissionDenied, OpenError::Denied),
            (ErrorKind::ReadOnlyFilesystem, OpenError::Denied),
            (ErrorKind::Other, OpenError::Failed(StoreError::Unavailable)),
        ] {
            assert_eq!(terms.unwritable(kind.into()), why);
        }
    }

    /// Nobody else can have it while the step runs, and one that has it no
    /// longer renews nothing.
    #[test]
    fn a_step_that_ends_after_its_lease_is_undone_and_renews_nothing() {
        for (passes, kept) in [
            (lease::LEASE_MS - lease::MARGIN_MS - 1, true),
            (lease::LEASE_MS - lease::MARGIN_MS, false),
            (lease::LEASE_MS + 1, false),
        ] {
            let clock = testkit::clock();
            let engine = testkit::bench(&clock, &[]);
            let terms = Terms {
                home: HomeId::mint([0; 10]),
                floor: None,
                domains: &[],
                machine: Arc::new(clock.clone()),
                budget: None,
                random: |_| [0; 10],
                marks: Marks::HOME,
                serves: true,
                replica: None,
                pace: Pace::HOME,
            };
            let before = read_lease(&engine.db).unwrap().unwrap();
            let done = held(&engine.db, &terms, engine.claim, |db| {
                let step = "UPDATE server_meta SET last_close = 7";
                db.run(step, []).map_err(terms.stopped("step"))?;
                clock.pass_ms(passes);
                Ok(())
            });
            let after = read_lease(&engine.db).unwrap().unwrap();
            let stayed = "SELECT last_close FROM server_meta";
            let stayed = engine
                .db
                .row(stayed, [], |row| row.get::<_, Option<i64>>(0));
            assert_eq!(stayed.unwrap().flatten(), kept.then_some(7), "{passes}");
            if kept {
                done.unwrap();
                assert_eq!(after.until(), before.until() + passes);
            } else {
                assert!(matches!(done, Err(Fault::Home(OpenError::Late))));
                assert_eq!(after, before, "{passes}");
            }
        }
    }

    /// A machine that sleeps for longer than a lease at one look at its clock:
    /// the one after this many others.
    struct Sleeps {
        clock: Clock,
        looks: AtomicU64,
        at: u64,
    }

    impl Sleeps {
        fn new(clock: &Clock, at: u64) -> Arc<Self> {
            Arc::new(Self {
                clock: clock.clone(),
                looks: AtomicU64::new(0),
                at,
            })
        }

        /// Whether it was looked at so often.
        fn slept(&self) -> bool {
            self.looks.load(Ordering::SeqCst) > self.at
        }
    }

    impl Machine for Sleeps {
        fn wall(&self) -> WallTime {
            self.clock.wall()
        }

        fn boot_ms(&self) -> u64 {
            if self.looks.fetch_add(1, Ordering::SeqCst) == self.at {
                self.clock.pass_ms(lease::LEASE_MS + 1);
            }
            self.clock.boot_ms()
        }

        fn boot_id(&self) -> &str {
            self.clock.boot_id()
        }

        fn free(&self, folder: &Path) -> std::io::Result<u64> {
            self.clock.free(folder)
        }
    }

    /// The home of these tests, on `machine`.
    fn on(machine: Arc<dyn Machine>) -> Terms<'static> {
        Terms {
            home: HomeId::mint([0; 10]),
            floor: None,
            domains: &[],
            machine,
            budget: None,
            random: |generation| [generation.map_or(0, Generation::get) as u8; 10],
            marks: Marks {
                mark: 4_096,
                reserve: 4_096,
                kept: 0,
                write: 0,
            },
            serves: true,
            replica: None,
            pace: Pace::HOME,
        }
    }

    /// Wherever in a step the time runs out, between any two looks at it.
    #[test]
    fn a_lease_is_renewed_from_a_time_at_which_it_was_held_and_from_no_other() {
        let mut undone = 0;
        for at in 0.. {
            let clock = testkit::clock();
            let engine = testkit::bench(&clock, &[]);
            let machine = Sleeps::new(&clock, at);
            let before = read_lease(&engine.db).unwrap().unwrap();
            let done = held(&engine.db, &on(machine.clone()), engine.claim, |db| {
                let step = "UPDATE server_meta SET last_close = 7";
                db.run(step, []).unwrap();
                Ok(())
            });
            let after = read_lease(&engine.db).unwrap().unwrap();
            if !machine.slept() {
                done.unwrap();
                assert_eq!(after.fence, before.fence + 1);
                break;
            }
            undone += 1;
            assert!(matches!(done, Err(Fault::Home(OpenError::Late))), "at {at}");
            assert_eq!(after, before, "at {at}");
        }
        // Before the step, after it, and before it is kept.
        assert_eq!(undone, 3);
    }

    /// The same of an opening as a whole: what it answers with is had still.
    #[tokio::test]
    async fn no_opening_is_given_out_that_lost_the_home_as_it_began() {
        let (mut lost, mut looks) = (0, 0);
        for at in 0.. {
            let clock = testkit::clock();
            let gone = Gone::new(&format!("slept-{at}"));
            let machine = Sleeps::new(&clock, at);
            let opened = folder(&gone.0, &on(machine.clone())).map_err(OpenError::from);
            if !machine.slept() {
                // It is through with fewer looks than that.
                opened.unwrap();
                break;
            }
            match opened {
                Ok(opening) => {
                    assert!(clock.boot_ms() < opening.lease.until, "at {at}");
                    let read = opening.store.read(|_| Ok::<_, StoreError>(()));
                    assert_eq!(read.await, Ok(()), "at {at}");
                    opening.lease.release().await.unwrap();
                }
                Err(why) => {
                    assert_eq!(why, OpenError::Late, "at {at}");
                    lost += 1;
                }
            }
            looks += 1;
            // Whoever comes next has it, whatever is left of this one.
            clock.pass_ms(lease::LEASE_MS);
            let next = folder(&gone.0, &on(Arc::new(clock)));
            next.map_err(OpenError::from).unwrap();
        }
        // It is had once it is taken, and looked at many times after.
        assert!(lost > 5 && looks > lost, "{lost} of {looks}");
    }

    /// Whoever asked comes back to a home that was open long before: in time,
    /// once it is to be taken for lost, and once another has it.
    #[tokio::test]
    async fn an_opening_that_is_collected_too_late_is_none() {
        const HELD: u64 = lease::LEASE_MS - lease::MARGIN_MS;
        for (passes, taken) in [
            (HELD - 1, false),
            (HELD, false),
            (HELD + 100, false),
            (lease::LEASE_MS + 100, true),
        ] {
            let clock = testkit::clock();
            let gone = Gone::new(&format!("collected-{passes}"));
            let terms = || on(Arc::new(clock.clone()));
            let (sent, is_sent) = std::sync::mpsc::channel();
            let mut asked = Box::pin(Store::open_by(gone.0.clone(), terms()));
            let waker = Arc::new(Sent(sent)).into();
            let mut cx = std::task::Context::from_waker(&waker);
            assert!(asked.as_mut().poll(&mut cx).is_pending());
            // It is open by then, and nobody has it.
            is_sent.recv_timeout(Duration::from_secs(20)).unwrap();
            clock.pass_ms(passes);
            let next = taken.then(|| folder(&gone.0, &terms()));
            let next = next.map(|next| next.map_err(OpenError::from).unwrap());
            let came = asked.await;
            if passes < HELD {
                let opening = came.unwrap();
                let read = opening.store.read(|_| Ok::<_, StoreError>(()));
                assert_eq!(read.await, Ok(()));
                opening.lease.release().await.unwrap();
                continue;
            }
            assert_eq!(came.err(), Some(OpenError::Late), "after {passes} ms");
            let next = next.unwrap_or_else(|| {
                // Nothing of it is left: its lock is let go of, so whoever is
                // next has the home at once, before that lease has run out.
                let next = folder(&gone.0, &terms());
                next.map_err(OpenError::from).unwrap()
            });
            assert_eq!(next.store.generation().get(), 2);
            let write = next.store.write(Lane::Normal, |_| Ok::<_, StoreError>(()));
            assert_eq!(write.await, Ok(()));
            next.lease.release().await.unwrap();
        }
    }

    /// Says that whoever waited is called.
    struct Sent(std::sync::mpsc::Sender<()>);

    impl std::task::Wake for Sent {
        fn wake(self: Arc<Self>) {
            let _ = self.0.send(());
        }
    }

    /// A machine on which another opens the home while one asks how much of
    /// the disk is free, which is nothing.
    struct Overtaken {
        clock: Clock,
        place: std::path::PathBuf,
        next: Mutex<Option<Opening>>,
    }

    impl Machine for Overtaken {
        fn wall(&self) -> WallTime {
            self.clock.wall()
        }

        fn boot_ms(&self) -> u64 {
            self.clock.boot_ms()
        }

        fn boot_id(&self) -> &str {
            self.clock.boot_id()
        }

        fn free(&self, _folder: &Path) -> std::io::Result<u64> {
            let next = folder(&self.place, &on(Arc::new(self.clock.clone())));
            let next = next.map_err(OpenError::from).unwrap();
            *self.next.lock().unwrap() = Some(next);
            Ok(0)
        }
    }

    /// One that was too slow finds another's lock in the place of its own, and
    /// lets go of nothing that one keeps, however late it learns of it.
    #[tokio::test]
    async fn what_the_next_opening_keeps_is_not_let_go_of_by_one_it_overtook() {
        let clock = testkit::clock();
        let gone = Gone::new("eased");
        let place = &gone.0;
        let last = folder(place, &on(Arc::new(clock.clone())));
        // It ends without a word, and its lease runs out.
        let store = last.map_err(OpenError::from).unwrap().store;
        let closed = store.0.closed.clone();
        drop(store);
        let mut closed = closed;
        while closed.changed().await.is_ok() {}
        clock.pass_ms(lease::LEASE_MS);
        let slow = Lock::of(place).unwrap();
        assert!(slow.holds());
        let kept = place.join("reserve");
        let machine = Arc::new(Overtaken {
            clock: clock.clone(),
            place: place.clone(),
            next: Mutex::default(),
        });
        assert!(!eased(place, &on(machine.clone()), &slow).unwrap());
        let next = machine.next.lock().unwrap().take().unwrap();
        assert!(kept.exists() && !slow.holds());
        assert_eq!(next.store.reserve(), crate::ReserveState::Ok);
        next.lease.release().await.unwrap();
        // The controls: whoever has the lock, on a disk that needs it.
        let own = Lock::of(place).unwrap();
        let terms = on(Arc::new(clock.clone()));
        assert!(!eased(place, &terms, &own).unwrap() && kept.exists());
        clock.leave_free(0);
        assert!(eased(place, &terms, &own).unwrap() && !kept.exists());
    }

    /// A newer release opens the home after this one looked at the file and
    /// before it takes it.
    #[tokio::test]
    async fn what_migrations_a_file_had_is_read_again_as_it_is_taken() {
        let machine = testkit::clock();
        let gone = Gone::new("taken");
        let place = gone.0.clone();
        let terms = Terms {
            home: HomeId::mint([0; 10]),
            floor: None,
            domains: &[],
            machine: Arc::new(machine),
            budget: None,
            random: |_| [0; 10],
            marks: Marks {
                mark: 1,
                reserve: 1,
                kept: 0,
                write: 0,
            },
            serves: true,
            replica: None,
            pace: Pace::HOME,
        };
        let first = folder(&place, &terms).unwrap();
        first.lease.release().await.unwrap();
        for (sql, why) in [
            (
                "INSERT INTO migrations VALUES ('arca_', 9, 'sha256:00', '9.9.9', 1)",
                OpenError::UnknownMigration {
                    domain: ARCA.to_owned(),
                    name: "0009".to_owned(),
                },
            ),
            (
                "UPDATE migrations SET digest = 'sha256:00' WHERE number = 2; \
                 DELETE FROM migrations WHERE number = 9",
                OpenError::ChangedMigration {
                    domain: ARCA.to_owned(),
                    name: "0002".to_owned(),
                },
            ),
        ] {
            let mut lock = Lock::of(&place).unwrap();
            let path = place.join("home.db");
            let names = Arc::new(Names::of(&[]));
            fit(&path, Site::Snapshot(&path), &names, &terms, lock.holds()).ok();
            testkit::by_hand(&place, sql);
            let db = Db::open(Site::File(&path), names).unwrap();
            let before = read_lease(&db).unwrap();
            let taken = take(&db, &terms, Some((&place, &mut lock)), None);
            assert_eq!(taken.err(), Some(why));
            assert_eq!(read_lease(&db).unwrap(), before);
        }
        drop(gone);
    }

    #[tokio::test]
    async fn an_opening_believes_in_its_lease_as_long_as_the_file_says() {
        let times = Arc::new(Slow(AtomicU64::new(0)));
        let terms = Terms {
            home: HomeId::mint([0; 10]),
            floor: None,
            domains: &[],
            machine: times.clone(),
            budget: None,
            random: |_| [0; 10],
            marks: Marks::HOME,
            serves: true,
            replica: None,
            pace: Pace::HOME,
        };
        let opening = memory(&terms).unwrap();
        let row = opening.store.ask(Lane::Control, false, |engine: &Engine| {
            read_lease(&engine.db).map_err(|why| failed("leases", &why))
        });
        let row = row.await.unwrap().unwrap();
        // What the opening did since took time, and none is added for it.
        assert!(times.boot_ms() >= 200);
        assert_eq!(opening.lease.until, row.expires_boot_ms - lease::MARGIN_MS);
    }
}
