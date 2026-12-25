// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How one domain hears of another's commit: a record it must act on, or a
//! signal to look again.

use std::cell::Cell;
use std::marker::PhantomData;
use std::sync::Arc;
use std::time::Duration;

use prima::task::{BoxFuture, Token};
use prima::{Refusal, Revision, ScopeId, Seq};
use rusqlite::params;

use crate::db::defect;
use crate::domain::{Domain, DomainSpec};
use crate::engine::{Engine, read_back, unsigned};
use crate::error::StoreError;
use crate::points::Point;
use crate::schema::number;
use crate::store::{Lane, Store, WallTime};
use crate::tx::WriteTx;
use crate::wait::first;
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
                let at = params![owed.spec.name, number(self.seq.0)?];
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
    /// Whether all it ever does is take authority away: it stops what a right
    /// that is gone had started, and starts, grants and keeps nothing more
    /// for anyone. Such a one goes in the lane of what it reacts to
    /// (`Lane::Control`), and so on a disk that is nearly full. One that does
    /// anything else besides is not.
    const REDUCES_AUTHORITY: bool = false;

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

impl Store {
    /// Hands `consumer` the next record it has not passed, in a transaction
    /// that commits its reaction and its cursor together. One it fails at is
    /// owed again, and after `MAX_FAILURES` in a row it is parked and passed.
    ///
    /// While the disk is nearly full it hands out none, and it is owed until
    /// there is room: what a reaction writes is as much as anything else. A
    /// consumer that only takes authority away goes on
    /// (`Consumer::REDUCES_AUTHORITY`).
    ///
    /// Two at once are one after the other: a delivery is one piece of the
    /// writer's work, from the record it reads to what a failure leads to.
    pub async fn deliver<C: Consumer>(&self, consumer: &Arc<C>) -> Result<Delivery, StoreError> {
        let consumer = consumer.clone();
        let deliver = move |engine: &Engine| deliver(engine, &*consumer);
        self.ask(lane::<C>(), false, deliver).await
    }

    /// Delivers every record `consumer` is owed, in their order, as they
    /// come, until `token` is cancelled or the home is closed. A failure is
    /// tried again later and later.
    pub async fn consume<C: Consumer>(&self, consumer: Arc<C>, token: Token) {
        let heads = C::SPEC.subscribes.iter().map(|kind| Head::of(*kind));
        let mut heads: Vec<_> = heads.map(|head| self.signal(head)).collect();
        let mut troubled = 0;
        while !token.is_cancelled() {
            let mut waits: Vec<BoxFuture<'_, ()>> =
                vec![Box::pin(token.cancelled()), Box::pin(self.closed())];
            let delivered = self.deliver(&consumer).await;
            troubled = if delivered.is_err() { troubled + 1 } else { 0 };
            match delivered {
                Ok(Delivery::Passed(_) | Delivery::Again(_) | Delivery::Parked(_)) => continue,
                // One that rose while the outbox was read is ready at once.
                Ok(Delivery::Idle) => waits.extend(heads.iter_mut().map(|head| {
                    let rise = async { drop(head.changed().await) };
                    Box::pin(rise) as BoxFuture<'_, ()>
                })),
                Ok(Delivery::Failed(_, times)) => waits.push(Box::pin(self.later(backoff(times)))),
                Err(StoreError::NotOwner) => return,
                Err(_) => waits.push(Box::pin(self.later(backoff(troubled)))),
            }
            first(waits).await;
        }
    }
}

/// Where a consumer's reactions wait, and commit.
const fn lane<C: Consumer>() -> Lane {
    if C::REDUCES_AUTHORITY {
        Lane::Control
    } else {
        Lane::Normal
    }
}

/// One delivery, by whoever writes.
fn deliver<C: Consumer>(engine: &Engine, consumer: &C) -> Result<Delivery, StoreError> {
    let spec = &C::SPEC;
    // Known however the reaction ends, in a panic too.
    let at_hand = Cell::new(None);
    let reacted = engine.transact(Point::Write, lane::<C>(), |tx| {
        let Some(record) = Delivered::next(tx, spec)? else {
            return Ok(Delivery::Idle);
        };
        let seq = record.seq;
        at_hand.set(Some(seq));
        // What it says of its refusal is for nobody here to read.
        let reaction = consumer.react(tx, &record);
        match reaction.map_err(|_| StoreError::Internal)? {
            Reaction::Again => Ok(Delivery::Again(seq)),
            Reaction::Done => {
                pass(tx, spec, seq)?;
                Ok(Delivery::Passed(seq))
            }
        }
    });
    let seq = match (reacted, at_hand.get()) {
        (Ok(delivery), _) => {
            engine.failures.borrow_mut().remove(spec.name);
            return Ok(delivery);
        }
        // The home's trouble, and not the record's.
        (Err(why @ (StoreError::NotOwner | StoreError::Unavailable | StoreError::Depleted)), _)
        | (Err(why), None) => {
            return Err(why);
        }
        (Err(_), Some(seq)) => {
            let mut failures = engine.failures.borrow_mut();
            let times = failures.entry(spec.name).or_insert(0);
            *times += 1;
            if *times < MAX_FAILURES {
                return Ok(Delivery::Failed(seq, *times));
            }
            seq
        }
    };
    let parked = engine.transact(Point::Write, lane::<C>(), |tx| park(tx, spec, seq))?;
    engine.failures.borrow_mut().remove(spec.name);
    Ok(if parked {
        Delivery::Parked(seq)
    } else {
        Delivery::Passed(seq)
    })
}

/// Keeps the record at `seq` for a person and passes it, if it is still the
/// one `consumer` is owed. One it passed meanwhile is not given up on.
fn park(tx: &WriteTx<'_>, consumer: &ConsumerSpec, seq: Seq) -> Result<bool, StoreError> {
    if Delivered::next(tx, consumer)?.is_none_or(|owed| owed.seq != seq) {
        return Ok(false);
    }
    let engine = tx.engine();
    let owed = engine.plans.consumer(consumer);
    let owed = owed.ok_or(StoreError::Internal)?;
    engine.own(consumer.parked, |db| {
        let row = params![consumer.name, number(seq.0)?, number(tx.now().0)?];
        db.run(&owed.park, row)
    })?;
    pass(tx, consumer, seq)?;
    Ok(true)
}

/// Moves `consumer`'s cursor to `seq`.
fn pass(tx: &WriteTx<'_>, consumer: &ConsumerSpec, seq: Seq) -> Result<(), StoreError> {
    let engine = tx.engine();
    let owed = engine.plans.consumer(consumer);
    let owed = owed.ok_or(StoreError::Internal)?;
    engine.own(consumer.cursors, |db| {
        db.run(&owed.pass, params![consumer.name, number(seq.0)?])
    })?;
    Ok(())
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{clock, opening_with_domains};
    use crate::{Migration, SearchIndex, Statement, Statements, Table, TableScope};

    enum Own {}

    impl Domain for Own {
        const PREFIX: &'static str = "heard_";
        const AFTER: &'static [&'static str] = &[];
        const MIGRATIONS: &'static [Migration] = &[Migration {
            name: "0001_places",
            sql: "CREATE TABLE heard_cursors (consumer TEXT NOT NULL PRIMARY KEY, \
                  seq INTEGER NOT NULL) STRICT; \
                  CREATE TABLE heard_parked (consumer TEXT NOT NULL, seq INTEGER NOT NULL, \
                  at INTEGER NOT NULL, PRIMARY KEY (consumer, seq)) STRICT",
        }];
        const TABLES: &'static [Table] = &[
            Table {
                name: "heard_cursors",
                scope: TableScope::Home,
            },
            Table {
                name: "heard_parked",
                scope: TableScope::Home,
            },
        ];
        const SEARCH: &'static [SearchIndex] = &[];
    }

    impl Statements for Own {
        const ALL: &'static [Statement] = &[];
    }

    const KIND: RecordKind = RecordKind::new("heard.kind");
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "heard.one",
        subscribes: &[KIND],
        cursors: "heard_cursors",
        parked: "heard_parked",
    };

    /// A delivery reads what is owed again before it gives up on a record,
    /// whatever it believed when the reaction failed.
    #[tokio::test]
    async fn a_record_that_is_not_owed_any_more_is_not_parked() {
        const HOME: DomainSpec = DomainSpec::of::<Own>().emitting(&[KIND]).consuming(&[SPEC]);
        let store = opening_with_domains(&clock(), &[HOME]).store;
        let done = store.ask(Lane::Normal, false, |engine: &Engine| {
            engine.transact(Point::Write, Lane::Normal, |tx| {
                for source_id in ["a", "b"] {
                    let record = OutboxRecord {
                        kind: KIND,
                        source_id: source_id.to_owned(),
                        source_revision: Revision(1),
                        payload: serde_json::Value::Null,
                    };
                    engine.emit(None, &record, tx.now())?;
                }
                // The second is not its turn yet, and the first has passed.
                assert_eq!(park(tx, &SPEC, Seq(2)), Ok(false));
                pass(tx, &SPEC, Seq(1))?;
                assert_eq!(park(tx, &SPEC, Seq(1)), Ok(false));
                assert_eq!(park(tx, &SPEC, Seq(2)), Ok(true));
                assert_eq!(park(tx, &SPEC, Seq(2)), Ok(false));
                let parked = "SELECT seq FROM heard_parked";
                engine.own("parked", |db| {
                    db.rows(parked, [], |row| row.get::<_, i64>(0))
                })
            })
        });
        assert_eq!(done.await, Ok::<_, StoreError>(vec![2]));
    }
}
