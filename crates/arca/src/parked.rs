// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The records that a consumer gave up on, and what whoever looks after the
//! home does about each: it is tried again, or let go of.

use std::fmt;
use std::time::Duration;

use prima::{ScopeId, Seq};
use rusqlite::params;

use crate::engine::{Engine, read_back, unsigned};
use crate::error::StoreError;
use crate::event::{Head, Others, scope, through};
use crate::points::Point;
use crate::schema::number;
use crate::store::{Lane, Store, WallTime};
use crate::tx::WriteTx;

/// How long it is kept at least what became of a record that a consumer gave up
/// on: as long as the home's decisions are.
pub const LOG_KEPT: Duration = Duration::from_secs(30 * 24 * 60 * 60);

/// A record that a consumer gave up on, and that nobody has seen to yet. What
/// it is of is told and not what it says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Parked {
    /// This release may not have it.
    pub consumer: String,
    pub seq: Seq,
    /// Whose it is, or none for the home's own.
    pub scope: Option<ScopeId>,
    pub kind: String,
    /// When the consumer gave up on it.
    pub at: WallTime,
    /// Why it did, by the home's own name for that. None of one that an
    /// earlier release parked, which did not say.
    pub reason: Option<String>,
    /// What is not done for as long as it is so (`ConsumerSpec::undone`). None
    /// of a consumer that this release does not have.
    pub undone: Option<&'static str>,
}

/// What became of a record once its consumer had given up on it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Became {
    Parked,
    Retried,
    Passed,
    Dismissed,
}

impl Became {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Parked => "parked",
            Self::Retried => "retried",
            Self::Passed => "passed",
            Self::Dismissed => "dismissed",
        }
    }

    fn parse(name: &str) -> Option<Self> {
        let all = [Self::Parked, Self::Retried, Self::Passed, Self::Dismissed];
        all.into_iter().find(|it| it.name() == name)
    }
}

/// What was done about a record that `consumer` had given up on, and what came
/// of that.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SeenTo {
    pub consumer: String,
    pub seq: Seq,
    pub scope: Option<ScopeId>,
    pub kind: String,
    pub what: Became,
    pub at: WallTime,
}

/// Why nothing was done about a record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unseen {
    /// No consumer has given up on it.
    NotParked,
    /// This release has none of those that did, or they do not hear it now.
    Unheard,
    /// Another consumer is not through with it, and may be waiting to hear how
    /// the others are.
    Owed,
    Store(StoreError),
}

impl From<StoreError> for Unseen {
    fn from(why: StoreError) -> Self {
        Self::Store(why)
    }
}

impl fmt::Display for Unseen {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotParked => f.write_str("nobody has given up on that record"),
            Self::Unheard => f.write_str("nobody in this release takes that record"),
            Self::Owed => f.write_str("somebody is not through with that record yet"),
            Self::Store(why) => why.fmt(f),
        }
    }
}

impl std::error::Error for Unseen {}

/// Whether the consumer `?1` is owed the record `?2` again.
pub(crate) const AGAIN: &str =
    "SELECT EXISTS (SELECT 1 FROM main.outbox_again WHERE consumer = ?1 AND seq = ?2)";

/// What was done last about any record, the newest first.
const SEEN_TO: &str = "SELECT consumer, seq, scope_id, kind, what, at FROM main.outbox_log \
     WHERE what <> 'parked' ORDER BY id DESC LIMIT ?1";

impl Store {
    /// Every record that a consumer of this home gave up on and that is still
    /// kept for a person, each consumer's in their order. `Head::PARKED` rises
    /// with each one, once it is there to be read: whoever watches that and
    /// reads this misses none, not one of an earlier opening either, nor one
    /// of a consumer that this release does not have.
    pub async fn parked(&self) -> Result<Vec<Parked>, StoreError> {
        let read = |engine: &Engine| engine.look(|_| parked(engine));
        self.ask(Lane::Normal, true, read).await
    }

    /// The last that was done about such records and what came of it, `most`
    /// of all that is kept, the newest first.
    pub async fn seen_to(&self, most: u32) -> Result<Vec<SeenTo>, StoreError> {
        let read = move |engine: &Engine| {
            engine.look(|_| {
                engine.own("outbox_log", |db| {
                    db.rows(SEEN_TO, [most], |row| {
                        let what: String = row.get(4)?;
                        Ok(SeenTo {
                            consumer: row.get(0)?,
                            seq: Seq(unsigned(row, 1)?),
                            scope: scope(row, 2)?,
                            kind: row.get(3)?,
                            what: read_back(Became::parse(&what).ok_or(()))?,
                            at: WallTime(unsigned(row, 5)?),
                        })
                    })
                })
            })
        };
        self.ask(Lane::Normal, true, read).await
    }

    /// Has every consumer that gave up on the record `seq` be handed it again,
    /// before whatever it has not passed yet, and answers which. Each has as
    /// many tries as it had, and parks it again after the last. It reacts to
    /// what the record says as things stand now, though it passed later ones
    /// meanwhile.
    ///
    /// It is for whoever looks after the home. It goes on a disk that is nearly
    /// full, as what gives room back may be what was given up on.
    pub async fn retry(&self, seq: Seq) -> Result<Vec<Parked>, Unseen> {
        self.sees_to(seq, Became::Retried).await
    }

    /// Lets go of the record `seq` for every consumer that gave up on it, and
    /// answers which: what each had to do for it is not done, and will not be.
    /// Nobody has it to read from then on, as if they had passed it.
    ///
    /// Not while another consumer has it still: one that waits for the others
    /// would take them to be through with it.
    pub async fn dismiss(&self, seq: Seq) -> Result<Vec<Parked>, Unseen> {
        self.sees_to(seq, Became::Dismissed).await
    }

    async fn sees_to(&self, seq: Seq, what: Became) -> Result<Vec<Parked>, Unseen> {
        let does = move |engine: &Engine| {
            engine.transact(Point::Write, Lane::Control, |tx| resolve(tx, seq, what))
        };
        self.ask(Lane::Control, false, does).await
    }
}

/// Every record that is parked, in the snapshot that is open.
fn parked(engine: &Engine) -> Result<Vec<Parked>, StoreError> {
    let mut parked = Vec::new();
    for kept in &engine.plans.kept {
        let given = engine.own(kept.table, |db| {
            db.rows(&kept.sql, [], |row| {
                let consumer: String = row.get(0)?;
                let mut known = engine.plans.consumers().map(|owed| owed.spec);
                let known = known.find(|spec| spec.name == consumer);
                Ok(Parked {
                    seq: Seq(unsigned(row, 1)?),
                    scope: scope(row, 2)?,
                    kind: row.get(3)?,
                    at: WallTime(unsigned(row, 4)?),
                    reason: row.get(5)?,
                    undone: known.map(|spec| spec.undone),
                    consumer,
                })
            })
        })?;
        parked.extend(given);
    }
    Ok(parked)
}

/// Does `what` about the record at `seq` for each consumer that gave up on it.
fn resolve(tx: &WriteTx<'_>, seq: Seq, what: Became) -> Result<Vec<Parked>, Unseen> {
    let engine = tx.engine();
    let mut given = parked(engine)?;
    given.retain(|parked| parked.seq == seq);
    let Some(first) = given.first() else {
        return Err(Unseen::NotParked);
    };
    let hearing: Vec<_> = engine.plans.hearing(&first.kind).collect();
    if what == Became::Retried {
        given.retain(|parked| hearing.iter().any(|it| it.spec.name == parked.consumer));
        if given.is_empty() {
            return Err(Unseen::Unheard);
        }
    } else {
        for owed in &hearing {
            if through(engine, std::iter::once(*owed), seq)? == Others::Behind {
                return Err(Unseen::Owed);
            }
        }
    }
    let place = engine.own("outbox", |_| number(seq.0))?;
    for parked in &given {
        let of = params![parked.consumer, place];
        for kept in &engine.plans.kept {
            engine.own(kept.table, |db| db.run(&kept.drop, of))?;
        }
        if what == Became::Retried {
            let sql = "INSERT INTO main.outbox_again (consumer, seq) VALUES (?1, ?2)";
            engine.own("outbox_again", |db| db.run(sql, of))?;
            engine.failures.borrow_mut().remove(&*parked.consumer);
        }
        let record = (seq, &*parked.kind, parked.scope);
        logs(tx, &parked.consumer, record, (what, None))?;
    }
    if what == Became::Retried {
        // Whoever has passed all there was sleeps until there is more.
        let mut kinds = hearing.iter().flat_map(|owed| owed.spec.subscribes);
        if let Some(kind) = kinds.find(|kind| kind.name() == given[0].kind) {
            tx.raise(Head::of(*kind));
        }
    }
    tx.raise(Head::PARKED);
    Ok(given)
}

/// Writes down what became of a record, by its place, its kind and whose it
/// is, for `consumer`.
pub(crate) fn logs(
    tx: &WriteTx<'_>,
    consumer: &str,
    (seq, kind, scope): (Seq, &str, Option<ScopeId>),
    (what, reason): (Became, Option<&str>),
) -> Result<(), StoreError> {
    let sql = "INSERT INTO main.outbox_log (consumer, seq, kind, scope_id, what, reason, at) \
               VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)";
    tx.engine().own("outbox_log", |db| {
        let scope = scope.map(|scope| scope.to_string());
        let now = number(tx.now().0)?;
        db.run(
            sql,
            params![
                consumer,
                number(seq.0)?,
                kind,
                scope,
                what.name(),
                reason,
                now
            ],
        )
    })?;
    Ok(())
}
