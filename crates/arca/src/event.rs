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
use tokio::sync::watch;

use crate::db::defect;
use crate::domain::{Domain, DomainSpec};
use crate::engine::{Engine, read_back, unsigned};
use crate::error::StoreError;
use crate::parked::{AGAIN, Became, logs};
use crate::plan::Owed;
use crate::points::Point;
use crate::schema::number;
use crate::store::{Lane, Store, WallTime};
use crate::tx::WriteTx;
use crate::wait::first;
use crate::witness::Brand;

/// A kind of outbox record: `opus.run.ended`. Its owner declares it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct RecordKind {
    name: &'static str,
    erases: bool,
}

impl RecordKind {
    pub const fn new(name: &'static str) -> Self {
        Self {
            name,
            erases: false,
        }
    }

    /// One by which everything in the record's scope is being erased. Nobody
    /// lets go of such a record (`Store::dismiss`): the scope would be left half
    /// erased for good, open to nobody.
    pub const fn erasing(name: &'static str) -> Self {
        Self { name, erases: true }
    }

    pub const fn name(self) -> &'static str {
        self.name
    }

    pub(crate) const fn erases(self) -> bool {
        self.erases
    }
}

/// A durable reaction that is owed, committed with what caused it. It
/// carries ids and revisions, and never what a person wrote.
///
/// It is owed once for each revision of its source, for as long as it is
/// kept: until every consumer of its kind has passed it, and `RECORDS_KEPT`
/// after it was emitted at least. One that a consumer gave up on is kept
/// until whoever looks after the home has seen to it (`Store::retry`,
/// `Store::dismiss`), whether or not a later release has the consumer or the
/// kind.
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
    /// The record `consumer` is owed next, as `tx` reads it: the first it is to
    /// be handed again, and else the first it has not passed.
    fn next(tx: &WriteTx<'x>, consumer: &ConsumerSpec) -> Result<Option<Self>, StoreError> {
        let engine = tx.engine();
        let Some(owed) = engine.plans.consumer(consumer) else {
            let why = "no domain of this home declares it";
            return Err(defect(consumer.name, why));
        };
        let read = |row: &rusqlite::Row<'_>| {
            Ok(Self {
                seq: Seq(unsigned(row, 0)?),
                scope: scope(row, 1)?,
                kind: row.get(2)?,
                source_id: row.get(3)?,
                source_revision: Revision(unsigned(row, 4)?),
                payload: read_back(serde_json::from_str(&row.get::<_, String>(5)?))?,
                at: WallTime(unsigned(row, 6)?),
                _brand: PhantomData,
            })
        };
        engine.own("outbox", |db| {
            let again = db.row(&owed.again, [consumer.name], read)?;
            again.map_or_else(
                || db.row(&owed.next, [consumer.name], read),
                |again| Ok(Some(again)),
            )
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

    /// Which of the kinds `consumer` hears it is of.
    fn heard(&self, consumer: &ConsumerSpec) -> Result<RecordKind, StoreError> {
        let mut kinds = consumer.subscribes.iter().copied();
        let kind = kinds.find(|kind| kind.name() == self.kind);
        kind.ok_or(StoreError::Internal)
    }

    /// Whether every other consumer of this kind has passed the record and
    /// none has it parked. A purge ends with the consumer that waits for
    /// this (`Reaction::Wait`).
    pub fn passed_by_others(
        &self,
        tx: &WriteTx<'x>,
        consumer: &ConsumerSpec,
    ) -> Result<bool, StoreError> {
        Ok(self.others(tx, consumer)? == Others::Through)
    }

    /// How far every other consumer of this kind is with the record.
    fn others(&self, tx: &WriteTx<'x>, consumer: &ConsumerSpec) -> Result<Others, StoreError> {
        let engine = tx.engine();
        through(engine, engine.plans.beside(consumer, &self.kind), self.seq)
    }
}

/// How far `consumers` are with the record at `seq`.
pub(crate) fn through<'p>(
    engine: &Engine,
    consumers: impl Iterator<Item = &'p Owed>,
    seq: Seq,
) -> Result<Others, StoreError> {
    let mut others = Others::Through;
    for owed in consumers {
        let name = owed.spec.name;
        let gave_up = engine.own(owed.spec.parked, |db| {
            let of = params![name, number(seq.0)?];
            db.row(&owed.gave_up, of, |row| row.get::<_, bool>(0))
        })?;
        if gave_up == Some(true) {
            return Ok(Others::GaveUp);
        }
        let place = engine.own(owed.spec.cursors, |db| {
            db.row(&owed.place, [name], |row| unsigned(row, 0))
        })?;
        let again = engine.own("outbox_again", |db| {
            db.row(AGAIN, params![name, number(seq.0)?], |row| {
                row.get::<_, bool>(0)
            })
        })?;
        if place.unwrap_or(0) < seq.0 || again == Some(true) {
            others = Others::Behind;
        }
    }
    Ok(others)
}

impl WriteTx<'_> {
    /// Whether anyone still has a record of `source_id` and of `kind` to
    /// read, one that gave up on it among them: what such a record names is
    /// kept until then. One that was deleted was read by everyone.
    pub fn is_owed(&self, kind: RecordKind, source_id: &str) -> Result<bool, StoreError> {
        let engine = self.engine();
        let sql = "SELECT seq FROM outbox WHERE kind = ?1 AND source_id = ?2";
        let of = params![kind.name(), source_id];
        let records = engine.own("outbox", |db| db.rows(sql, of, |row| unsigned(row, 0)))?;
        for seq in records {
            let hearing = engine.plans.hearing(kind.name());
            if through(engine, hearing, Seq(seq))? != Others::Through {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

/// How far the other consumers of a record are with it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Others {
    /// Each passed it.
    Through,
    /// One or more did not pass it yet, or are to be handed it again, and none
    /// gave up on it.
    Behind,
    /// One or more gave up on it, and are not through with it unless somebody
    /// sees to that.
    GaveUp,
}

/// Which record it is and never what it carries.
impl std::fmt::Debug for Delivered<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "record {} of {}", self.seq.0, self.kind)
    }
}

/// How often in a row a consumer fails at a record before it is parked.
pub const MAX_FAILURES: u32 = 10;

/// The last thing that a consumer is told, or was, of one source.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Told {
    pub seq: Seq,
    pub revision: Revision,
    pub at: WallTime,
    /// Whether the consumer is through with it. One that is not acts on it yet,
    /// or on what comes before it, or gave up on it and may be handed it again.
    pub is_passed: bool,
}

impl WriteTx<'_> {
    /// The last record of `source_id` that `C` hears, of those that are kept
    /// (`RECORDS_KEPT`), as this transaction has it: whoever looks at a row
    /// before `C` has brought it in line learns so what is still to come.
    pub fn last_told<C: Consumer>(&self, source_id: &str) -> Result<Option<Told>, StoreError> {
        let engine = self.engine();
        let Some(owed) = engine.plans.consumer(&C::SPEC) else {
            let why = "no domain of this home declares it";
            return Err(defect(C::SPEC.name, why));
        };
        engine.own("outbox", |db| {
            db.row(&owed.last, params![C::SPEC.name, source_id], |row| {
                Ok(Told {
                    seq: Seq(unsigned(row, 0)?),
                    revision: Revision(unsigned(row, 1)?),
                    at: WallTime(unsigned(row, 2)?),
                    is_passed: row.get(3)?,
                })
            })
        })
    }
}

/// How long a record is kept at least, whoever has passed it: a consumer that
/// a later release adds hears of what is kept, and of no more. The writer
/// deletes older ones a few at a time.
pub const RECORDS_KEPT: Duration = Duration::from_secs(7 * 24 * 60 * 60);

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
    /// `opus_parked`: its domain's prefix and `parked`, one for all of the
    /// domain's consumers. What is in it is found by that name in every later
    /// release, which may have none of them.
    pub parked: &'static str,
    /// What is not done where it gives up on a record, as a sentence for
    /// whoever looks after the home. It names nobody, and nothing of theirs.
    pub undone: &'static str,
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
    /// What was written stays, and the same record comes again at once, in a
    /// transaction of its own: a purge in batches.
    More,
    /// What was written stays, and the same record comes again once another
    /// consumer has passed or parked one of its kind: this one waits until all
    /// of them are through with it (`Delivered::passed_by_others`). Nothing is
    /// asked of the writer until then, whatever they do with other kinds.
    ///
    /// Where one of them gave up on the record, there is nothing to wait for:
    /// this one gives up on it too, as if it had failed `MAX_FAILURES` times,
    /// and goes on with the next. Where every one of them is through with it
    /// already, to wait is a failure.
    ///
    /// Of the consumers of a kind only one waits: two that did would wait for
    /// each other.
    Wait,
}

/// What one delivery came to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivery {
    /// Nothing is owed.
    Idle,
    Passed(Seq),
    /// There is more to do of the same record, now.
    More(Seq),
    /// The consumer waits for others to be through with this record, of this
    /// kind.
    Waits(Seq, RecordKind),
    /// It failed at this record, this many times in a row.
    Failed(Seq, u32),
    /// It failed `MAX_FAILURES` times, or waited for one that gave up. The
    /// record is kept for a person (`Store::parked`).
    Parked(Seq),
}

/// How long a consumer waits after it failed `times` in a row.
pub fn backoff(times: u32) -> Duration {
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
        let others = |kind: &RecordKind| {
            let beside = self.0.plans.beside(&C::SPEC, kind.name());
            let passed = |other: &Owed| self.signal(Head::passed(&other.spec, *kind));
            (*kind, beside.map(passed).collect::<Vec<_>>())
        };
        let mut others: Vec<_> = C::SPEC.subscribes.iter().map(others).collect();
        let mut troubled = 0;
        while !token.is_cancelled() {
            // What rose by now, the delivery sees.
            let risen = others.iter_mut().flat_map(|(_, others)| others);
            risen.for_each(watch::Receiver::mark_unchanged);
            let mut waits: Vec<BoxFuture<'_, ()>> =
                vec![Box::pin(token.cancelled()), Box::pin(self.closed())];
            let delivered = self.deliver(&consumer).await;
            troubled = if delivered.is_err() { troubled + 1 } else { 0 };
            match delivered {
                Ok(Delivery::Passed(_) | Delivery::More(_) | Delivery::Parked(_)) => continue,
                Ok(Delivery::Idle) => waits.extend(heads.iter_mut().map(rise)),
                Ok(Delivery::Waits(_, kind)) => {
                    let of = others.iter_mut().filter(|(of, _)| *of == kind);
                    waits.extend(of.flat_map(|(_, others)| others).map(rise));
                }
                Ok(Delivery::Failed(_, times)) => waits.push(Box::pin(self.later(backoff(times)))),
                Err(StoreError::NotOwner) => return,
                Err(_) => waits.push(Box::pin(self.later(backoff(troubled)))),
            }
            first(waits).await;
        }
    }

    /// Whether any consumer of this home is owed a record it has not passed,
    /// whatever keeps it from that one.
    pub async fn is_behind(&self) -> Result<bool, StoreError> {
        let read = |engine: &Engine| {
            engine.look(|_| {
                for owed in engine.plans.consumers() {
                    let behind = engine.own("outbox", |db| {
                        db.row(&owed.behind, [owed.spec.name], |row| row.get::<_, bool>(0))
                    })?;
                    if behind == Some(true) {
                        return Ok(true);
                    }
                }
                Ok(false)
            })
        };
        self.ask(Lane::Normal, true, read).await
    }
}

/// Ready once `head` rises. One that rose since it was last waited for, as
/// while the outbox was read, is ready at once.
fn rise(head: &mut watch::Receiver<u64>) -> BoxFuture<'_, ()> {
    Box::pin(async { drop(head.changed().await) })
}

/// Whose a record is, read back of its column.
pub(crate) fn scope(row: &rusqlite::Row<'_>, at: usize) -> rusqlite::Result<Option<ScopeId>> {
    let scope: Option<String> = row.get(at)?;
    read_back(scope.map(|scope| ScopeId::parse(&scope)).transpose())
}

/// Where a consumer's reactions wait, and commit.
const fn lane<C: Consumer>() -> Lane {
    if C::REDUCES_AUTHORITY {
        Lane::Control
    } else {
        Lane::Normal
    }
}

/// Why a consumer that waits for another gives up with it.
const OTHER_GAVE_UP: &str = "another_gave_up";
/// Why it did where the home has no name of its own for that.
const UNNAMED: &str = "unnamed";

/// The home's own name for why a reaction failed. One that was read from
/// anywhere is none: it could be what somebody wrote.
fn named(why: &Refusal) -> &'static str {
    why.reason.declared().unwrap_or(UNNAMED)
}

/// One delivery, by whoever writes.
fn deliver<C: Consumer>(engine: &Engine, consumer: &C) -> Result<Delivery, StoreError> {
    let spec = &C::SPEC;
    // Known however the reaction ends, in a panic too.
    let (at_hand, refused) = (Cell::new(None), Cell::new(None));
    let reacted = engine.transact(Point::Write, lane::<C>(), |tx| {
        let Some(record) = Delivered::next(tx, spec)? else {
            return Ok(Delivery::Idle);
        };
        let seq = record.seq;
        at_hand.set(Some(seq));
        // What it says of its refusal is for nobody here to read, but its name.
        let reaction = consumer.react(tx, &record).map_err(|why| {
            refused.set(Some(named(&why)));
            StoreError::Internal
        });
        match reaction? {
            Reaction::More => Ok(Delivery::More(seq)),
            // Nobody else writes before this commits, so whoever is behind
            // passes or parks the record later, and says so then.
            Reaction::Wait => match record.others(tx, spec)? {
                Others::Behind => Ok(Delivery::Waits(seq, record.heard(spec)?)),
                Others::GaveUp => {
                    park(tx, spec, seq, OTHER_GAVE_UP)?;
                    Ok(Delivery::Parked(seq))
                }
                Others::Through => Err(defect(spec.name, "it waits for nobody")),
            },
            Reaction::Done => {
                pass(tx, spec, &record)?;
                Ok(Delivery::Passed(seq))
            }
        }
    });
    let (seq, why) = match (reacted, at_hand.get()) {
        (Ok(delivery), _) => {
            engine.failures.borrow_mut().remove(spec.name);
            return Ok(delivery);
        }
        // The home's trouble, and not the record's.
        (Err(why @ (StoreError::NotOwner | StoreError::Unavailable | StoreError::Depleted)), _)
        | (Err(why), None) => {
            return Err(why);
        }
        (Err(why), Some(seq)) => {
            let mut failures = engine.failures.borrow_mut();
            let times = failures.entry(spec.name).or_insert(0);
            *times += 1;
            if *times < MAX_FAILURES {
                return Ok(Delivery::Failed(seq, *times));
            }
            (seq, refused.get().unwrap_or_else(|| named(&why.into())))
        }
    };
    let parked = engine.transact(Point::Write, lane::<C>(), |tx| park(tx, spec, seq, why))?;
    engine.failures.borrow_mut().remove(spec.name);
    Ok(if parked {
        Delivery::Parked(seq)
    } else {
        Delivery::Passed(seq)
    })
}

/// Keeps the record at `seq` for a person and passes it, if it is still the
/// one `consumer` is owed, and writes down `why`. One it passed meanwhile is
/// not given up on.
fn park(
    tx: &WriteTx<'_>,
    consumer: &ConsumerSpec,
    seq: Seq,
    why: &str,
) -> Result<bool, StoreError> {
    let record = Delivered::next(tx, consumer)?;
    let Some(record) = record.filter(|record| record.seq == seq) else {
        return Ok(false);
    };
    let engine = tx.engine();
    let owed = engine.plans.consumer(consumer);
    let owed = owed.ok_or(StoreError::Internal)?;
    engine.own(consumer.parked, |db| {
        let row = params![consumer.name, number(seq.0)?, number(tx.now().0)?];
        db.run(&owed.park, row)
    })?;
    let told = (seq, &*record.kind, record.scope);
    logs(tx, consumer.name, told, (Became::Parked, Some(why)))?;
    tx.raise(Head::PARKED);
    moves(tx, consumer, &record)?;
    Ok(true)
}

/// Has `consumer` be through with `record`. One that it had given up on before
/// is seen to by that.
fn pass(
    tx: &WriteTx<'_>,
    consumer: &ConsumerSpec,
    record: &Delivered<'_>,
) -> Result<(), StoreError> {
    if moves(tx, consumer, record)? {
        let told = (record.seq, &*record.kind, record.scope);
        logs(tx, consumer.name, told, (Became::Passed, None))?;
        tx.raise(Head::PARKED);
    }
    Ok(())
}

/// Moves `consumer`'s cursor to `record`, and never back, and says whether it
/// had been handed that again.
fn moves(
    tx: &WriteTx<'_>,
    consumer: &ConsumerSpec,
    record: &Delivered<'_>,
) -> Result<bool, StoreError> {
    let engine = tx.engine();
    let owed = engine.plans.consumer(consumer);
    let owed = owed.ok_or(StoreError::Internal)?;
    engine.own(consumer.cursors, |db| {
        db.run(&owed.pass, params![consumer.name, number(record.seq.0)?])
    })?;
    let again = engine.own("outbox_again", |db| {
        let sql = "DELETE FROM main.outbox_again WHERE consumer = ?1 AND seq = ?2";
        db.run(sql, params![consumer.name, number(record.seq.0)?])
    })?;
    tx.raise(Head::passed(consumer, record.heard(consumer)?));
    Ok(again > 0)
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
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Head {
    name: &'static str,
    /// The one kind of record it is of, where `name` is a consumer's.
    of: Option<RecordKind>,
    /// The one scope whose changes it counts, or every scope's.
    within: Option<ScopeId>,
}

impl Head {
    /// Rises with each record that a consumer gives up on (`Store::parked`), and
    /// with whatever is done about one or comes of that (`Store::seen_to`).
    pub const PARKED: Self = Self::new("arca.parked");

    pub const fn new(name: &'static str) -> Self {
        Self {
            name,
            of: None,
            within: None,
        }
    }

    /// The same for `scope` alone: whoever watches it (`Store::watch`) is
    /// woken by nothing that happens elsewhere. It rises where it is signalled
    /// itself.
    pub const fn within(self, scope: ScopeId) -> Self {
        Self {
            within: Some(scope),
            ..self
        }
    }

    pub(crate) const fn is_scoped(self) -> bool {
        self.within.is_some()
    }

    /// The head of a kind of record, which rises with each one.
    pub const fn of(kind: RecordKind) -> Self {
        Self::new(kind.name)
    }

    /// The head of what a consumer passed of a kind, which rises with each
    /// record of it, given up on or not.
    const fn passed(consumer: &ConsumerSpec, kind: RecordKind) -> Self {
        Self {
            name: consumer.name,
            of: Some(kind),
            within: None,
        }
    }

    pub const fn name(self) -> &'static str {
        self.name
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use crate::engine::PRUNED;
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
        undone: "It is not heard.",
    };

    /// Passes the next `many` records that `consumer` is owed.
    fn passes(tx: &WriteTx<'_>, consumer: &ConsumerSpec, many: usize) -> Result<(), StoreError> {
        for _ in 0..many {
            let record = Delivered::next(tx, consumer)?.expect("one is owed");
            pass(tx, consumer, &record)?;
        }
        Ok(())
    }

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
                assert_eq!(park(tx, &SPEC, Seq(2), "why"), Ok(false));
                passes(tx, &SPEC, 1)?;
                assert_eq!(park(tx, &SPEC, Seq(1), "why"), Ok(false));
                assert_eq!(park(tx, &SPEC, Seq(2), "why"), Ok(true));
                assert_eq!(park(tx, &SPEC, Seq(2), "why"), Ok(false));
                let parked = "SELECT seq FROM heard_parked";
                engine.own("parked", |db| {
                    db.rows(parked, [], |row| row.get::<_, i64>(0))
                })
            })
        });
        assert_eq!(done.await, Ok::<_, StoreError>(vec![2]));
    }

    /// A record goes once it is old, everyone who hears its kind is past it
    /// and nobody has it parked, and not before.
    #[tokio::test]
    async fn a_record_that_anyone_may_still_ask_for_is_not_deleted() {
        const UNHEARD: RecordKind = RecordKind::new("heard.nobody");
        const TWO: ConsumerSpec = ConsumerSpec {
            name: "heard.two",
            ..SPEC
        };
        const HOME: DomainSpec = DomainSpec::of::<Own>()
            .emitting(&[KIND, UNHEARD])
            .consuming(&[SPEC, TWO]);
        const KEPT: u64 = RECORDS_KEPT.as_millis() as u64;
        let clock = clock();
        let store = opening_with_domains(&clock, &[HOME]).store;
        let emit = async |kind, source_id: &'static str| {
            let emitted = store.ask(Lane::Normal, false, move |engine: &Engine| {
                engine.transact(Point::Write, Lane::Normal, |tx| {
                    let record = OutboxRecord {
                        kind,
                        source_id: source_id.to_owned(),
                        source_revision: Revision(1),
                        payload: serde_json::Value::Null,
                    };
                    engine.emit(None, &record, tx.now())
                })
            });
            emitted.await.unwrap()
        };
        let step = async |step: fn(&WriteTx<'_>) -> Result<(), StoreError>| {
            let done = store.ask(Lane::Normal, false, move |engine: &Engine| {
                engine.transact(Point::Write, Lane::Normal, |tx| {
                    step(tx)?;
                    engine.prune_some(tx.now())?;
                    let left = "SELECT seq FROM outbox ORDER BY seq";
                    engine.own("outbox", |db| db.rows(left, [], |row| row.get::<_, i64>(0)))
                })
            });
            done.await.unwrap()
        };
        for source_id in ["a", "b", "c", "d"] {
            emit(KIND, source_id).await;
        }
        emit(UNHEARD, "e").await;
        // Of a release that is gone, with all who heard of it.
        let retired = |tx: &WriteTx<'_>| {
            tx.engine().own("outbox", |db| {
                db.batch("UPDATE outbox SET kind = 'gone.kind' WHERE seq = 4")
            })
        };
        assert_eq!(step(retired).await, [1, 2, 3, 4, 5]);
        let one = |tx: &WriteTx<'_>| {
            passes(tx, &SPEC, 1)?;
            assert_eq!(park(tx, &SPEC, Seq(2), "why"), Ok(true));
            passes(tx, &SPEC, 1)
        };
        clock.advance_ms(KEPT - 1);
        assert_eq!(step(one).await, [1, 2, 3, 4, 5]);
        // One that is younger, whoever is past it.
        assert_eq!(emit(UNHEARD, "f").await, Seq(6));
        clock.advance_ms(1);
        // One of two that hear it has not come so far, or has not begun: it
        // hears of all there are.
        assert_eq!(step(|_| Ok(())).await, [1, 2, 3, 6]);
        assert_eq!(step(|tx| passes(tx, &TWO, 1)).await, [2, 3, 6]);
        // One that is parked is kept for whoever sees to it, and one that is to be
        // tried again until it is passed.
        assert_eq!(step(|tx| passes(tx, &TWO, 2)).await, [2, 6]);
        assert_eq!(store.retry(Seq(2)).await.map(|given| given.len()), Ok(1));
        assert_eq!(step(|_| Ok(())).await, [2, 6]);
        assert_eq!(step(|tx| passes(tx, &SPEC, 1)).await, [6]);
        clock.advance_ms(KEPT);
        assert_eq!(step(|_| Ok(())).await, Vec::<i64>::new());
        assert_eq!(emit(KIND, "g").await, Seq(7));
    }

    /// A clock that ran ahead and was set back leaves more than one
    /// transaction's worth of records from a time to come, before all others.
    #[tokio::test]
    async fn records_from_a_time_to_come_hold_up_no_others() {
        const HOME: DomainSpec = DomainSpec::of::<Own>().emitting(&[KIND]);
        const AHEAD: usize = PRUNED + 1;
        let kept = u64::try_from(RECORDS_KEPT.as_millis()).unwrap();
        let store = opening_with_domains(&clock(), &[HOME]).store;
        let left = store.ask(Lane::Normal, false, move |engine: &Engine| {
            engine.transact(Point::Write, Lane::Normal, |tx| {
                let now = tx.now().0;
                for number in 0..AHEAD + 3 {
                    let record = OutboxRecord {
                        kind: KIND,
                        source_id: number.to_string(),
                        source_revision: Revision(1),
                        payload: serde_json::Value::Null,
                    };
                    let ahead = if number < AHEAD { 10 * kept } else { 0 };
                    engine.emit(None, &record, WallTime(now + ahead))?;
                }
                let pruned = engine.prune_some(WallTime(now + kept))?;
                let left = "SELECT seq FROM outbox ORDER BY seq";
                let left = |db: &Db| db.rows(left, [], |row| unsigned(row, 0));
                Ok::<_, StoreError>((pruned, engine.own("outbox", left)?))
            })
        });
        assert_eq!(left.await, Ok((3, (1..=AHEAD as u64).collect())));
    }
}
