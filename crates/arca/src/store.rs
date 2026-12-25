// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's one file: opening it, holding it, and running transactions on
//! it.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use prima::task::Token;
use prima::{Activation, Generation, HomeId, RestoreId};
use serde::{Deserialize, Serialize};
use tokio::sync::watch;

use crate::blob::{Blobs, Quota};
use crate::domain::DomainSpec;
use crate::error::StoreError;
use crate::event::{Consumer, Delivery, Head};
use crate::tx::{ReadTx, WriteTx};
use crate::witness::SecurityCap;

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

/// The home's file, held by this process.
#[derive(Clone)]
pub struct Store(Arc<Inner>);

pub(crate) struct Inner {
    pub(crate) opening: OpeningId,
    pub(crate) home: HomeId,
    pub(crate) activation: Activation,
    pub(crate) generation: Generation,
    pub(crate) now: Box<dyn Fn() -> WallTime + Send + Sync>,
    pub(crate) heads: Mutex<HashMap<Head, watch::Sender<u64>>>,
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
        todo!()
    }

    pub(crate) fn new(inner: Inner) -> Self {
        Self(Arc::new(inner))
    }

    /// Runs `f` as one transaction of the writer. It commits when `f`
    /// answers `Ok`, even if nobody waits for it any more.
    pub async fn write<T, E, F>(&self, lane: Lane, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&WriteTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        let _ = lane;
        let tx = WriteTx::begin(self.0.opening, self.now());
        let answer = f(&tx)?;
        for head in tx.into_raised() {
            self.head(head).send_modify(|count| *count += 1);
        }
        Ok(answer)
    }

    /// Runs `f` on one snapshot.
    pub async fn read<T, E, F>(&self, f: F) -> Result<T, E>
    where
        F: for<'x> FnOnce(&ReadTx<'x>) -> Result<T, E> + Send + 'static,
        T: Send + 'static,
        E: From<StoreError> + Send + 'static,
    {
        f(&ReadTx::begin(self.0.opening, self.now()))
    }

    /// Hands `consumer` the next record it has not passed, in a transaction
    /// that commits its reaction and its cursor together. One it fails at is
    /// owed again, and after `MAX_FAILURES` in a row it is parked and passed.
    pub async fn deliver<C: Consumer>(&self, consumer: &Arc<C>) -> Result<Delivery, StoreError> {
        todo!()
    }

    /// Delivers every record `consumer` is owed, in their order, as they
    /// come, until `token` is cancelled. A failure is tried again later and
    /// later.
    pub async fn consume<C: Consumer>(&self, consumer: Arc<C>, token: Token) {
        todo!()
    }

    pub fn blobs(&self, quota: Arc<dyn Quota>) -> Blobs {
        Blobs { quota }
    }

    /// Rises each time what `head` counts does. A reader that missed some
    /// reads again from its own place.
    pub fn signal(&self, head: Head) -> watch::Receiver<u64> {
        self.head(head).subscribe()
    }

    fn head(&self, head: Head) -> watch::Sender<u64> {
        let mut heads = self.0.heads.lock().unwrap_or_else(PoisonError::into_inner);
        heads
            .entry(head)
            .or_insert_with(|| watch::Sender::new(0))
            .clone()
    }

    pub fn home(&self) -> HomeId {
        self.0.home
    }

    /// The time, as a transaction opened now has it.
    pub fn now(&self) -> WallTime {
        (self.0.now)()
    }

    /// Which opening this is.
    pub fn activation(&self) -> Activation {
        self.0.activation
    }

    pub fn generation(&self) -> Generation {
        self.0.generation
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
    pub(crate) _private: (),
}

impl LeaseKeeper {
    /// Renews once. `cyfrd` calls it every few seconds and ends the process
    /// when it fails.
    pub async fn renew(&mut self) -> Result<(), LeaseLost> {
        todo!()
    }

    /// Lets the home go: the next opening need not wait.
    pub async fn release(self) -> Result<(), LeaseLost> {
        todo!()
    }
}
