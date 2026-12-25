// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home for a test: its transactions run and its witnesses are minted,
//! with no file behind them.

mod bench;

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use prima::{AthanorId, Generation, HomeId, PersonId, Revision, ScopeId, Seq, SharedThreadId};

use crate::domain::{DomainSpec, Statements, TableScope};
use crate::engine::Times;
use crate::event::{Consumer, Delivered, OutboxRecord};
use crate::open::{self, Fault, Terms};
use crate::store::{OpenError, Opening, Store, WallTime};
use crate::tx::{Tx, WriteTx};
use crate::witness::{Access, AthanorGrant, SeatCheck, SecurityCap, StandingRev};

/// When a test's clock starts.
pub const EPOCH: WallTime = WallTime(1_789_305_249_602);

/// A clock a test moves by hand.
#[derive(Clone)]
pub struct Clock(Arc<Hands>);

struct Hands {
    wall: AtomicU64,
    /// Since the machine started. A home's lease goes by it.
    boot: AtomicU64,
}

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
}

impl Times for Clock {
    fn wall(&self) -> WallTime {
        self.now()
    }

    fn boot_ms(&self) -> u64 {
        self.0.boot.load(Ordering::Relaxed)
    }

    fn boot_id(&self) -> &str {
        "a test's machine"
    }
}

pub fn clock() -> Clock {
    Clock(Arc::new(Hands {
        wall: AtomicU64::new(EPOCH.0),
        boot: AtomicU64::new(0),
    }))
}

fn terms<'d>(clock: &Clock, floor: Option<Generation>, domains: &'d [DomainSpec]) -> Terms<'d> {
    Terms {
        home: HomeId::mint([0; 10]),
        floor,
        domains,
        times: Arc::new(clock.clone()),
        // A test on a busy machine is slow and not wrong.
        budget: None,
        random: || [0; 10],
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
    match open::memory(&terms(clock, None, domains)) {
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

fn told(fault: &Fault) -> String {
    match fault {
        Fault::Domain(problem) => format!("{}: {}", problem.of, problem.why),
        Fault::Home(why) => format!("the home does not open: {why:?}"),
    }
}

/// The home in `folder`, as `Store::open` opens it, on `clock`.
pub fn opening_in(
    folder: &Path,
    floor: Option<Generation>,
    domains: &[DomainSpec],
    clock: &Clock,
) -> Result<Opening, OpenError> {
    Ok(open::folder(folder, &terms(clock, floor, domains))?)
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

/// The store alone, for a test that needs no Sanctum.
pub fn store() -> Store {
    opening(&clock()).store
}

const REV: StandingRev = StandingRev(Revision(1));

/// A grant of `athanor` in `tx`.
pub fn athanor<'x>(tx: &impl Tx<'x>, athanor: AthanorId) -> AthanorGrant<'x> {
    AthanorGrant::mint(
        &SecurityCap::of(tx.opening()),
        tx,
        athanor,
        Access::Own,
        REV,
    )
}

/// `person`'s seat in `thread`, in `tx`.
pub fn seated<'x>(tx: &impl Tx<'x>, thread: SharedThreadId, person: PersonId) -> SeatCheck<'x> {
    SeatCheck::mint(&SecurityCap::of(tx.opening()), tx, thread, person, REV)
}

/// `record` as its consumer is handed it in `tx`: the home's first.
pub fn delivered<'x>(
    tx: &WriteTx<'x>,
    scope: Option<ScopeId>,
    record: OutboxRecord,
) -> Delivered<'x> {
    Delivered::of(tx, Seq(1), scope, record)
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
/// the others' rows stay as they were. Then the scope is purged.
pub fn check<D: Statements>() {
    if let Err(why) = bench::compare(DomainSpec::of::<D>(), "") {
        panic!("{why}");
    }
}
