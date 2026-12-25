// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opening a home, in an order that writes nothing to a file until it is
//! found to be the one that was served last.

use std::cell::{Cell, RefCell};
use std::fs::{DirBuilder, OpenOptions};
use std::io::ErrorKind;
use std::os::unix::fs::{DirBuilderExt as _, MetadataExt as _, OpenOptionsExt as _};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::Arc;
#[cfg(feature = "testkit")]
use std::sync::Mutex;
use std::thread;
use std::time::Duration;

use prima::{Activation, Generation, HomeId, RestoreId};
use rusqlite::{ErrorCode, params};
use tokio::sync::watch;

use crate::db::{Db, Site, failed};
use crate::domain::DomainSpec;
use crate::engine::{
    Engine, Folder, Heads, Times, ending, here, read_back, read_home, read_lease, write_lease,
};
use crate::error::StoreError;
use crate::guard::Names;
use crate::lease::{self, Claim, Denied, Lease};
use crate::plan::Plans;
use crate::queue::Queue;
use crate::schema::{self, ARCA, ARCA_MIGRATIONS, Problem, number};
use crate::store::{
    FileStanding, Inner, Job, Lane, LeaseKeeper, OpenError, Opening, OpeningId, Store, Workers,
};
use crate::wait::Alarms;
use crate::witness::SecurityCap;

#[cfg(feature = "testkit")]
use crate::store::Whole;

/// How many snapshots are read at a time.
const READERS: usize = 3;

/// What an opening goes by.
pub(crate) struct Terms<'d> {
    /// Which home is opened. A file that is made is this one's.
    pub(crate) home: HomeId,
    pub(crate) floor: Option<Generation>,
    pub(crate) domains: &'d [DomainSpec],
    pub(crate) times: Arc<dyn Times>,
    /// How long a transaction may run.
    pub(crate) budget: Option<Duration>,
    /// Ten random bytes for each id it makes.
    pub(crate) random: fn() -> [u8; 10],
}

/// A home that is this opening's, before anyone has a handle to it.
pub(crate) struct Taken {
    claim: Claim,
    home: HomeId,
    standing: FileStanding,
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
            },
            Fault::Home(why) => why,
        }
    }
}

/// Why SQLite did not do a step of the opening.
fn stopped(step: &'static str) -> impl Fn(rusqlite::Error) -> OpenError {
    move |why| match why.sqlite_error_code() {
        Some(ErrorCode::DiskFull) => OpenError::Full,
        // Whoever is writing holds the home, or is taking it.
        Some(ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked) => OpenError::Held,
        _ => OpenError::Failed(failed(step, &why)),
    }
}

fn unwritable(why: std::io::Error) -> OpenError {
    match why.kind() {
        ErrorKind::StorageFull => OpenError::Full,
        _ => OpenError::Failed(StoreError::Unavailable),
    }
}

/// Opens the home in `folder`.
pub(crate) fn folder(folder: &Path, terms: &Terms<'_>) -> Result<Opening, Fault> {
    schema::ordered(terms.domains)?;
    private(folder)?;
    let path = folder.join("home.db");
    let folder = Folder {
        lock: made(&folder.join("lock"))?,
        held: Cell::new(false),
        journal: folder.join("home.db-wal"),
    };
    let locked = folder.hold();
    let names = Arc::new(Names::of(terms.domains));
    let look = if locked && !folder.journal.exists() {
        // Nobody has it open, and nothing is left to fold in. SQLite would
        // make a journal to read it, unless it is told so.
        Site::Still(&path)
    } else {
        Site::Snapshot(&path)
    };
    fit(&path, look, &names, terms, locked)?;

    if locked {
        made(&path)?;
    }
    let db = Db::open(Site::File(&path), names.clone()).map_err(stopped("open"))?;
    let taken = take(&db, terms, locked)?;
    let plans = Arc::new(ready(&db, terms, taken.claim)?);
    let mut readers = Vec::new();
    for _ in 0..READERS {
        let db = Db::open(Site::Snapshot(&path), names.clone()).map_err(stopped("open"))?;
        schema::views(&db, terms.domains).map_err(stopped("views"))?;
        readers.push(db);
    }
    let until = believed(&db)?;
    Ok(start(db, readers, folder, plans, taken, until, terms)?)
}

/// When this opening takes the home for lost, by the lease as it is in the
/// file: what came after it was written took time already.
fn believed(db: &Db) -> Result<u64, OpenError> {
    let lease = read_lease(db).and_then(|lease| read_back(lease.ok_or(())));
    lease.map(|lease| lease.until()).map_err(stopped("leases"))
}

/// Opens a home that is of this process alone, and gone with it. Whoever
/// asks for a transaction runs it.
#[cfg(feature = "testkit")]
pub(crate) fn memory(terms: &Terms<'_>) -> Result<Opening, Fault> {
    schema::ordered(terms.domains)?;
    let (engine, taken) = bench(terms, "")?;
    let heads = engine.heads.clone();
    let opening = engine.opening;
    let until = believed(&engine.db)?;
    let (closing, closed) = watch::channel(());
    let workers = Workers::Asker(Mutex::new(Some(Box::new(Whole {
        engine,
        _closing: closing,
    }))));
    Ok(given(opening, workers, heads, closed, taken, until, terms))
}

/// The connection of such a home. `rules` are statements run before its
/// domains' migrations.
#[cfg(feature = "testkit")]
pub(crate) fn bench(terms: &Terms<'_>, rules: &str) -> Result<(Engine, Taken), Fault> {
    let names = Arc::new(Names::of(terms.domains));
    let db = Db::open(Site::Memory, names).map_err(stopped("open"))?;
    db.batch(rules).map_err(stopped("open"))?;
    let taken = take(&db, terms, true)?;
    let plans = Arc::new(ready(&db, terms, taken.claim)?);
    let engine = Engine {
        db,
        plans,
        opening: OpeningId::next(),
        claim: taken.claim,
        times: terms.times.clone(),
        heads: Arc::default(),
        budget: terms.budget,
        folder: None,
        failures: RefCell::default(),
        wrote: Cell::default(),
        folding: Cell::default(),
        broken: RefCell::default(),
    };
    Ok((engine, taken))
}

/// Makes the home's folder, or fails unless the one that is there is this
/// user's and shut to every other.
fn private(folder: &Path) -> Result<(), OpenError> {
    match DirBuilder::new().mode(0o700).create(folder) {
        Err(why) if why.kind() == ErrorKind::AlreadyExists => {}
        made => made.map_err(unwritable)?,
    }
    let found = folder.metadata().map_err(unwritable)?;
    let own = found.uid() == rustix::process::geteuid().as_raw();
    if found.is_dir() && own && found.mode() & 0o077 == 0 {
        Ok(())
    } else {
        Err(OpenError::Failed(StoreError::Unavailable))
    }
}

/// The file at `path`, made if it is not there, for nobody else to open.
fn made(path: &Path) -> Result<std::fs::File, OpenError> {
    let mut open = OpenOptions::new();
    let open = open.read(true).write(true).create(true).truncate(false);
    open.mode(0o600).open(path).map_err(unwritable)
}

/// Fails unless the file may be opened, having written nothing: an opening
/// raises the generation, and one that did so on an old file would hide
/// that it is old.
fn fit(
    path: &Path,
    look: Site<'_>,
    names: &Arc<Names>,
    terms: &Terms<'_>,
    locked: bool,
) -> Result<(), OpenError> {
    let here = here(&*terms.times, locked);
    let empty = match path.metadata() {
        Ok(found) => found.len() == 0,
        Err(why) if why.kind() == ErrorKind::NotFound => true,
        Err(why) => return Err(unwritable(why)),
    };
    if empty {
        lease::admit(None, terms.floor, false, &here)?;
        return Ok(());
    }
    let db = Db::open(look, names.clone()).map_err(stopped("open"))?;
    let found = found(&db)?;
    let (row, restored) = match &found {
        Some((lease, marker)) => (Some(lease), marker.is_some()),
        None => (None, false),
    };
    lease::admit(row, terms.floor, restored, &here)?;
    if found.is_some() {
        known(&db, terms)?;
    }
    Ok(())
}

fn known(db: &Db, terms: &Terms<'_>) -> Result<(), OpenError> {
    let strange = schema::unknown(db, terms.domains).map_err(stopped("migrations"))?;
    match strange {
        Some((domain, name)) => Err(OpenError::UnknownMigration { domain, name }),
        None => Ok(()),
    }
}

/// The lease of the file, and the restore it declares. A file with nothing
/// in it has neither, and one with other tables than a home's is none.
fn found(db: &Db) -> Result<Option<(Lease, Option<RestoreId>)>, OpenError> {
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
    let marker = db.row(
        "SELECT restore_marker FROM server_meta WHERE id = 1",
        [],
        |row| {
            let marker: Option<String> = row.get(0)?;
            read_back(marker.map(|text| RestoreId::parse(&text)).transpose())
        },
    );
    let lease = lease.map_err(stopped("leases"))?;
    Ok(Some((
        lease,
        marker.map_err(stopped("server_meta"))?.flatten(),
    )))
}

/// Takes the home in one commit: Arca's tables where there are none, and
/// the lease on a generation past every one that was served.
fn take(db: &Db, terms: &Terms<'_>, locked: bool) -> Result<Taken, OpenError> {
    db.run("BEGIN IMMEDIATE", []).map_err(stopped("begin"))?;
    let taken = take_open(db, terms, locked).and_then(|taken| {
        db.run("COMMIT", []).map_err(stopped("commit"))?;
        Ok(taken)
    });
    if taken.is_err() && db.in_transaction() {
        let _ = db.run("ROLLBACK", []);
    }
    taken
}

fn take_open(db: &Db, terms: &Terms<'_>, locked: bool) -> Result<Taken, OpenError> {
    let here = here(&*terms.times, locked);
    // Read again: another opening may have come first.
    let found = found(db)?;
    let (row, marker) = match &found {
        Some((lease, marker)) => (Some(lease), *marker),
        None => (None, None),
    };
    let generation = lease::admit(row, terms.floor, marker.is_some(), &here)?;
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
    let home = read_home(db).and_then(|home| read_back(home.ok_or(())));
    let home = home.map_err(stopped("server_meta"))?;
    // Refused before its generation is raised: nothing of it is written.
    if home != terms.home {
        return Err(OpenError::AnotherHome);
    }
    let claim = Claim {
        activation: Activation::mint(here.wall_ms, (terms.random)()),
        generation,
    };
    let lease = ending(Lease::taken(row, claim, &here));
    let written = lease.and_then(|lease| write_lease(db, &lease));
    written.map_err(stopped("leases"))?;
    Ok(Taken {
        claim,
        home,
        standing: match (found, marker) {
            (_, Some(id)) => FileStanding::RestoreDeclared(id),
            (Some(_), None) => FileStanding::Continued,
            (None, None) => FileStanding::Fresh,
        },
    })
}

/// Brings the file to this release and finds every statement of it fit to
/// run.
fn ready(db: &Db, terms: &Terms<'_>, claim: Claim) -> Result<Plans, Fault> {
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
            let ran = schema::migrate(db, migration, terms.times.wall().0);
            ran.map_err(|why| match why.sqlite_error_code() {
                Some(ErrorCode::DiskFull) => Fault::Home(OpenError::Full),
                _ => Fault::Domain(Problem::new(name, why)),
            })
        })?;
    }
    schema::check(db, terms.domains)?;
    held(db, terms, claim, |db| Ok(schema::index(db, terms.domains)?))?;
    schema::views(db, terms.domains).map_err(stopped("views"))?;
    let plans = Plans::compile(db, terms.domains)?;
    match schema::whole(db).map_err(stopped("quick_check"))? {
        Ok(()) => Ok(plans),
        Err(statement) => Err(OpenError::Failed(StoreError::Corrupt { statement }).into()),
    }
}

/// Runs a step of an opening that already holds the home, and holds it for
/// as long again. No other can take it while the step runs, however long
/// that is.
fn held(
    db: &Db,
    terms: &Terms<'_>,
    claim: Claim,
    step: impl FnOnce(&Db) -> Result<(), Fault>,
) -> Result<(), Fault> {
    let lease = || read_lease(db).and_then(|lease| read_back(lease.ok_or(())));
    db.run("BEGIN IMMEDIATE", []).map_err(stopped("begin"))?;
    let done = lease().map_err(stopped("leases")).map_err(Fault::Home);
    let done = done.and_then(|lease| {
        if !lease.held_by(claim, terms.times.boot_ms()) {
            return Err(OpenError::Held.into());
        }
        step(db)?;
        let lease = ending(lease.renewed(&here(&*terms.times, false)));
        let written = lease.and_then(|lease| write_lease(db, &lease));
        written.map_err(stopped("leases"))?;
        db.run("COMMIT", []).map_err(stopped("commit"))?;
        Ok(())
    });
    if done.is_err() && db.in_transaction() {
        let _ = db.run("ROLLBACK", []);
    }
    done
}

/// Starts the threads that have the connections.
fn start(
    db: Db,
    readers: Vec<Db>,
    folder: Folder,
    plans: Arc<Plans>,
    taken: Taken,
    until: u64,
    terms: &Terms<'_>,
) -> Result<Opening, OpenError> {
    let opening = OpeningId::next();
    let heads = Arc::new(Heads::default());
    let engine = |db, folder: Option<Folder>| Engine {
        db,
        plans: plans.clone(),
        opening,
        claim: taken.claim,
        times: terms.times.clone(),
        heads: heads.clone(),
        budget: terms.budget,
        folder,
        failures: RefCell::default(),
        wrote: Cell::default(),
        folding: Cell::default(),
        broken: RefCell::default(),
    };
    let writer = Arc::new(Queue::<Job>::default());
    let reading = Arc::new(Queue::<Job>::default());
    let spawn = |name: &str, work: Box<dyn FnOnce() + Send>| {
        let thread = thread::Builder::new().name(name.to_owned());
        thread.spawn(work).map_err(unwritable)
    };
    let mut threads = Vec::new();
    for db in readers {
        let (engine, jobs) = (engine(db, None), reading.clone());
        let work = move || serve(&jobs, &engine);
        threads.push(spawn("arca-reader", Box::new(work))?);
    }
    let (closing, closed) = watch::channel(());
    let (engine, jobs, reads) = (engine(db, Some(folder)), writer.clone(), reading.clone());
    let work = move || {
        serve(&jobs, &engine);
        // The last to close folds the journal into the file, and only the
        // writer can. The lock goes with the engine, after both.
        reads.close();
        for reader in threads {
            let _ = reader.join();
        }
        drop(engine);
        drop(closing);
    };
    spawn("arca-writer", Box::new(work))?;
    let workers = Workers::Threads { writer, reading };
    Ok(given(opening, workers, heads, closed, taken, until, terms))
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
    }
}

/// The handles to a home that is open.
fn given(
    opening: OpeningId,
    workers: Workers,
    heads: Arc<Heads>,
    closed: watch::Receiver<()>,
    taken: Taken,
    until: u64,
    terms: &Terms<'_>,
) -> Opening {
    let store = Store::new(Inner {
        home: taken.home,
        claim: taken.claim,
        times: terms.times.clone(),
        heads,
        workers,
        alarms: Alarms::default(),
        closed,
    });
    Opening {
        lease: LeaseKeeper {
            store: store.clone(),
            until,
        },
        store,
        cap: SecurityCap::of(opening),
        standing: taken.standing,
    }
}

#[cfg(all(test, feature = "testkit"))]
mod tests {
    use std::sync::atomic::{AtomicU64, Ordering};

    use super::*;
    use crate::store::WallTime;

    /// A machine on which every look at the clock takes a tenth of a
    /// second.
    struct Slow(AtomicU64);

    impl Times for Slow {
        fn wall(&self) -> WallTime {
            WallTime(1)
        }

        fn boot_ms(&self) -> u64 {
            self.0.fetch_add(100, Ordering::Relaxed)
        }

        fn boot_id(&self) -> &str {
            "slow"
        }
    }

    #[tokio::test]
    async fn an_opening_believes_in_its_lease_as_long_as_the_file_says() {
        let times = Arc::new(Slow(AtomicU64::new(0)));
        let terms = Terms {
            home: HomeId::mint([0; 10]),
            floor: None,
            domains: &[],
            times: times.clone(),
            budget: None,
            random: || [0; 10],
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
