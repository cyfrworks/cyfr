// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations Memory owns.

use std::time::Duration;

use arca::{ReadTx, ScopedTx, SeatCheck, Value};
use prima::task::BoxFuture;
use prima::{Class, Operation, Refusal, ScopeId};
use sanctum::Admitted;

use crate::AquaMemory;
use crate::embed::Meaning;
use crate::learned::Kind;
use crate::memory::{MAX_HITS, Memory, MemoryHit, Open, RecallQuery};
use crate::ops::memory::{Remembered, RememberedKind};
use crate::ops::{
    MemoryForget, MemoryForgetAnswer, MemoryHandlers, MemoryList, MemoryListAnswer, MemoryRecall,
    MemoryRecallAnswer,
};
use crate::tables::{AquaMemoryTables, DROP_ITEM, DROP_VECTOR, THREADS, ThreadRow};

/// How many are found where nobody says how many.
const USUAL_HITS: usize = 10;
/// How long what somebody asks for means is waited for. They wait too.
const MEANT_WITHIN: Duration = Duration::from_secs(2);

/// The seat of whoever calls in each shared thread that anything here is of,
/// where they have one now. The home's list says which to ask for, and
/// Sanctum says which there are.
fn seats<'x, O: Operation>(
    call: &Admitted<O>,
    tx: &ReadTx<'x>,
) -> Result<Vec<SeatCheck<'x>>, Refusal> {
    let threads: Vec<ThreadRow> = tx.home::<AquaMemoryTables>().many(THREADS, ())?;
    let mut seats = Vec::new();
    for ThreadRow(thread) in threads {
        match call.seat(tx, thread) {
            Ok(seat) => seats.push(seat),
            Err(why) if why.class == Class::NotFound => {}
            Err(why) => return Err(why),
        }
    }
    Ok(seats)
}

/// `hits` as they are answered. Whoever is answered has read all that each
/// was written from, too.
fn told<O: Operation>(call: &Admitted<O>, hits: Vec<MemoryHit>) -> Vec<Remembered> {
    let told = |hit: MemoryHit| {
        for scope in hit.source_scopes.iter().chain([&hit.learned_in]) {
            call.drew_on(*scope);
        }
        Remembered {
            at: hit.at,
            kind: match hit.kind {
                Kind::Person => RememberedKind::Person,
                Kind::Aqua => RememberedKind::Aqua,
                Kind::Turn => RememberedKind::Turn,
                Kind::Run => RememberedKind::Run,
            },
            memory: hit.source,
            text: hit.text,
            thread: match hit.learned_in {
                ScopeId::Shared(thread) => Some(thread),
                ScopeId::Athanor(_) => None,
            },
        }
    };
    hits.into_iter().map(told).collect()
}

/// Forgets what was learned from `source`, and answers whether there was
/// anything.
fn forgets(rows: &impl ScopedTx, source: &str) -> Result<bool, Refusal> {
    let of = [("source_event", Value::Text(source))];
    rows.run(DROP_VECTOR, of)?;
    Ok(rows.run(DROP_ITEM, of)?.0 > 0)
}

impl MemoryHandlers for AquaMemory {
    fn recall(
        &self,
        call: Admitted<MemoryRecall>,
    ) -> BoxFuture<'_, Result<MemoryRecallAnswer, Refusal>> {
        Box::pin(async move {
            let store = self.sanctum.store();
            let about = call.args().about.clone();
            let limit = call.args().limit.map_or(USUAL_HITS, |limit| {
                usize::try_from(limit).unwrap_or(MAX_HITS)
            });
            let (call, meaning) = match &self.embedder {
                None => (call, None),
                Some(embedder) => {
                    let whose = store.read(move |tx| {
                        let own = ScopeId::Athanor(call.enter(tx)?.athanor());
                        Ok::<_, Refusal>((call, own))
                    });
                    let (call, own) = whose.await?;
                    let meaning = Meaning::of(&**embedder, own, &about, MEANT_WITHIN).await;
                    (call, meaning)
                }
            };
            let query = RecallQuery {
                words: about,
                meaning,
                limit,
            };
            let recalled = store.read(move |tx| {
                let (own, seats) = (call.enter(tx)?, seats(&call, tx)?);
                let seated: Vec<_> = seats.iter().map(|seat| tx.shared(seat)).collect();
                let hits = Memory::recall(&tx.athanor(&own), &seated, &query)?;
                Ok(MemoryRecallAnswer::Recalled {
                    memories: told(&call, hits),
                })
            });
            recalled.await
        })
    }

    fn list(&self, call: Admitted<MemoryList>) -> BoxFuture<'_, Result<MemoryListAnswer, Refusal>> {
        Box::pin(async move {
            let listed = self.sanctum.store().read(move |tx| {
                let before = call.args().before;
                let (own, seats) = (call.enter(tx)?, seats(&call, tx)?);
                let own = tx.athanor(&own);
                let seated: Vec<_> = seats.iter().map(|seat| tx.shared(seat)).collect();
                let open = Open::of(&own, &seated);
                let page = match call.args().thread {
                    None => Memory::list(&own, &open, before)?,
                    Some(thread) => {
                        let rows = tx.shared(&call.seat(tx, thread)?);
                        Memory::list(&rows, &open, before)?
                    }
                };
                Ok(MemoryListAnswer::Remembered {
                    memories: told(&call, page.hits),
                    next: page.next,
                })
            });
            listed.await
        })
    }

    fn forget(
        &self,
        call: Admitted<MemoryForget>,
    ) -> BoxFuture<'_, Result<MemoryForgetAnswer, Refusal>> {
        Box::pin(async move {
            let forgotten = self.sanctum.store().write(call.lane(), move |tx| {
                let source = &call.args().memory;
                match call.args().thread {
                    None => forgets(&tx.athanor(&call.enter(tx)?), source),
                    Some(thread) => forgets(&tx.shared(&call.seat(tx, thread)?), source),
                }
            });
            Ok(if forgotten.await? {
                MemoryForgetAnswer::Forgotten {}
            } else {
                MemoryForgetAnswer::Absent {}
            })
        })
    }
}
