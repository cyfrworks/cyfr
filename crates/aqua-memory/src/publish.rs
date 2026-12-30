// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.memory.publish`: makes what was captured findable, behind the
//! capture and never on its way.
//!
//! It is a consumer of the same records with a place of its own, so what a
//! closed home had captured and not published is published by the next
//! opening, and each scope is entered by what Sanctum says of it now. Of one
//! record it publishes everything its scope still has unpublished, one thing
//! at a time: a transaction hands out what to publish, what it means is
//! asked for with no transaction open, and the next one publishes that, if
//! it is still at the revision that was read and the home is still held.

use std::mem;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::{
    Consumer, ConsumerSpec, Delivered, Delivery, Head, Reaction, ScopedTx, Store, StoreError,
    Value, WriteTx,
};
use prima::task::Token;
use prima::{Refusal, Revision, ScopeId};
use sanctum::{Entered, Sanctum};
use tokio::time::sleep;

use crate::consumers::{CAPTURED, Capture, LEARNED_FROM};
use crate::embed::{Embedder, Meaning};
use crate::tables::{
    ADD_VECTOR, AquaMemoryTables, CURSORS, GIVEN_UP, ItemRow, PASSED, PUBLISH, PassedRow,
    UNPUBLISHED, integer,
};
use crate::words::distilled;

/// How long what a text means is waited for before it is published without.
const MEANT_WITHIN: Duration = Duration::from_secs(30);

/// One thing to publish, as it was read.
struct Draft {
    scope: ScopeId,
    source: String,
    place: u64,
    revision: Revision,
    captured: String,
}

impl Draft {
    /// The first of `rows` that is not published, if there is one.
    fn next(rows: &impl ScopedTx) -> Result<Option<Self>, Refusal> {
        let next: Option<ItemRow> = rows.one(UNPUBLISHED, ())?;
        Ok(next.and_then(|row| {
            Some(Self {
                scope: rows.scope(),
                source: row.source,
                place: row.place,
                revision: row.revision,
                captured: row.captured?,
            })
        }))
    }

    /// As it is published, but for what it means.
    fn projected(self) -> Projection {
        Projection {
            text: distilled(&self.captured),
            of: self,
            meaning: None,
        }
    }
}

/// The same as it is published.
struct Projection {
    of: Draft,
    text: String,
    meaning: Option<Meaning>,
}

/// What lies between two transactions.
#[derive(Default)]
enum Desk {
    #[default]
    Empty,
    /// The capture is not past the record yet.
    Behind,
    Draft(Draft),
    Ready(Projection),
}

/// What there is to do after a delivery.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Next {
    /// There is more now.
    Again,
    /// There is nothing before something else is captured.
    Wait,
    /// It failed, so many times in a row.
    Later(u32),
    /// The home is another's.
    Over,
}

pub(crate) struct Publish {
    sanctum: Arc<Sanctum>,
    embedder: Option<Arc<dyn Embedder>>,
    desk: Mutex<Desk>,
}

impl Publish {
    pub(crate) fn new(sanctum: Arc<Sanctum>, embedder: Option<Arc<dyn Embedder>>) -> Self {
        Self {
            sanctum,
            embedder,
            desk: Mutex::default(),
        }
    }

    fn desk(&self) -> MutexGuard<'_, Desk> {
        // Nothing panics while it holds this.
        self.desk.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Publishes what was captured until `token` is cancelled or the home is
    /// closed.
    pub(crate) async fn run(self: Arc<Self>, store: Store, token: Token) {
        let mut captured = store.signal(CAPTURED);
        // One that the capture gives up on it is past as well, and says so of
        // no commit of its own.
        let mut parked = store.signal(Head::PARKED);
        let mut troubled = 0;
        while !token.is_cancelled() {
            // What was captured by now, the delivery sees.
            captured.mark_unchanged();
            parked.mark_unchanged();
            let next = tokio::select! {
                () = token.cancelled() => return,
                next = self.once(&store) => next,
            };
            let waits = async {
                match next {
                    Ok(Next::Again) => {}
                    Ok(Next::Wait) => tokio::select! {
                        _ = captured.changed() => {}
                        _ = parked.changed() => {}
                    },
                    Ok(Next::Later(times)) => sleep(backoff(times)).await,
                    Ok(Next::Over) => token.cancelled().await,
                    Err(_) => sleep(backoff(troubled)).await,
                }
            };
            tokio::select! {
                () = token.cancelled() => return,
                () = waits => {}
            }
            troubled = if next.is_err() { troubled + 1 } else { 0 };
        }
    }

    /// One delivery, and what a text it handed out means.
    pub(crate) async fn once(self: &Arc<Self>, store: &Store) -> Result<Next, StoreError> {
        let delivered = store.deliver(self).await;
        // What a delivery that came to nothing left here is of nothing.
        let left = mem::take(&mut *self.desk());
        match delivered {
            Ok(Delivery::More(_)) => match left {
                Desk::Draft(draft) => {
                    let ready = self.projects(draft).await;
                    *self.desk() = Desk::Ready(ready);
                    Ok(Next::Again)
                }
                Desk::Behind => Ok(Next::Wait),
                Desk::Empty | Desk::Ready(_) => Ok(Next::Again),
            },
            Ok(Delivery::Passed(_) | Delivery::Parked(_)) => Ok(Next::Again),
            Ok(Delivery::Idle | Delivery::Waits(..)) => Ok(Next::Wait),
            Ok(Delivery::Failed(_, times)) => Ok(Next::Later(times)),
            Err(StoreError::NotOwner) => Ok(Next::Over),
            Err(why) => Err(why),
        }
    }

    /// What `draft` says, and what it means where that is known in time.
    async fn projects(&self, draft: Draft) -> Projection {
        let mut ready = draft.projected();
        if let Some(embedder) = &self.embedder {
            let (whose, text) = (ready.of.scope, &ready.text);
            ready.meaning = Meaning::of(&**embedder, whose, text, MEANT_WITHIN).await;
        }
        ready
    }

    /// Publishes what is ready of `rows`, and hands out what is next.
    fn step(
        &self,
        tx: &WriteTx<'_>,
        rows: &impl ScopedTx,
        ready: Option<Projection>,
    ) -> Result<Reaction, Refusal> {
        if let Some(ready) = ready.filter(|ready| ready.of.scope == rows.scope()) {
            ready.commit(rows, tx.fence())?;
        }
        let Some(draft) = Draft::next(rows)? else {
            return Ok(Reaction::Done);
        };
        *self.desk() = Desk::Draft(draft);
        Ok(Reaction::More)
    }
}

impl Projection {
    /// Writes it where it is found, by its words and by what it means, if
    /// what it was made from is still what there is. `fence` is of the lease
    /// that the transaction was found to hold.
    fn commit(&self, rows: &impl ScopedTx, fence: u64) -> Result<(), Refusal> {
        let source = ("source_event", Value::Text(&self.of.source));
        let published = [
            source,
            ("text", Value::Text(&self.text)),
            ("revision", integer(self.of.revision.0)),
            ("published_fence", integer(fence)),
        ];
        if rows.run(PUBLISH, published)?.0 == 0 {
            return Ok(());
        }
        if let Some(meaning) = &self.meaning {
            let bytes = meaning.bytes();
            let vector = [
                source,
                ("place", integer(self.of.place)),
                ("embedder", Value::Text(meaning.embedder())),
                ("vector", Value::Blob(&bytes)),
            ];
            rows.run(ADD_VECTOR, vector)?;
        }
        Ok(())
    }
}

/// Publishes everything of `rows` at once, each as if it meant `meaning`.
#[cfg(feature = "testkit")]
pub(crate) fn now(
    tx: &WriteTx<'_>,
    rows: &impl ScopedTx,
    meaning: Option<&Meaning>,
) -> Result<(), Refusal> {
    while let Some(draft) = Draft::next(rows)? {
        let mut ready = draft.projected();
        ready.meaning = meaning.cloned();
        ready.commit(rows, tx.fence())?;
    }
    Ok(())
}

/// Whether the capture is past `record`, however it came past it.
fn is_captured(tx: &WriteTx<'_>, record: &Delivered<'_>) -> Result<bool, StoreError> {
    let of = [("consumer", Value::Text(Capture::SPEC.name))];
    let passed: Option<PassedRow> = tx.home::<AquaMemoryTables>().one(PASSED, of)?;
    Ok(passed.is_some_and(|passed| passed.0 >= record.seq().0))
}

impl Consumer for Publish {
    type Domain = AquaMemoryTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.memory.publish",
        subscribes: LEARNED_FROM,
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "Something that is remembered may not be found yet.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let ready = match mem::take(&mut *self.desk()) {
            Desk::Ready(ready) => Some(ready),
            Desk::Empty | Desk::Behind | Desk::Draft(_) => None,
        };
        if !is_captured(tx, record)? {
            *self.desk() = Desk::Behind;
            return Ok(Reaction::More);
        }
        match self.sanctum.reactions().enter(tx, record)? {
            Entered::Athanor(grant) => self.step(tx, &tx.athanor(&grant), ready),
            Entered::Seats(seats) => match seats.first() {
                Some(seat) => self.step(tx, &tx.shared(seat), ready),
                None => Ok(Reaction::Done),
            },
            Entered::Nothing => Ok(Reaction::Done),
        }
    }
}

/// How long is waited after so many failures in a row.
fn backoff(times: u32) -> Duration {
    const FIRST: Duration = Duration::from_millis(100);
    const LONGEST: Duration = Duration::from_secs(30);
    FIRST.saturating_mul(1 << times.min(16)).min(LONGEST)
}
