// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Nothing is left of what was remembered in an erased scope, and nothing of
//! any other is touched. The home decides by its own rows here, since they
//! say what is being erased.

use std::sync::Arc;

use aqua_memory::testkit::{FakeCaptureSource, FakeEmbedder, FakeRuns, message_of, posted};
use aqua_memory::{AquaMemory, Meaning, Memory, RecallQuery};
use arca::{Delivery, Lane, OutboxRecord, ScopedTx, StoreError};
use prima::{
    PersonId, Refusal, Revision, ScopeId, ScopeSet, Seq, SharedThreadId, ThreadId, ThreadRef,
};
use sanctum::testing::{LiveGate, athanor_of, erasing, neighbour, purging, sits};
use sanctum::{SHARED_THREAD_PURGING, Sanctum};

use crate::support::{message_id, parts, studio};

struct Rows {
    sanctum: Arc<Sanctum>,
    people: [PersonId; 2],
}

/// Two people, whose athanors and whose shared thread hold the same words.
async fn home() -> Rows {
    let sanctum = Arc::new(LiveGate.sanctum(parts()));
    let people = [neighbour(&sanctum, 1).await, neighbour(&sanctum, 2).await];
    sits(&sanctum, studio(), &people).await;
    Rows { sanctum, people }
}

impl Rows {
    fn scopes(&self) -> [ScopeId; 3] {
        let [one, other] = self.people.map(|it| ScopeId::Athanor(athanor_of(it)));
        [one, other, ScopeId::Shared(studio())]
    }

    fn memory(&self, source: FakeCaptureSource) -> AquaMemory {
        let embedder = FakeEmbedder::default().alike(&["milk", "dairy"]);
        AquaMemory::scripted(self.sanctum.clone(), source, FakeRuns::default())
            .embedded_by(Arc::new(embedder))
    }

    /// Has each scope remember `each` messages.
    async fn remember(&self, each: u64) -> AquaMemory {
        let mut source = FakeCaptureSource::default();
        let mut owed = Vec::new();
        for (scope, at) in self.scopes().into_iter().zip(0..) {
            for number in 1 + at * each..=(at + 1) * each {
                source = source.message(scope, message_of(number, "Oat milk", ScopeSet::new()));
                owed.push((scope, message_id(number)));
            }
        }
        let person = self.people[0];
        let says = self.sanctum.store().write(Lane::Normal, move |tx| {
            owed.into_iter().try_for_each(|(scope, id)| match scope {
                ScopeId::Athanor(athanor) => {
                    let grant = arca::testkit::athanor(tx, athanor);
                    let thread = ThreadRef::Own(ThreadId::mint(1, [1; 10]));
                    posted(&tx.athanor(&grant), thread, id)
                }
                ScopeId::Shared(thread) => {
                    let seat = arca::testkit::seated(tx, thread, person);
                    posted(&tx.shared(&seat), ThreadRef::Shared(thread), id)
                }
            })
        });
        let said: Result<(), StoreError> = says.await;
        said.unwrap();
        let memory = self.memory(source);
        memory.catches_up().await.unwrap();
        memory
    }

    /// How many each scope still finds, by words and by meaning, whoever may
    /// ask: the witnesses are a test's.
    async fn left(&self) -> [usize; 3] {
        let ([one, other], person) = (self.people.map(athanor_of), self.people[0]);
        let left = self.sanctum.store().read(move |tx| {
            let nobody =
                arca::testkit::athanor(tx, athanor_of(sanctum::testing::people().seated[2]));
            let seat = arca::testkit::seated(tx, studio(), person);
            let [one, other] = [one, other].map(|it| arca::testkit::athanor(tx, it));
            let count = |own, seated: &[_]| {
                let query = |words: &str, meaning| RecallQuery {
                    words: words.to_owned(),
                    meaning,
                    limit: 50,
                };
                let worded =
                    Memory::recall(&tx.athanor(own), seated, |_| true, &query("milk", None))?;
                let meaning = Meaning::new("words-alike", &[1.0]);
                let meant =
                    Memory::recall(&tx.athanor(own), seated, |_| true, &query("", meaning))?;
                assert_eq!(worded.len(), meant.len());
                Ok::<_, Refusal>(worded.len())
            };
            Ok::<_, Refusal>([
                count(&one, &[])?,
                count(&other, &[])?,
                count(&nobody, &[tx.shared(&seat)])?,
            ])
        });
        left.await.unwrap()
    }

    /// Has `thread` be erased from here on, and owes the record that says so.
    async fn owes_purge(&self, thread: SharedThreadId) {
        erasing(&self.sanctum, thread).await;
        let person = self.people[0];
        let owed = self.sanctum.store().write(Lane::Control, move |tx| {
            let seat = arca::testkit::seated(tx, thread, person);
            tx.shared(&seat).emit(OutboxRecord {
                kind: SHARED_THREAD_PURGING,
                source_id: thread.to_string(),
                source_revision: Revision(1),
                payload: serde_json::Value::Null,
            })
        });
        owed.await.unwrap();
    }
}

#[tokio::test]
async fn an_erased_athanor_is_remembered_no_more() {
    let home = home().await;
    let memory = home.remember(3).await;
    assert_eq!(home.left().await, [3, 3, 3]);
    purging(&home.sanctum, home.people[0]).await;
    assert!(matches!(memory.purges().await, Ok(Delivery::Passed(_))));
    assert_eq!(home.left().await, [0, 3, 3]);
    assert_eq!(memory.purges().await, Ok(Delivery::Idle));
}

/// Nobody need sit there: the capability to delete is asked for, and no
/// seat.
#[tokio::test]
async fn an_erased_thread_nobody_sits_in_is_remembered_no_more() {
    let home = home().await;
    let memory = home.remember(2).await;
    sits(&home.sanctum, studio(), &[]).await;
    home.owes_purge(studio()).await;
    assert!(matches!(memory.purges().await, Ok(Delivery::Passed(_))));
    assert_eq!(home.left().await, [2, 2, 0]);
}

/// Many rows go in several commits, and the record is passed with the last.
#[tokio::test]
async fn an_athanor_that_remembers_much_is_erased_in_batches() {
    let home = home().await;
    let memory = home.remember(300).await;
    purging(&home.sanctum, home.people[1]).await;
    // Each has a row, and one for what it means.
    assert!(matches!(memory.purges().await, Ok(Delivery::More(_))));
    assert!(matches!(memory.purges().await, Ok(Delivery::Passed(_))));
    assert_eq!(home.left().await, [50, 0, 50]);
}

/// A record that says so of a scope that is not being erased deletes
/// nothing.
#[tokio::test]
async fn a_scope_that_is_not_being_erased_is_kept() {
    let home = home().await;
    let memory = home.remember(1).await;
    let athanor = athanor_of(home.people[0]);
    let owed = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        tx.athanor(&grant).emit(OutboxRecord {
            kind: sanctum::ATHANOR_PURGING,
            source_id: athanor.to_string(),
            source_revision: Revision(1),
            payload: serde_json::Value::Null,
        })
    });
    assert_eq!(owed.await, Ok::<_, StoreError>(Seq(4)));
    assert_eq!(memory.purges().await, Ok(Delivery::Failed(Seq(4), 1)));
    assert_eq!(home.left().await, [1, 1, 1]);
}
