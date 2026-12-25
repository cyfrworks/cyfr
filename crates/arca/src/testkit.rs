// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home for a test: its transactions run and its witnesses are minted,
//! with no file behind them.

use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

use prima::{Activation, AthanorId, Generation, HomeId, PersonId, Revision, SharedThreadId};

use crate::domain::{Shape, Statements};
use crate::store::{FileStanding, Inner, LeaseKeeper, Opening, Store, WallTime};
use crate::tx::Tx;
use crate::witness::{Access, AthanorGrant, SeatCheck, SecurityCap, StandingRev};

/// When a test's clock starts.
pub const EPOCH: WallTime = WallTime(1_789_305_249_602);

/// A clock a test moves by hand.
#[derive(Clone)]
pub struct Clock(std::sync::Arc<AtomicU64>);

impl Clock {
    pub fn now(&self) -> WallTime {
        WallTime(self.0.load(Ordering::Relaxed))
    }

    pub fn advance_ms(&self, ms: u64) {
        self.0.fetch_add(ms, Ordering::Relaxed);
    }
}

pub fn clock() -> Clock {
    Clock(std::sync::Arc::new(AtomicU64::new(EPOCH.0)))
}

/// A fresh home on `clock`.
pub fn opening(clock: &Clock) -> Opening {
    let clock = clock.clone();
    let store = Store::new(Inner {
        home: HomeId::mint([0; 10]),
        activation: Activation::mint(EPOCH.0, [0; 10]),
        generation: Generation::FIRST,
        now: Box::new(move || clock.now()),
        heads: Mutex::new(HashMap::new()),
    });
    Opening {
        store,
        cap: SecurityCap::new(),
        lease: LeaseKeeper { _private: () },
        standing: FileStanding::Fresh,
    }
}

/// The store alone, for a test that needs no Sanctum.
pub fn store() -> Store {
    opening(&clock()).store
}

const REV: StandingRev = StandingRev(Revision(1));

/// A grant of `athanor` in `tx`.
pub fn athanor<'x>(tx: &impl Tx<'x>, athanor: AthanorId) -> AthanorGrant<'x> {
    AthanorGrant::mint(&SecurityCap::new(), tx, athanor, Access::Own, REV)
}

/// `person`'s seat in `thread`, in `tx`.
pub fn seated<'x>(tx: &impl Tx<'x>, thread: SharedThreadId, person: PersonId) -> SeatCheck<'x> {
    SeatCheck::mint(&SecurityCap::new(), tx, thread, person, REV)
}

/// Fails unless every table of `D` begins with its prefix, every column and
/// index it declares is of a table of its own, and every statement that
/// writes names one too.
pub fn check<D: Statements>() {
    let owned = |name: &str| D::TABLES.iter().any(|table| table.name == name);
    for table in D::TABLES {
        assert!(
            table.name.starts_with(D::PREFIX),
            "{} is not {}'s",
            table.name,
            D::PREFIX
        );
    }
    for (table, column) in D::BLOBS {
        assert!(
            owned(table),
            "{table}.{column} is of no table of {}",
            D::PREFIX
        );
    }
    for index in D::SEARCH {
        assert!(
            index.name.starts_with(D::PREFIX),
            "{} is not {}'s",
            index.name,
            D::PREFIX
        );
        assert!(
            owned(index.table),
            "{} is over no table of {}",
            index.name,
            D::PREFIX
        );
    }
    for statement in D::ALL {
        let named = match statement.shape {
            Shape::Query { .. } => continue,
            Shape::Search { index, .. } => D::SEARCH.iter().any(|it| it.name == index),
            Shape::Insert { table, .. }
            | Shape::Update { table, .. }
            | Shape::Delete { table, .. } => owned(table),
        };
        assert!(named, "{} names nothing of {}", statement.name, D::PREFIX);
    }
}
