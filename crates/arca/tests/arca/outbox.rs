// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a commit owes other domains, and how each hears of it.

use std::sync::Arc;

use arca::{Delivery, MAX_FAILURES};
use prima::Seq;
use prima::task::Token;

use super::*;

/// What `Copier` does with a record: `{"note": n}` is kept as a note of
/// that number, and `{"do": …}` ends in some other way.
pub(super) fn copy<'x>(tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
    assert!(record.is(CHANGED));
    let payload: std::collections::BTreeMap<String, serde_json::Value> = record.read()?;
    let Some(ScopeId::Athanor(athanor)) = record.scope() else {
        return Ok(Reaction::Done);
    };
    let grant = testkit::athanor(tx, athanor);
    let rows = tx.athanor(&grant);
    if let Some(note) = payload.get("note").and_then(serde_json::Value::as_i64) {
        add(&rows, note, record.source_id())?;
    }
    match payload.get("do").and_then(serde_json::Value::as_str) {
        None => Ok(Reaction::Done),
        // One batch for each time it is asked, and three in all.
        Some("batches") => {
            let done: Vec<i64> = notes(&rows)?;
            add(&rows, done.len() as i64 + 1, "a batch")?;
            Ok(if done.len() == 2 {
                Reaction::Done
            } else {
                Reaction::Again
            })
        }
        Some("panic") => panic!("a record it cannot take"),
        Some(_) => Err(StoreError::Internal.into()),
    }
}

/// Emits `payload` in the scope of `ids()`.
async fn owe(store: &Store, source: &str, payload: serde_json::Value) -> Result<Seq, StoreError> {
    let record = changed(source, payload);
    let owed = store.write(Lane::Normal, move |tx| {
        tx.athanor(&testkit::athanor(tx, ids().0)).emit(record)
    });
    owed.await
}

/// The notes there are, `Copier`'s place, and the records it gave up on.
async fn standing(store: &Store) -> (Vec<i64>, Option<i64>, Vec<i64>) {
    let read = store.read(|tx| {
        let me = [("consumer", Value::Text("note.copier"))];
        let home = tx.home::<NoteTables>();
        let place: Option<Num> = home.one(PLACE, me)?;
        let parked: Vec<Num> = home.many(PARKED, me)?;
        let grant = testkit::athanor(tx, ids().0);
        Ok::<_, StoreError>((
            notes(&tx.athanor(&grant))?,
            place.map(|Num(seq)| seq),
            parked.into_iter().map(|Num(seq)| seq).collect(),
        ))
    });
    read.await.unwrap()
}

#[tokio::test]
async fn a_record_commits_with_its_cause_and_a_reaction_with_its_cursor() {
    let store = home(&testkit::clock()).await.store;
    let copier = Arc::new(Copier);
    let heard = store.signal(Head::of(CHANGED));
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Idle));
    // One whose cause did not commit is not owed.
    let undone = store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        tx.athanor(&grant)
            .emit(changed("a", serde_json::json!({})))?;
        Err::<(), _>(StoreError::Unavailable)
    });
    undone.await.unwrap_err();
    assert_eq!(*heard.borrow(), 0);
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Idle));

    let first = owe(&store, "a", serde_json::json!({"note": 5}))
        .await
        .unwrap();
    let second = owe(&store, "b", serde_json::json!({"note": 6}))
        .await
        .unwrap();
    assert!(first < second);
    assert_eq!(*heard.borrow(), 2);
    // The same revision of the same thing is owed once.
    assert_eq!(
        owe(&store, "a", serde_json::json!({})).await,
        Err(StoreError::Constraint {
            statement: "outbox"
        })
    );
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(first)));
    assert_eq!(
        standing(&store).await,
        (vec![5], Some(first.0 as i64), vec![])
    );
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(second)));
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Idle));
    assert_eq!(
        standing(&store).await,
        (vec![5, 6], Some(second.0 as i64), vec![])
    );
}

#[tokio::test]
async fn a_record_is_handed_as_it_was_emitted() {
    struct Reads(std::sync::mpsc::Sender<String>);
    impl Consumer for Reads {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = Copier::SPEC;
        fn react<'x>(&self, _: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
            let payload: serde_json::Value = record.read()?;
            let told = format!(
                "{record:?}: {:?} {} {} {payload} {}",
                record.scope(),
                record.source_id(),
                record.source_revision().0,
                record.at().0
            );
            self.0.send(told).unwrap();
            Ok(Reaction::Done)
        }
    }
    let clock = testkit::clock();
    let opening = home(&clock).await;
    let store = opening.store.clone();
    owe(&store, "a", serde_json::json!({"b": [1]}))
        .await
        .unwrap();
    let cap = opening.cap;
    let of_the_home = store.write(Lane::Normal, move |tx| {
        tx.security(&cap)
            .emit(None, changed("home", serde_json::json!({})))
    });
    of_the_home.await.unwrap();
    // It is as old as what caused it, whenever it is delivered.
    clock.advance_ms(1_000);
    let (to, told) = std::sync::mpsc::channel();
    let reads = Arc::new(Reads(to));
    store.deliver(&reads).await.unwrap();
    store.deliver(&reads).await.unwrap();
    let at = testkit::EPOCH.0;
    assert_eq!(
        told.try_iter().collect::<Vec<_>>(),
        [
            format!(
                "record 1 of note.changed: Some({}) a 1 {{\"b\":[1]}} {at}",
                athanor_scope()
            ),
            format!("record 2 of note.changed: None home 1 {{}} {at}"),
        ]
    );
}

#[tokio::test]
async fn a_reaction_that_fails_is_undone_and_after_ten_times_passed_by() {
    let store = home(&testkit::clock()).await.store;
    let copier = Arc::new(Copier);
    let refused = owe(&store, "a", serde_json::json!({"note": 1, "do": "fail"}))
        .await
        .unwrap();
    let panics = owe(&store, "b", serde_json::json!({"note": 2, "do": "panic"}))
        .await
        .unwrap();
    let whole = owe(&store, "c", serde_json::json!({"note": 3}))
        .await
        .unwrap();
    for (record, parked) in [(refused, vec![1]), (panics, vec![1, 2])] {
        for times in 1..MAX_FAILURES {
            let failed = store.deliver(&copier).await;
            assert_eq!(failed, Ok(Delivery::Failed(record, times)));
            assert_eq!(standing(&store).await.0, Vec::<i64>::new());
        }
        assert_eq!(store.deliver(&copier).await, Ok(Delivery::Parked(record)));
        let place = Some(record.0 as i64);
        assert_eq!(standing(&store).await, (vec![], place, parked));
    }
    // The one after them is not held up.
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(whole)));
    assert_eq!(standing(&store).await.0, [3]);
}

#[tokio::test]
async fn one_that_asks_for_a_record_again_keeps_what_it_wrote() {
    let store = home(&testkit::clock()).await.store;
    let copier = Arc::new(Copier);
    let seq = owe(&store, "a", serde_json::json!({"do": "batches"}))
        .await
        .unwrap();
    for (delivery, kept, place) in [
        (Delivery::Again(seq), vec![1], None),
        (Delivery::Again(seq), vec![1, 2], None),
        (Delivery::Passed(seq), vec![1, 2, 3], Some(seq.0 as i64)),
        (Delivery::Idle, vec![1, 2, 3], Some(seq.0 as i64)),
    ] {
        assert_eq!(store.deliver(&copier).await, Ok(delivery));
        assert_eq!(standing(&store).await, (kept, place, vec![]));
    }
}

#[tokio::test]
async fn a_consumer_goes_on_from_its_cursor_in_the_next_opening() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let copier = Arc::new(Copier);
    let first = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    owe(&first.store, "a", serde_json::json!({"note": 1}))
        .await
        .unwrap();
    owe(&first.store, "b", serde_json::json!({"note": 2}))
        .await
        .unwrap();
    first.store.deliver(&copier).await.unwrap();
    first.lease.release().await.unwrap();
    assert_eq!(
        first.store.deliver(&copier).await,
        Err(StoreError::NotOwner)
    );
    let next = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    assert_eq!(
        next.store.deliver(&copier).await,
        Ok(Delivery::Passed(Seq(2)))
    );
    assert_eq!(next.store.deliver(&copier).await, Ok(Delivery::Idle));
    assert_eq!(standing(&next.store).await.0, [1, 2]);
}

/// Waits until `Copier`'s place is `seq`, by the signal of each commit.
async fn until(store: &Store, seq: Seq, mut heard: tokio::sync::watch::Receiver<u64>) {
    while standing(store).await.1 != Some(seq.0 as i64) {
        heard.changed().await.unwrap();
    }
}

#[tokio::test]
async fn a_consumer_takes_what_comes_until_it_is_told_to_stop() {
    const PASSED: Head = Head::new("note.passed");
    struct Tells;
    impl Consumer for Tells {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = Copier::SPEC;
        fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
            tx.home::<NoteTables>().signal(PASSED);
            copy(tx, record)
        }
    }
    let store = home(&testkit::clock()).await.store;
    // One that was there before it came, and fails the first time.
    owe(&store, "a", serde_json::json!({"note": 1}))
        .await
        .unwrap();
    let (stop, token) = Token::new();
    let consuming = {
        let store = store.clone();
        tokio::spawn(async move { store.consume(Arc::new(Tells), token).await })
    };
    soon(until(&store, Seq(1), store.signal(PASSED))).await;
    let heard = store.signal(PASSED);
    // It waits by now, or is about to, and hears of the next all the same.
    let next = owe(&store, "b", serde_json::json!({"note": 2}))
        .await
        .unwrap();
    soon(until(&store, next, heard)).await;
    assert_eq!(standing(&store).await.0, [1, 2]);
    stop.cancel();
    soon(consuming).await.unwrap();
}

#[tokio::test]
async fn a_consumer_stops_with_the_home() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let (_stop, token) = Token::new();
    // It fails, and waits to try again when the home is let go.
    owe(&opening.store, "a", serde_json::json!({"do": "fail"}))
        .await
        .unwrap();
    let store = opening.store.clone();
    let consuming = tokio::spawn(async move { store.consume(Arc::new(Copier), token).await });
    opening.lease.release().await.unwrap();
    soon(consuming).await.unwrap();
}

#[tokio::test]
async fn a_purge_waits_for_every_other_consumer_of_its_record() {
    struct Other;
    impl Consumer for Other {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = ConsumerSpec {
            name: "note.other",
            ..Copier::SPEC
        };
        fn react<'x>(&self, _: &WriteTx<'x>, _: &Delivered<'x>) -> Result<Reaction, Refusal> {
            Ok(Reaction::Done)
        }
    }
    /// The last of them: it ends once the others did.
    struct Last;
    impl Consumer for Last {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = ConsumerSpec {
            name: "note.last",
            ..Copier::SPEC
        };
        fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
            let through = record.passed_by_others(tx, &Self::SPEC)?;
            Ok(if through {
                Reaction::Done
            } else {
                Reaction::Again
            })
        }
    }
    let notes = NOTES.consuming(&[Copier::SPEC, Other::SPEC, Last::SPEC]);
    let opening = testkit::opening_with_domains(&testkit::clock(), &[PEOPLE, notes]);
    let store = admitted(opening).await.store;
    let (copier, other, last) = (Arc::new(Copier), Arc::new(Other), Arc::new(Last));
    let well = owe(&store, "w", serde_json::json!({})).await.unwrap();
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Again(well)));
    store.deliver(&copier).await.unwrap();
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Again(well)));
    store.deliver(&other).await.unwrap();
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Passed(well)));

    let seq = owe(&store, "a", serde_json::json!({"do": "fail"}))
        .await
        .unwrap();
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Again(seq)));
    assert_eq!(store.deliver(&other).await, Ok(Delivery::Passed(seq)));
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Again(seq)));
    // One that gave up on it is past it, and not through with it.
    for _ in 1..MAX_FAILURES {
        store.deliver(&copier).await.unwrap();
    }
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Parked(seq)));
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Again(seq)));
}

#[tokio::test]
async fn a_kind_or_a_consumer_no_domain_declared_is_refused() {
    let clock = testkit::clock();
    let quiet = [PEOPLE, DomainSpec::of::<NoteTables>()];
    let store = testkit::opening_with_domains(&clock, &quiet).store;
    let owed = owe(&store, "a", serde_json::json!({})).await;
    assert_eq!(owed, Err(StoreError::Internal));
    let delivered = store.deliver(&Arc::new(Copier)).await;
    assert_eq!(delivered, Err(StoreError::Internal));
}

#[test]
fn a_consumers_tables_are_its_domains_own_and_as_arca_writes_them() {
    testkit::check_consumer::<Copier>();
    let with = |spec: ConsumerSpec| {
        let notes = NOTES.consuming(vec![spec].leak());
        testkit::unfit(&[PEOPLE, notes])
    };
    assert_eq!(with(Copier::SPEC), None);
    let spec = Copier::SPEC;
    for (spec, why) in [
        (
            ConsumerSpec {
                cursors: "note_items",
                ..spec
            },
            "is no table of its domain's",
        ),
        (
            ConsumerSpec {
                cursors: "outbox",
                ..spec
            },
            "is no table of its domain's",
        ),
        (
            ConsumerSpec {
                cursors: "note_parked",
                ..spec
            },
            "ON CONFLICT",
        ),
        (
            ConsumerSpec {
                parked: "note_cursors",
                ..spec
            },
            "no column named at",
        ),
        (
            ConsumerSpec {
                subscribes: &[],
                ..spec
            },
            "it hears nothing",
        ),
    ] {
        let found = with(spec);
        assert!(
            found
                .as_ref()
                .is_some_and(|found| { found.starts_with("note.copier: ") && found.contains(why) }),
            "{spec:?} is refused for {found:?}, not {why}"
        );
    }
}
