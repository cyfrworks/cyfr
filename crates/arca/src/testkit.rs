// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home for a test: its transactions run and its witnesses are minted,
//! with no file behind them.

mod bench;
mod sources;
mod storage;

use std::marker::PhantomData;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prima::{
    AthanorId, Generation, HomeId, Mark, PersonId, Refusal, RestoreId, Revision, ScopeId, Seq,
    SharedThreadId,
};

use crate::aside::{self, Holder};
use crate::domain::{DomainSpec, Statements, TableScope};
use crate::engine::{Machine, is_only_slow};
use crate::error::StoreError;
use crate::event::{Consumer, ConsumerSpec, Delivered, Delivery, OutboxRecord, Reaction};
use crate::log::Log;
use crate::open::{self, Terms};
use crate::points::ending;
use crate::replica::{Pace, Replica};
use crate::reserve::Marks;
use crate::store::{BUDGET, OpenError, Opening, Store, WallTime, Workers};
use crate::tx::{Tx, WriteTx};
use crate::witness::{AthanorGrant, SeatCheck, SecurityCap, StandingRev};

pub use crate::points::Point;
pub use storage::{Asked, Fault, Storage};

/// When a test's clock starts.
pub const EPOCH: WallTime = WallTime(1_789_305_249_602);

/// What a test's home keeps free on the disk of its machine: with less than
/// this it is depleted, and with twice as much it takes on more again.
pub const MARK: u64 = 64 * 1024;
/// How much of what its reserve gives back is for taking authority away alone.
pub const KEPT: u64 = MARK / 2;
/// The most that one write takes of it after a look at the disk.
pub const WRITE: u64 = MARK / 8;

/// A machine whose clocks a test moves by hand, and whose disk it fills.
#[derive(Clone)]
pub struct Clock(Arc<Hands>);

struct Hands {
    wall: AtomicU64,
    /// Since the machine started. A home's lease goes by it.
    boot: AtomicU64,
    free: AtomicU64,
    /// A folder that is all there is on the disk, and how much that holds.
    disk: Mutex<Option<(PathBuf, u64)>>,
    /// How often the machine was started again.
    starts: AtomicUsize,
}

/// What each start of the machine is called.
const STARTS: [&str; 2] = ["a test's machine", "a test's machine, started again"];

impl Clock {
    pub fn now(&self) -> WallTime {
        WallTime(self.0.wall.load(Ordering::Relaxed))
    }

    /// Sets the clock on the wall forward. A home keeps its lease.
    pub fn advance_ms(&self, ms: u64) {
        self.0.wall.fetch_add(ms, Ordering::Relaxed);
    }

    /// Sets the clock on the wall back, as one that was fast is corrected.
    pub fn set_back_ms(&self, ms: u64) {
        self.0.wall.fetch_sub(ms, Ordering::Relaxed);
    }

    /// Lets the time pass, awake or asleep: a lease nobody renews runs out.
    pub fn pass_ms(&self, ms: u64) {
        self.advance_ms(ms);
        self.0.boot.fetch_add(ms, Ordering::Relaxed);
    }

    /// Has it be another machine, or the same one started again: its boot is
    /// another than the one before, and no time has passed.
    pub fn start_again(&self) {
        self.0.starts.fetch_add(1, Ordering::Relaxed);
    }

    /// Leaves this much of the disk free. A home learns of it at its next
    /// look (`look_at_disk`).
    pub fn leave_free(&self, bytes: u64) {
        self.0.free.store(bytes, Ordering::Relaxed);
    }

    /// Has the disk hold so many `bytes` and nothing beside what is in `folder`:
    /// what is free is what those files leave of it from here on.
    pub fn holds(&self, folder: &Path, bytes: u64) {
        let disk = (folder.to_owned(), bytes);
        *self.0.disk.lock().unwrap_or_else(PoisonError::into_inner) = Some(disk);
    }
}

impl Machine for Clock {
    fn wall(&self) -> WallTime {
        self.now()
    }

    fn boot_ms(&self) -> u64 {
        self.0.boot.load(Ordering::Relaxed)
    }

    fn boot_id(&self) -> &str {
        STARTS[self.0.starts.load(Ordering::Relaxed) % STARTS.len()]
    }

    fn free(&self, _folder: &Path) -> std::io::Result<u64> {
        let disk = self.0.disk.lock().unwrap_or_else(PoisonError::into_inner);
        let Some((folder, bytes)) = &*disk else {
            return Ok(self.0.free.load(Ordering::Relaxed));
        };
        let mut taken = 0;
        for file in std::fs::read_dir(folder)? {
            taken += file?.metadata()?.len();
        }
        Ok(bytes.saturating_sub(taken))
    }
}

pub fn clock() -> Clock {
    Clock(Arc::new(Hands {
        wall: AtomicU64::new(EPOCH.0),
        boot: AtomicU64::new(0),
        free: AtomicU64::new(1 << 40),
        disk: Mutex::default(),
        starts: AtomicUsize::new(0),
    }))
}

/// Ten bytes no other opening of the same home has, though the clock show the
/// same. They are the same in every test's fresh home.
fn of_its_generation(generation: Option<Generation>) -> [u8; 10] {
    let mut bytes = [0; 10];
    let generation = generation.map_or(0, Generation::get);
    bytes[2..].copy_from_slice(&generation.to_be_bytes());
    bytes
}

/// The home each of these opens, but for one that a test names another for.
pub fn home() -> HomeId {
    HomeId::mint([0; 10])
}

fn terms<'d>(clock: &Clock, floor: Option<Mark>, domains: &'d [DomainSpec]) -> Terms<'d> {
    Terms {
        home: home(),
        floor,
        domains,
        machine: Arc::new(clock.clone()),
        // A test on a busy machine is slow and not wrong. One that says how
        // long it needs has that long.
        budget: None,
        random: of_its_generation,
        marks: Marks {
            mark: MARK,
            reserve: MARK,
            kept: KEPT,
            write: WRITE,
        },
        serves: true,
        replica: None,
        pace: Pace::HOME,
    }
}

/// A fresh home on `clock`, of no domain.
pub fn opening(clock: &Clock) -> Opening {
    opening_with_domains(clock, &[])
}

/// A fresh home on `clock`, with the tables of `domains`, which are in
/// layer order: `&[sanctum::DOMAIN, compendium::DOMAIN]`. Its statements
/// and its rules are those of the home `Store::open` gives. Its rows are in
/// memory, and each transaction is run to its end as it is first polled, by
/// whoever polls it.
///
/// Domains that no home opens with fail the test, which says why.
pub fn opening_with_domains(clock: &Clock, domains: &[DomainSpec]) -> Opening {
    opening_of(home(), clock, domains)
}

/// The same of the home `home`, for a test that has more than one.
pub fn opening_of(home: HomeId, clock: &Clock, domains: &[DomainSpec]) -> Opening {
    let terms = Terms {
        home,
        ..terms(clock, None, domains)
    };
    match open::memory(&terms) {
        Ok(opening) => opening,
        Err(fault) => panic!("{}", told(&fault)),
    }
}

/// Why a home of `domains` does not open, if it does not: what it is about,
/// and what is wrong with it.
pub fn unfit(domains: &[DomainSpec]) -> Option<String> {
    let opened = open::memory(&terms(&clock(), None, domains));
    opened.err().map(|fault| told(&fault))
}

fn told(fault: &open::Fault) -> String {
    match fault {
        open::Fault::Domain(problem) => format!("{}: {}", problem.of, problem.why),
        open::Fault::Home(why) => format!("the home does not open: {why:?}"),
    }
}

/// The home in `folder`, as `Store::open` opens it, on `clock`. `floor` is the
/// last opening that is known of, and nothing is of any reduction.
pub fn opening_in(
    folder: &Path,
    floor: Option<Generation>,
    domains: &[DomainSpec],
    clock: &Clock,
) -> Result<Opening, OpenError> {
    opening_past(folder, floor.map(Mark::of), domains, clock)
}

/// The same of a home that is known to have come as far as `floor`.
pub fn opening_past(
    folder: &Path,
    floor: Option<Mark>,
    domains: &[DomainSpec],
    clock: &Clock,
) -> Result<Opening, OpenError> {
    Ok(open::folder(folder, &terms(clock, floor, domains))?)
}

/// The same of a home that keeps as much of its disk free as `Store::open` has one
/// do.
pub fn opening_with_its_reserve(
    folder: &Path,
    domains: &[DomainSpec],
    clock: &Clock,
) -> Result<Opening, OpenError> {
    let terms = Terms {
        marks: Marks::HOME,
        ..terms(clock, None, domains)
    };
    Ok(open::folder(folder, &terms)?)
}

/// The home in `folder` as `Store::open_aside` opens it, on `clock`.
pub fn opening_aside(
    folder: &Path,
    domains: &[DomainSpec],
    clock: &Clock,
) -> Result<Opening, OpenError> {
    let terms = Terms {
        serves: false,
        ..terms(clock, None, domains)
    };
    Ok(open::folder(folder, &terms)?)
}

/// The home in `folder` as `Store::open` opens one that is kept in object
/// storage as well, on `clock`. Everything it does by itself it does at once
/// and again soon, by the time there is and not by the clock.
pub fn opening_claimed(
    folder: &Path,
    floor: Option<Mark>,
    domains: &[DomainSpec],
    clock: &Clock,
    replica: &Replica,
) -> Result<Opening, OpenError> {
    let terms = Terms {
        replica: Some(replica.clone()),
        pace: PACE,
        ..terms(clock, floor, domains)
    };
    Ok(open::folder(folder, &terms)?)
}

/// The same as `Store::open_aside` opens it.
pub fn opening_claimed_aside(
    folder: &Path,
    floor: Option<Mark>,
    domains: &[DomainSpec],
    clock: &Clock,
    replica: &Replica,
) -> Result<Opening, OpenError> {
    let terms = Terms {
        replica: Some(replica.clone()),
        pace: PACE,
        serves: false,
        ..terms(clock, floor, domains)
    };
    Ok(open::folder(folder, &terms)?)
}

const PACE: Pace = Pace {
    ship: Duration::from_millis(2),
    beat: Duration::from_millis(10),
    again: Duration::from_millis(5),
    look: Duration::from_millis(20),
};

/// Whether all that `store` committed before this is acknowledged by object
/// storage within `wait`.
pub fn is_shipped(store: &Store, wait: Duration) -> bool {
    let replica = store.0.replica.as_ref().expect("the home is kept there");
    replica.ships(wait)
}

/// How many transactions `store` committed, of a home that is kept in object
/// storage as well.
pub fn committed(store: &Store) -> u64 {
    let replica = store.0.replica.as_ref().expect("the home is kept there");
    replica.standing.made()
}

/// Whether the first `committed` of them are acknowledged there. It only
/// looks: nothing is sent for it.
pub fn is_there(store: &Store, committed: u64) -> bool {
    let replica = store.0.replica.as_ref().expect("the home is kept there");
    replica.standing.has(committed)
}

/// Gives every transaction of `store` from here on the time one has in a home
/// that is served, and no more: a statement of it that still runs a quarter
/// of a second after it began is stopped, and it is at its end by two. It is
/// for the few tests that say of their home what those times are there for: a
/// machine that is busy enough fails them.
pub fn keeps_time(store: &Store) {
    let Workers::Asker(held) = &*store.0.workers else {
        panic!("it is a home of `opening_with_domains`")
    };
    let mut held = held.lock().unwrap_or_else(PoisonError::into_inner);
    held.as_mut().expect("the home is open").engine.budget = Some(BUDGET);
}

/// Has each statement of `store` take `by` longer from here on, as on a
/// machine that is slow all through: a transaction of many is late by many
/// times as much, and no statement of it by more than `by`.
pub fn slows(store: &Store, by: Duration) {
    let Workers::Asker(held) = &*store.0.workers else {
        panic!("it is a home of `opening_with_domains`")
    };
    let held = held.lock().unwrap_or_else(PoisonError::into_inner);
    held.as_ref().expect("the home is open").engine.slow.set(by);
}

/// Has `store` say what it says of the home's log to `sink` from here on, a
/// line at a time, as it says it to the process's standard error elsewhere.
pub fn says_to(store: &Store, sink: impl std::io::Write + Send + 'static) {
    let Workers::Asker(held) = &*store.0.workers else {
        panic!("it is a home of `opening_with_domains`")
    };
    let mut held = held.lock().unwrap_or_else(PoisonError::into_inner);
    held.as_mut().expect("the home is open").engine.log = Log::to(sink);
}

/// What a program `said` but that a transaction of its store was slow: it took
/// longer than it had and did all it was to, as on a disk that is busy. It is
/// for a test that holds a program to what it says, or to saying nothing. Each
/// line that is left out is in the test's own output.
pub fn besides_slowness(said: &str) -> String {
    let lines = said.split_inclusive('\n');
    let (slow, others): (Vec<_>, Vec<_>) =
        lines.partition(|line| is_only_slow(line.trim_end_matches('\n')));
    slow.iter().for_each(|line| eprint!("{line}"));
    others.concat()
}

/// Which transaction of a store runs past its time: the one after so many
/// others. Clones are one.
#[derive(Clone, Default)]
pub(crate) struct RunsOver(Arc<Mutex<Option<usize>>>);

impl RunsOver {
    fn left(&self) -> MutexGuard<'_, Option<usize>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// What a transaction did that comes to its end, unless it is the one.
    pub(crate) fn passes<T>(&self, done: T) -> Result<T, StoreError> {
        let mut left = self.left();
        match left.take() {
            Some(0) => Err(StoreError::Timeout),
            others => {
                *left = others.map(|others| others - 1);
                Ok(done)
            }
        }
    }
}

/// Has one transaction that `store` is asked for from here on run past its time,
/// the one after `others`. All it does is done, and is undone.
pub fn runs_over(store: &Store, others: usize) {
    *store.0.runs_over.left() = Some(others);
}

/// Whether that transaction is still to come. None is after this.
pub fn none_ran_over(store: &Store) -> bool {
    store.0.runs_over.left().take().is_some()
}

/// Answers once every file of the home is closed, which it is some time after
/// nobody has `store` or any other handle to it.
pub fn closed(store: &Store) -> impl Future<Output = ()> + use<> {
    let mut closed = store.0.closed.clone();
    async move { while closed.changed().await.is_ok() {} }
}

/// `Store::holder`, on `clock`.
pub fn holder_in(folder: &Path, clock: &Clock) -> Result<Option<Holder>, OpenError> {
    aside::holder(folder, &terms(clock, None, &[]))
}

/// `Store::declare_restore`, on `clock`.
pub fn declare_restore_in(
    folder: &Path,
    domains: &[DomainSpec],
    clock: &Clock,
) -> Result<RestoreId, OpenError> {
    aside::declare(folder, &terms(clock, None, domains))
}

/// `Store::check`, on `clock`.
pub fn check_in(folder: &Path, domains: &[DomainSpec], clock: &Clock) -> Result<(), OpenError> {
    Ok(aside::check(folder, &terms(clock, None, domains))?)
}

/// One connection of a home of `domains`, for a test of Arca's own.
#[cfg(test)]
pub(crate) fn bench(clock: &Clock, domains: &[DomainSpec]) -> crate::engine::Engine {
    match open::bench(&terms(clock, None, domains), "") {
        Ok((engine, _)) => engine,
        Err(fault) => panic!("{}", told(&fault)),
    }
}

/// Writes to the file of the home in `folder` as nothing of CYFR's does,
/// for a test of what an opening makes of it.
pub fn by_hand(folder: &Path, sql: &str) {
    let file = rusqlite::Connection::open(folder.join("home.db"));
    let written = file.and_then(|file| file.execute_batch(sql));
    written.expect("the file is a home's");
}

/// What the file of the home in `folder` answers `sql` with, each value of a
/// row by its column's name and as SQLite writes it: for a test that holds
/// every column of a table to what it should be.
pub fn read_by_hand(folder: &Path, sql: &str) -> Vec<Vec<(String, String)>> {
    let file = rusqlite::Connection::open(folder.join("home.db")).expect("the file is a home's");
    let mut asked = file.prepare(sql).expect("the file has what it names");
    let names: Vec<_> = asked.column_names().map(str::to_owned).collect();
    let rows = asked.query_map([], |row| {
        let value = |(at, name): (usize, &String)| {
            use rusqlite::types::ValueRef;
            let value = match row.get_ref(at)? {
                ValueRef::Null => "NULL".to_owned(),
                ValueRef::Integer(value) => value.to_string(),
                ValueRef::Real(value) => value.to_string(),
                ValueRef::Text(bytes) | ValueRef::Blob(bytes) => {
                    String::from_utf8_lossy(bytes).into_owned()
                }
            };
            Ok((name.clone(), value))
        };
        names.iter().enumerate().map(value).collect()
    });
    let rows: rusqlite::Result<Vec<_>> = rows.and_then(Iterator::collect);
    rows.expect("the file is a home's")
}

/// Has the home look at its disk, as it does every few seconds by itself.
pub fn look_at_disk(store: &Store) {
    let workers = &store.0.workers;
    store.0.reserve.look(&|change| workers.fenced(change));
}

/// Has a home of `opening_with_domains` declare the restore `id`, as a file
/// does that was put back from a snapshot.
pub fn declare_restore(store: &Store, id: RestoreId) {
    let Workers::Asker(held) = &*store.0.workers else {
        panic!("a home in a folder is written `by_hand` before it is opened");
    };
    let held = held.lock().unwrap_or_else(PoisonError::into_inner);
    let engine = &held.as_ref().expect("the home is open").engine;
    let declares = "UPDATE server_meta SET restore_marker = ? WHERE id = 1";
    let declared = engine.db.run(declares, [id.to_string()]);
    declared.expect("a home has the row");
}

/// Ends this process, as a kill does, right before the change `point` or
/// right after it, once it went past there `passes` times. Nothing of it is
/// run after: no destructor, and no other thread.
pub fn die_at(point: Point, after: bool, passes: u32) {
    ending::set(point, after, passes);
}

/// Writes down in `changes` each change that this process makes of a home's
/// folder from here on, once it is made: a line has its place in
/// `Point::ALL`.
pub fn note_changes(changes: std::fs::File) {
    ending::note(changes);
}

/// The store alone, for a test that needs no Sanctum.
pub fn store() -> Store {
    opening(&clock()).store
}

const REV: StandingRev = StandingRev(Revision(1));

/// A grant of `athanor` in `tx`.
pub fn athanor<'x>(tx: &impl Tx<'x>, athanor: AthanorId) -> AthanorGrant<'x> {
    AthanorGrant::mint(&SecurityCap::of(tx.opening()), tx, athanor, REV)
}

/// `person`'s seat in `thread`, in `tx`.
pub fn seated<'x>(tx: &impl Tx<'x>, thread: SharedThreadId, person: PersonId) -> SeatCheck<'x> {
    SeatCheck::mint(&SecurityCap::of(tx.opening()), tx, thread, person, REV)
}

/// `record` as its consumer is handed it in `tx`: the one after all that the
/// home has.
pub fn delivered<'x>(
    tx: &WriteTx<'x>,
    scope: Option<ScopeId>,
    record: OutboxRecord,
) -> Delivered<'x> {
    let last = tx
        .engine()
        .last_record()
        .unwrap_or_else(|why| panic!("{why:?}"));
    Delivered::of(tx, Seq(last.0 + 1), scope, record)
}

/// `C`, which fails at whatever it is handed.
struct Failing<C>(PhantomData<fn() -> C>);

impl<C: Consumer> Consumer for Failing<C> {
    type Domain = C::Domain;
    const SPEC: ConsumerSpec = C::SPEC;
    const REDUCES_AUTHORITY: bool = C::REDUCES_AUTHORITY;

    fn react<'x>(&self, _: &WriteTx<'x>, _: &Delivered<'x>) -> Result<Reaction, Refusal> {
        Err(StoreError::Internal.into())
    }
}

/// Has `C` give up on the next record it is owed, and answers which that is.
pub async fn gives_up<C: Consumer>(store: &Store) -> Seq {
    let failing = Arc::new(Failing::<C>(PhantomData));
    loop {
        match store.deliver(&failing).await {
            Ok(Delivery::Failed(..)) => {}
            Ok(Delivery::Parked(seq)) => return seq,
            other => panic!("it is owed none that it could give up on: {other:?}"),
        }
    }
}

/// Fails unless `C`'s two tables are its domain's own, and the home's.
pub fn check_consumer<C: Consumer>() {
    use crate::domain::Domain as _;
    for name in [C::SPEC.cursors, C::SPEC.parked] {
        let table = C::Domain::TABLES.iter().find(|table| table.name == name);
        assert_eq!(
            table.map(|table| table.scope),
            Some(TableScope::Home),
            "{} keeps its place in {name}",
            C::SPEC.name
        );
    }
    assert!(
        !C::SPEC.subscribes.is_empty(),
        "{} hears nothing",
        C::SPEC.name
    );
}

/// Fails unless a home opens with `D`, whichever lower domains it has, and
/// no statement of `D` can tell whether anyone else is in it.
///
/// Every statement `D` declared is run in one scope of a home that has two
/// athanors and two shared threads, all with the same rows, and again in the
/// same scope of a home that has no other. Both must come to the same, and
/// the others' rows stay as they were. Then the scope is purged. And each
/// tenant's table says what the words in it were written from, or why it need
/// not (`Domain::SOURCES`).
pub fn check<D: Statements>() {
    check_above::<D>(&[]);
}

/// The same for a domain whose statements read what domains below it export:
/// `below` are those, in layer order, and all they come after.
pub fn check_above<D: Statements>(below: &[DomainSpec]) {
    let said = sources::Said {
        tables: D::TABLES,
        sources: D::SOURCES,
        sourceless: D::SOURCELESS,
        statements: D::ALL,
    };
    let domains: Vec<_> = below
        .iter()
        .copied()
        .chain([DomainSpec::of::<D>()])
        .collect();
    let home = bench::opens(&domains).unwrap_or_else(|why| panic!("{why}"));
    let holds = |table: &str, column: &str| {
        sources::holds_sources(&home.db, table, column).expect("the table is there")
    };
    if let Err(why) = sources::are_said(&said, holds) {
        panic!("{why}");
    }
    if let Err(why) = bench::compare(below, DomainSpec::of::<D>(), "") {
        panic!("{why}");
    }
}
