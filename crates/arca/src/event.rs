// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How one domain hears of another's commit: a record it must act on, or a
//! signal to look again.

use std::marker::PhantomData;

use prima::{Refusal, Revision, ScopeId, Seq};

use crate::domain::{Domain, DomainSpec};
use crate::error::StoreError;
use crate::store::WallTime;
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
    /// The row `seq` of the outbox, as `tx` read it.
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
        todo!()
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
