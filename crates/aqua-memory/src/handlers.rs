// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations Memory owns.

use std::time::Duration;

use arca::{SeatCheck, Tx};
use prima::task::BoxFuture;
use prima::{Operation, Refusal, ScopeId, ScopeSet, ThreadRef, answer};
use sanctum::{Admitted, Sanctum};

use crate::AquaMemory;
use crate::embed::Meaning;
use crate::learned::{Kind, forgets};
use crate::memory::{MAX_HITS, Memory, MemoryHit, Open, PAGE, RecallQuery};
use crate::ops::memory::{Remembered, RememberedKind};
use crate::ops::{
    MemoryForget, MemoryForgetAnswer, MemoryHandlers, MemoryList, MemoryListAnswer, MemoryRecall,
    MemoryRecallAnswer,
};

/// How many are found where nobody says how many.
const USUAL_HITS: usize = 10;
/// How long what somebody asks for means is waited for. They wait too.
const MEANT_WITHIN: Duration = Duration::from_secs(2);

/// A thing that is remembered, as an answer says it.
fn remembered(hit: &MemoryHit) -> Remembered {
    Remembered {
        at: hit.at,
        kind: match hit.kind {
            Kind::Person => RememberedKind::Person,
            Kind::Aqua => RememberedKind::Aqua,
            Kind::Turn => RememberedKind::Turn,
            Kind::Run => RememberedKind::Run,
        },
        memory: hit.source.clone(),
        text: hit.text.clone(),
        thread: match hit.learned_in {
            ScopeId::Shared(thread) => Some(thread),
            ScopeId::Athanor(_) => None,
        },
    }
}

/// As many of `hits` as one answer to `call` holds, from the first. Whoever is
/// told of them has read all they were written from.
fn told<O: Operation>(call: &Admitted<O>, hits: &[MemoryHit]) -> Vec<Remembered> {
    let room = answer::room(call.execution().is_some());
    let (memories, _) = answer::page(hits.iter().map(remembered).collect(), PAGE, room);
    // Of the one past the end they are told that it is there.
    for hit in hits.iter().take(memories.len() + 1) {
        for scope in hit.source_scopes.iter().chain([&hit.learned_in]) {
            call.drew_on(*scope);
        }
    }
    memories
}

/// Those of `seats` whose threads are looked in for `call`: where its person has
/// their Aqua listen, and the one thread a turn was asked beside, which its
/// person asked it about.
fn heard<'x, O: Operation>(
    sanctum: &Sanctum,
    tx: &impl Tx<'x>,
    call: &Admitted<O>,
    seats: &[SeatCheck<'x>],
) -> Result<ScopeSet, Refusal> {
    let (threads, place) = (sanctum.shared_threads(), call.place(tx)?);
    let mut heard = ScopeSet::new();
    for seat in seats {
        let thread = seat.thread();
        let asked_there = place.is_some_and(|it| it.is_of(ThreadRef::Shared(thread)));
        if asked_there || threads.aqua_listens(tx, seat)? {
            heard.insert(ScopeId::Shared(thread));
        }
    }
    Ok(heard)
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
            let sanctum = self.sanctum.clone();
            let recalled = store.read(move |tx| {
                let (own, seats) = (call.enter(tx)?, call.seats(tx)?);
                let heard = heard(&sanctum, tx, &call, &seats)?;
                let seated: Vec<_> = seats.iter().map(|seat| tx.shared(seat)).collect();
                let is_heard = |scope| heard.contains(&scope);
                let hits = Memory::recall(&tx.athanor(&own), &seated, is_heard, &query)?;
                Ok(MemoryRecallAnswer::Recalled {
                    memories: told(&call, &hits),
                })
            });
            recalled.await
        })
    }

    fn list(&self, call: Admitted<MemoryList>) -> BoxFuture<'_, Result<MemoryListAnswer, Refusal>> {
        Box::pin(async move {
            let listed = self.sanctum.store().read(move |tx| {
                let before = call.args().before;
                let (own, seats) = (call.enter(tx)?, call.seats(tx)?);
                let own = tx.athanor(&own);
                let seated: Vec<_> = seats.iter().map(|seat| tx.shared(seat)).collect();
                let open = Open::of(&own, &seated);
                let found = match call.args().thread {
                    None => Memory::list(&own, &open, before)?,
                    Some(thread) => {
                        let rows = tx.shared(&call.seat(tx, thread)?);
                        Memory::list(&rows, &open, before)?
                    }
                };
                let (places, hits): (Vec<_>, Vec<_>) = found.into_iter().unzip();
                let memories = told(&call, &hits);
                let more = hits.len() > memories.len();
                let next = places[..memories.len()].last().filter(|_| more).copied();
                Ok(MemoryListAnswer::Remembered { memories, next })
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
