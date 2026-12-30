// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that has Memory in it, with an Aqua and an Opus a test lists.

use std::sync::Arc;

use aqua_core::CapturedTurn;
use aqua_memory::ops::memory::Remembered;
use aqua_memory::ops::{
    MemoryForget, MemoryForgetAnswer, MemoryHandlers, MemoryList, MemoryListAnswer, MemoryRecall,
    MemoryRecallAnswer,
};
use aqua_memory::testkit::{FakeCaptureSource, FakeRuns, SAYS, posted, turn_ended};
use aqua_memory::{AquaMemory, DOMAIN};
use arca::testkit::Clock;
use arca::{Lane, StoreError, WriteTx};
use opus::{Origin, RunEnd, RunState, RunView};
use prima::task::BoxFuture;
use prima::{
    AthanorId, Catalog, Class, EntryRef, GateRejection, Generation, MessageId, Operation, PersonId,
    Refusal, Revision, RunId, ScopeId, ScopeSet, SharedThreadId, ThreadId, ThreadRef, TurnId,
};
use sanctum::testing::{
    AllowGate, Fences, Inline, Parts, Rights, athanor_of, numbered, people, person, resident,
};
use sanctum::{
    Admitted, Answered, Caller, Execution, Place, RawCall, Sanctum, TurnClaim, unrepeatable,
};
use serde::de::DeserializeOwned;
use serde_json::json;
use serde_json::value::to_raw_value;

pub(crate) struct Home {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) rights: Rights,
    pub(crate) fences: Fences,
    pub(crate) clock: Clock,
    pub(crate) tasks: Arc<Inline>,
}

impl Home {
    /// Its people have their rows: a record is entered by those, whatever
    /// its Gate lets through.
    pub(crate) async fn new() -> Self {
        let (gate, clock) = (AllowGate::default(), arca::testkit::clock());
        let (rights, fences) = (gate.rights.clone(), Fences::default());
        let tasks = Arc::new(Inline::default());
        let parts = Parts {
            clock: clock.clone(),
            fences: Arc::new(fences.clone()),
            tasks: tasks.clone(),
            ..parts()
        };
        let sanctum = Arc::new(gate.sanctum(parts));
        // Whoever sits in a thread has their Aqua listen there, until a test
        // has them say otherwise.
        for person in people().seated {
            resident(&sanctum, person).await;
            for thread in [studio(), pair()] {
                rights.listens(person, thread, true);
            }
        }
        Self {
            sanctum,
            rights,
            fences,
            clock,
            tasks,
        }
    }

    pub(crate) fn memory(&self, source: FakeCaptureSource) -> Arc<AquaMemory> {
        self.memory_with(source, FakeRuns::default())
    }

    pub(crate) fn memory_with(&self, source: FakeCaptureSource, runs: FakeRuns) -> Arc<AquaMemory> {
        Arc::new(AquaMemory::scripted(self.sanctum.clone(), source, runs))
    }

    /// What `says` owes in a transaction of the home's.
    pub(crate) async fn commits(
        &self,
        says: impl FnOnce(&WriteTx<'_>) -> Result<(), StoreError> + Send + 'static,
    ) {
        let store = self.sanctum.store();
        store.write(Lane::Normal, says).await.unwrap();
    }

    /// Owes the record of each, in this order.
    pub(crate) async fn says(&self, scope: ScopeId, ids: impl IntoIterator<Item = MessageId>) {
        let ids: Vec<_> = ids.into_iter().collect();
        self.commits(move |tx| {
            ids.into_iter().try_for_each(|id| match scope {
                ScopeId::Athanor(athanor) => {
                    let grant = arca::testkit::athanor(tx, athanor);
                    posted(&tx.athanor(&grant), daily(), id)
                }
                ScopeId::Shared(thread) => {
                    // Whoever said it may be gone by the time it is heard.
                    let seat = arca::testkit::seated(tx, thread, people().seated[0]);
                    posted(&tx.shared(&seat), ThreadRef::Shared(thread), id)
                }
            })
        })
        .await;
    }

    pub(crate) async fn ends_turn(&self, turn: TurnId, revision: u64) {
        self.commits(move |tx| {
            let grant = arca::testkit::athanor(tx, mine());
            turn_ended(&tx.athanor(&grant), turn, revision)
        })
        .await;
    }

    /// One call by name, as a home's roster has it answered.
    async fn calls<O: Operation<Answer: DeserializeOwned>>(
        &self,
        caller: &Caller,
        args: serde_json::Value,
        first: impl FnOnce(Admitted<O>) -> BoxFuture<'static, Result<O::Answer, Refusal>>,
    ) -> Result<(O::Answer, ScopeSet), GateRejection> {
        let raw = RawCall::new(to_raw_value(&args).unwrap().into());
        let gate = self.sanctum.gate();
        let answered = gate.answer::<O>(caller, raw, first, unrepeatable::<O>);
        let Answered { answer, read, .. } = answered.await?;
        Ok((serde_json::from_str(answer.get()).unwrap(), read))
    }

    /// A step of a turn of `me`'s, asked beside `beside` or beside no thread.
    pub(crate) fn turn(&self, turn: TurnId, beside: Option<SharedThreadId>) -> Caller {
        let fence = Generation::FIRST;
        let step = Execution::Turn { turn, fence };
        self.fences.open(me(), step);
        let ThreadRef::Own(thread) = daily() else {
            unreachable!("a day's thread is one's own")
        };
        self.fences.acts_at(me(), step, Place::new(thread, beside));
        Caller::Turn(TurnClaim::new(turn, fence, me(), None))
    }

    /// What `caller` recalls, and everything it was read from.
    pub(crate) async fn recalls(
        &self,
        memory: &Arc<AquaMemory>,
        caller: &Caller,
        about: &str,
    ) -> (Vec<Remembered>, ScopeSet) {
        let memory = memory.clone();
        let recalled = self.calls::<MemoryRecall>(caller, json!({ "about": about }), |call| {
            Box::pin(async move { memory.recall(call).await })
        });
        let (MemoryRecallAnswer::Recalled { memories }, read) = recalled.await.unwrap();
        (memories, read)
    }

    /// The texts `who` recalls, in the order of their letters.
    pub(crate) async fn texts(
        &self,
        memory: &Arc<AquaMemory>,
        who: PersonId,
        about: &str,
    ) -> Vec<String> {
        let (memories, _) = self.recalls(memory, &person(who), about).await;
        let mut texts: Vec<_> = memories.into_iter().map(|it| it.text).collect();
        texts.sort();
        texts
    }

    pub(crate) async fn lists(
        &self,
        memory: &Arc<AquaMemory>,
        who: PersonId,
        args: serde_json::Value,
    ) -> Result<(Vec<Remembered>, Option<u64>), Class> {
        let (memory, caller) = (memory.clone(), person(who));
        let listed = self.calls::<MemoryList>(&caller, args, |call| {
            Box::pin(async move { memory.list(call).await })
        });
        let (MemoryListAnswer::Remembered { memories, next }, _) =
            listed.await.map_err(|why| why.class())?;
        Ok((memories, next))
    }

    /// Whether there was anything to forget.
    pub(crate) async fn forgets(
        &self,
        memory: &Arc<AquaMemory>,
        who: PersonId,
        args: serde_json::Value,
    ) -> Result<bool, Class> {
        let (memory, caller) = (memory.clone(), person(who));
        let forgotten = self.calls::<MemoryForget>(&caller, args, |call| {
            Box::pin(async move { memory.forget(call).await })
        });
        let (answer, _) = forgotten.await.map_err(|why| why.class())?;
        Ok(answer == MemoryForgetAnswer::Forgotten {})
    }
}

/// The parts of a home that has Memory's tables and operations.
pub(crate) fn parts() -> Parts {
    let parts = Parts {
        catalog: aqua_memory::ops::declare(Catalog::default()),
        ..Parts::default()
    };
    parts.with_domains(&[SAYS, DOMAIN])
}

pub(crate) fn me() -> PersonId {
    people().seated[0]
}

pub(crate) fn mine() -> AthanorId {
    athanor_of(me())
}

pub(crate) fn own() -> ScopeId {
    ScopeId::Athanor(mine())
}

/// The thread three people sit in.
pub(crate) fn studio() -> SharedThreadId {
    people().thread
}

/// The one the first two have between them.
pub(crate) fn pair() -> SharedThreadId {
    people().pair
}

fn daily() -> ThreadRef {
    ThreadRef::Own(ThreadId::mint(1, [1; 10]))
}

pub(crate) fn message_id(number: u64) -> MessageId {
    MessageId::mint(1, numbered(number))
}

pub(crate) fn turn_id() -> TurnId {
    TurnId::mint(1, [7; 10])
}

pub(crate) fn turn(revision: u64, text: &str, sources: ScopeSet) -> CapturedTurn {
    CapturedTurn {
        id: turn_id(),
        revision: Revision(revision),
        text: text.to_owned(),
        source_scopes: sources,
        waits: false,
    }
}

/// The same, which waits for its person.
pub(crate) fn waiting(revision: u64, text: &str, sources: ScopeSet) -> CapturedTurn {
    CapturedTurn {
        waits: true,
        ..turn(revision, text, sources)
    }
}

pub(crate) fn run(end: RunEnd, read: ScopeSet) -> RunView {
    RunView {
        id: RunId::mint(1, [8; 10]),
        entry: EntryRef::parse("r:local.weather:1.0.0").unwrap(),
        function: "today".to_owned(),
        changes: None,
        answered: None,
        state: RunState::Ended(end),
        origin: Origin::Schedule,
        standing: None,
        thread: None,
        parent: None,
        read_scopes: read,
        started_at: 1,
        ended_at: Some(2),
        uncertain_posts: Vec::new(),
    }
}
