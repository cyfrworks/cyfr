// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How one domain hears of another's commit: a record it must act on, or a
//! signal to look again.

use std::collections::HashMap;
use std::future::poll_fn;
use std::marker::PhantomData;
use std::pin::pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, MutexGuard, PoisonError};
use std::task::Poll;
use std::time::Duration;

use prima::task::{BoxFuture, Token};
use prima::{Refusal, Revision, ScopeId, Seq};
use rusqlite::params;
use tokio::sync::watch;

use crate::db::defect;
use crate::domain::{Domain, DomainSpec};
use crate::engine::{read_back, unsigned};
use crate::error::StoreError;
use crate::schema::millis;
use crate::store::{Lane, Store, WallTime};
use crate::tx::WriteTx;
use crate::witness::Brand;

/// A kind of outbox record: `opus.run.ended`. Its owner declares it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RecordKind(&'static str);

impl RecordKind {
    pub const fn new(name: &'static str) -> Self {
        Self(name)
    }

    pub const fn name(self) -> &'static str {
        self.0
    }
}

/// A durable reaction that is owed, committed with what caused it. It
/// carries ids and revisions, and never what a person wrote.
#[derive(Clone, PartialEq)]
pub struct OutboxRecord {
    pub kind: RecordKind,
    pub source_id: String,
    pub source_revision: Revision,
    pub payload: serde_json::Value,
}

impl std::fmt::Debug for OutboxRecord {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a record {}", self.kind.name())
    }
}

/// A record as it is handed to its consumer, in the transaction of its
/// reaction. What it names may be entered (`sanctum::Reactions`), so Arca
/// alone makes one, of a row it read:
///
/// ```compile_fail
/// fn spoof(kind: String) -> arca::Delivered<'static> {
///     arca::Delivered { kind }
/// }
/// ```
///
/// and it is good in that transaction and no other:
///
/// ```compile_fail
/// # use arca::{Consumer, Delivered, WriteTx};
/// fn keep<'a, 'b, C: Consumer>(of: &C, tx: &WriteTx<'b>, record: &Delivered<'a>) {
///     let _ = of.react(tx, record);
/// }
/// ```
pub struct Delivered<'x> {
    seq: Seq,
    scope: Option<ScopeId>,
    kind: String,
    source_id: String,
    source_revision: Revision,
    payload: serde_json::Value,
    at: WallTime,
    _brand: Brand<'x>,
}

impl<'x> Delivered<'x> {
    /// The first record `consumer` has not passed, as `tx` reads it.
    fn next(tx: &WriteTx<'x>, consumer: &ConsumerSpec) -> Result<Option<Self>, StoreError> {
        let engine = tx.engine();
        let Some(owed) = engine.plans.consumer(consumer) else {
            let why = "no domain of this home declares it";
            return Err(defect(consumer.name, why));
        };
        engine.own("outbox", |db| {
            db.row(&owed.next, [consumer.name], |row| {
                let scope: Option<String> = row.get(1)?;
                let scope = scope.map(|scope| ScopeId::parse(&scope)).transpose();
                Ok(Self {
                    seq: Seq(unsigned(row, 0)?),
                    scope: read_back(scope)?,
                    kind: row.get(2)?,
                    source_id: row.get(3)?,
                    source_revision: Revision(unsigned(row, 4)?),
                    payload: read_back(serde_json::from_str(&row.get::<_, String>(5)?))?,
                    at: WallTime(unsigned(row, 6)?),
                    _brand: PhantomData,
                })
            })
        })
    }

    /// A record of no row, for a consumer's own test.
    #[cfg(feature = "testkit")]
    pub(crate) fn of(
        tx: &WriteTx<'x>,
        seq: Seq,
        scope: Option<ScopeId>,
        record: OutboxRecord,
    ) -> Self {
        Self {
            seq,
            scope,
            kind: record.kind.name().to_owned(),
            source_id: record.source_id,
            source_revision: record.source_revision,
            payload: record.payload,
            at: tx.now(),
            _brand: PhantomData,
        }
    }

    /// Its place among every record of the home.
    pub fn seq(&self) -> Seq {
        self.seq
    }

    /// Whose it is, or none for the home's own.
    pub fn scope(&self) -> Option<ScopeId> {
        self.scope
    }

    /// Whether it is of `kind`.
    pub fn is(&self, kind: RecordKind) -> bool {
        self.kind == kind.name()
    }

    pub fn source_id(&self) -> &str {
        &self.source_id
    }

    pub fn source_revision(&self) -> Revision {
        self.source_revision
    }

    /// When what caused it committed.
    pub fn at(&self) -> WallTime {
        self.at
    }

    /// The payload as its owner's type for it.
    pub fn read<T: serde::de::DeserializeOwned>(&self) -> Result<T, Refusal> {
        T::deserialize(&self.payload).map_err(|_| {
            crate::StoreError::Corrupt {
                statement: "outbox",
            }
            .into()
        })
    }

    /// Whether every other consumer of this kind has passed the record and
    /// none has it parked. A purge ends with the consumer that waits for
    /// this.
    pub fn passed_by_others(
        &self,
        tx: &WriteTx<'x>,
        consumer: &ConsumerSpec,
    ) -> Result<bool, StoreError> {
        let engine = tx.engine();
        let others = engine.plans.consumers().filter(|owed| {
            let hears = |kind: &RecordKind| kind.name() == self.kind;
            owed.spec.name != consumer.name && owed.spec.subscribes.iter().any(hears)
        });
        for owed in others {
            let through = engine.own("outbox", |db| {
                let at = params![owed.spec.name, millis(self.seq.0)];
                db.row(&owed.through, at, |row| row.get::<_, bool>(0))
            })?;
            if through != Some(true) {
                return Ok(false);
            }
        }
        Ok(true)
    }
}

/// Which record it is and never what it carries.
impl std::fmt::Debug for Delivered<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "record {} of {}", self.seq.0, self.kind)
    }
}

/// How often in a row a consumer fails at a record before it is parked.
pub const MAX_FAILURES: u32 = 10;

/// A consumer of records, as its domain declares it.
///
/// Its two tables are its domain's own, of the `Home` scope. Arca writes
/// both, in the transaction of the reaction, and a domain's statements may
/// read them: `cursors (consumer TEXT PRIMARY KEY, seq INTEGER NOT NULL)` is
/// the last record each passed, and `parked (consumer TEXT, seq INTEGER, at
/// INTEGER, PRIMARY KEY (consumer, seq))` those it gave up on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConsumerSpec {
    /// `opus.card`.
    pub name: &'static str,
    pub subscribes: &'static [RecordKind],
    pub cursors: &'static str,
    pub parked: &'static str,
}

/// What a domain does about the records it subscribes to.
pub trait Consumer: Send + Sync + 'static {
    /// The domain whose tables hold its cursor.
    type Domain: Domain;
    const SPEC: ConsumerSpec;

    /// Reacts to one record. Its writes, its answer and its cursor are one
    /// commit: `Err` undoes them all, and the record is owed again.
    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal>;
}

/// Whether a consumer is through with a record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[must_use]
pub enum Reaction {
    /// The cursor passes it.
    Done,
    /// What was written stays, and the same record comes again in a
    /// transaction of its own: a purge in batches, or one that waits for
    /// others.
    Again,
}

/// What one delivery came to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivery {
    /// Nothing is owed.
    Idle,
    Passed(Seq),
    /// The consumer asked for the same record again.
    Again(Seq),
    /// It failed at this record, this many times in a row.
    Failed(Seq, u32),
    /// It failed `MAX_FAILURES` times. The record is kept for a person.
    Parked(Seq),
}

/// How long a consumer waits after it failed `times` in a row.
fn backoff(times: u32) -> Duration {
    const FIRST: Duration = Duration::from_millis(100);
    const LONGEST: Duration = Duration::from_secs(30);
    FIRST.saturating_mul(1 << times.min(16)).min(LONGEST)
}

/// Why a delivery was undone.
enum Undone {
    /// The consumer refused the record.
    Refused,
    Failed(StoreError),
}

impl From<StoreError> for Undone {
    fn from(why: StoreError) -> Self {
        Self::Failed(why)
    }
}

impl Store {
    /// Hands `consumer` the next record it has not passed, in a transaction
    /// that commits its reaction and its cursor together. One it fails at is
    /// owed again, and after `MAX_FAILURES` in a row it is parked and passed.
    pub async fn deliver<C: Consumer>(&self, consumer: &Arc<C>) -> Result<Delivery, StoreError> {
        let spec = C::SPEC;
        // The record at hand, for one that ends in a panic. None has place 0.
        let at_hand = Arc::new(AtomicU64::new(0));
        let (consumer, handed) = (consumer.clone(), at_hand.clone());
        let delivered = self.write(Lane::Normal, move |tx| {
            let Some(record) = Delivered::next(tx, &spec)? else {
                return Ok(Delivery::Idle);
            };
            let seq = record.seq;
            handed.store(seq.0, Ordering::Relaxed);
            match consumer.react(tx, &record).map_err(|_| Undone::Refused)? {
                Reaction::Again => Ok(Delivery::Again(seq)),
                Reaction::Done => {
                    pass(tx, &spec, seq)?;
                    Ok(Delivery::Passed(seq))
                }
            }
        });
        let undone = match delivered.await {
            Ok(delivery) => {
                self.failures().remove(spec.name);
                return Ok(delivery);
            }
            Err(undone) => undone,
        };
        match (undone, Seq(at_hand.load(Ordering::Relaxed))) {
            // The home's trouble, and not the record's.
            (Undone::Failed(why @ (StoreError::NotOwner | StoreError::Unavailable)), _)
            | (Undone::Failed(why), Seq(0)) => Err(why),
            (Undone::Failed(_) | Undone::Refused, seq) => self.failed(spec, seq).await,
        }
    }

    fn failures(&self) -> MutexGuard<'_, HashMap<&'static str, u32>> {
        // Nothing panics while it holds this lock.
        let failures = self.inner().failures.lock();
        failures.unwrap_or_else(PoisonError::into_inner)
    }

    /// Counts that `spec` failed at `seq`, and parks it at the last time. It
    /// is given no other record before it is through with this one, which
    /// ends the count.
    async fn failed(&self, spec: ConsumerSpec, seq: Seq) -> Result<Delivery, StoreError> {
        let times = {
            let mut failures = self.failures();
            let times = failures.entry(spec.name).or_insert(0);
            *times += 1;
            *times
        };
        if times < MAX_FAILURES {
            return Ok(Delivery::Failed(seq, times));
        }
        let parked = self.write(Lane::Normal, move |tx| {
            let owed = tx.engine().plans.consumer(&spec);
            let owed = owed.ok_or(StoreError::Internal)?;
            let row = params![spec.name, millis(seq.0), millis(tx.now().0)];
            tx.engine().own(spec.parked, |db| db.run(&owed.park, row))?;
            pass(tx, &spec, seq)
        });
        parked.await?;
        self.failures().remove(spec.name);
        Ok(Delivery::Parked(seq))
    }

    /// Delivers every record `consumer` is owed, in their order, as they
    /// come, until `token` is cancelled. A failure is tried again later and
    /// later.
    pub async fn consume<C: Consumer>(&self, consumer: Arc<C>, token: Token) {
        let heads = C::SPEC.subscribes.iter().map(|kind| Head::of(*kind));
        let mut heads: Vec<_> = heads.map(|head| self.signal(head)).collect();
        let mut troubled = 0;
        while !token.is_cancelled() {
            let wait = match self.deliver(&consumer).await {
                Ok(Delivery::Passed(_) | Delivery::Again(_) | Delivery::Parked(_)) => {
                    troubled = 0;
                    continue;
                }
                Ok(Delivery::Idle) => {
                    troubled = 0;
                    any_changed(&mut heads)
                }
                Ok(Delivery::Failed(_, times)) => Box::pin(self.later(backoff(times))),
                Err(StoreError::NotOwner) => return,
                Err(_) => {
                    troubled += 1;
                    Box::pin(self.later(backoff(troubled)))
                }
            };
            unless(&token, wait).await;
        }
    }
}

/// Moves `consumer`'s cursor to `seq`.
fn pass(tx: &WriteTx<'_>, consumer: &ConsumerSpec, seq: Seq) -> Result<(), StoreError> {
    let engine = tx.engine();
    let owed = engine.plans.consumer(consumer);
    let owed = owed.ok_or(StoreError::Internal)?;
    let place = params![consumer.name, millis(seq.0)];
    engine.own(consumer.cursors, |db| db.run(&owed.pass, place))?;
    Ok(())
}

/// Ready once any of `heads` rose since this last answered for it. One that
/// rose while the outbox was read is ready at once.
fn any_changed(heads: &mut [watch::Receiver<u64>]) -> BoxFuture<'_, ()> {
    let waits = heads.iter_mut().map(|head| Box::pin(head.changed()));
    let mut waits: Vec<_> = waits.collect();
    Box::pin(poll_fn(move |cx| {
        let mut ready = waits.iter_mut().map(|wait| wait.as_mut().poll(cx));
        if ready.any(|it| it.is_ready()) {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    }))
}

/// Waits for `wait`, and no longer than until `token` is cancelled.
async fn unless(token: &Token, mut wait: BoxFuture<'_, ()>) {
    let mut cancelled = pin!(token.cancelled());
    poll_fn(|cx| {
        let cancelled = cancelled.as_mut().poll(cx).is_ready();
        if cancelled || wait.as_mut().poll(cx).is_ready() {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
}

/// Every record nobody consumes and every subscription to one nobody emits,
/// among the domains of a home. A home whose list is not empty is not built.
pub fn unheard(domains: &[DomainSpec]) -> Vec<String> {
    let emitted: Vec<_> = domains.iter().flat_map(|domain| domain.emits).collect();
    let consumers: Vec<_> = domains.iter().flat_map(|domain| domain.consumers).collect();
    let consumed = |kind: &RecordKind| {
        consumers
            .iter()
            .any(|consumer| consumer.subscribes.contains(kind))
    };
    let lost = emitted
        .iter()
        .filter(|kind| !consumed(kind))
        .map(|kind| format!("{} has no consumer", kind.name()));
    let idle = consumers.iter().flat_map(|consumer| {
        let unknown = consumer
            .subscribes
            .iter()
            .filter(|kind| !emitted.contains(kind));
        unknown.map(|kind| {
            format!(
                "{} waits for {}, which nobody emits",
                consumer.name,
                kind.name()
            )
        })
    });
    lost.chain(idle).collect()
}

/// Something a reader watches: a counter that says only that there is more
/// to read. Losing one costs time and never a fact.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Head(&'static str);

impl Head {
    pub const fn new(name: &'static str) -> Self {
        Self(name)
    }

    /// The head of a kind of record, which rises with each one.
    pub const fn of(kind: RecordKind) -> Self {
        Self(kind.0)
    }

    pub const fn name(self) -> &'static str {
        self.0
    }
}
