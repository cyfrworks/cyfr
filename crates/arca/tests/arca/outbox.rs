// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a commit owes other domains, and how each hears of it.

use std::sync::Arc;

use arca::{Delivery, MAX_FAILURES, Parked, RECORDS_KEPT};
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
                Reaction::More
            })
        }
        Some("panic") => panic!("a record it cannot take"),
        Some(_) => Err(StoreError::Internal.into()),
    }
}

/// Emits `payload` in the scope of `ids()`.
pub(super) async fn owe(
    store: &Store,
    source: &str,
    payload: serde_json::Value,
) -> Result<Seq, StoreError> {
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

/// Whoever keeps the last place there is as something begins tells what a
/// record says happened before from what happened since, and in the same
/// transaction as well.
#[tokio::test]
async fn what_begins_knows_which_records_are_of_what_happened_since() {
    let store = home(&testkit::clock()).await.store;
    let begins = async || {
        let begun = store.write(Lane::Normal, |tx| {
            tx.athanor(&testkit::athanor(tx, ids().0)).last_record()
        });
        begun.await.unwrap()
    };
    let first = begins().await;
    let before = owe(&store, "a", serde_json::json!({})).await.unwrap();
    let begun = begins().await;
    assert!(first < before && before <= begun);
    let within = store.write(Lane::Normal, |tx| {
        let rows = tx.athanor(&testkit::athanor(tx, ids().0));
        let before = rows.emit(changed("b", serde_json::json!({})))?;
        let begun = rows.last_record()?;
        let since = rows.emit(changed("c", serde_json::json!({})))?;
        Ok::<_, StoreError>([before, begun, since])
    });
    let [before, within, since] = within.await.unwrap();
    assert!(begun < before && before <= within && within < since);
}

/// Whoever comes upon a row before its consumer did learns what that is still
/// to be told of it, by the thing it is of and of nothing else.
#[tokio::test]
async fn what_a_consumer_is_still_to_be_told_of_one_thing_is_known() {
    let store = home(&testkit::clock()).await.store;
    let copier = Arc::new(Copier);
    let last = async |of: &'static str| {
        let last = store.write(Lane::Normal, move |tx| tx.last_told::<Copier>(of));
        let last = last.await.unwrap();
        last.map(|told| (told.seq, told.revision, told.is_passed))
    };
    assert_eq!(last("a").await, None);
    let first = owe(&store, "a", serde_json::json!({"note": 5}))
        .await
        .unwrap();
    owe(&store, "b", serde_json::json!({"note": 6}))
        .await
        .unwrap();
    assert_eq!(last("a").await, Some((first, Revision(1), false)));
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(first)));
    assert_eq!(last("a").await, Some((first, Revision(1), true)));
    assert!(matches!(last("b").await, Some((.., false))));
    assert_eq!(last("c").await, None);

    // One that it gave up on it is past, and not through with: nor while that is
    // to be tried again.
    store.deliver(&copier).await.unwrap();
    let lost = owe(&store, "d", serde_json::json!({"note": 7})).await;
    let lost = lost.unwrap();
    assert_eq!(testkit::gives_up::<Copier>(&store).await, lost);
    let not_yet = Some((lost, Revision(1), false));
    assert_eq!(last("d").await, not_yet);
    store.retry(lost).await.unwrap();
    assert_eq!(last("d").await, not_yet);
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(lost)));
    assert_eq!(last("d").await, Some((lost, Revision(1), true)));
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
async fn one_that_has_more_to_do_of_a_record_keeps_what_it_wrote() {
    let store = home(&testkit::clock()).await.store;
    let copier = Arc::new(Copier);
    let seq = owe(&store, "a", serde_json::json!({"do": "batches"}))
        .await
        .unwrap();
    for (delivery, kept, place) in [
        (Delivery::More(seq), vec![1], None),
        (Delivery::More(seq), vec![1, 2], None),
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

/// Whatever a consumer waits for: a record, or the time to try one again.
#[tokio::test]
async fn a_consumer_stops_with_the_home() {
    let clock = testkit::clock();
    for (payload, seen) in [
        (None, 0),
        (Some(serde_json::json!({})), 1),
        (Some(serde_json::json!({"do": "fail"})), 0),
    ] {
        let folder = Folder::new();
        let in_a_file = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
        let in_memory = home(&clock).await;
        for opening in [in_a_file, in_memory] {
            let (_stop, token) = Token::new();
            if let Some(payload) = payload.clone() {
                owe(&opening.store, "a", payload).await.unwrap();
            }
            let store = opening.store.clone();
            let consuming =
                tokio::spawn(async move { store.consume(Arc::new(Copier), token).await });
            // Until it is through with what there is, it is not idle.
            while standing(&opening.store).await.1.unwrap_or(0) < seen {
                tokio::task::yield_now().await;
            }
            for _ in 0..10 {
                tokio::task::yield_now().await;
            }
            assert!(!consuming.is_finished());
            opening.lease.release().await.unwrap();
            soon(consuming).await.unwrap();
        }
    }
}

/// Fails when its script says so, whichever record it is handed.
struct Scripted(std::sync::Mutex<Vec<bool>>);

impl Consumer for Scripted {
    type Domain = NoteTables;
    const SPEC: ConsumerSpec = Copier::SPEC;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let grant = testkit::athanor(tx, ids().0);
        add(&tx.athanor(&grant), record.seq().0 as i64, "it was done")?;
        let fails = self.0.lock().unwrap().pop();
        match fails {
            Some(true) => Err(StoreError::Internal.into()),
            Some(false) | None => Ok(Reaction::Done),
        }
    }
}

/// The tenth failure and a success of the same record, asked for at once.
/// The first of them decides, and the other finds it decided.
#[tokio::test]
async fn a_record_is_not_both_passed_and_given_up_on() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let store = admitted(opening).await.store;
    let seq = owe(&store, "a", serde_json::json!({})).await.unwrap();
    // Popped from the end: ten failures, and all is well after them.
    let consumer = Arc::new(Scripted(vec![true; MAX_FAILURES as usize].into()));
    for times in 1..MAX_FAILURES {
        let failed = store.deliver(&consumer).await;
        assert_eq!(failed, Ok(Delivery::Failed(seq, times)));
    }
    let both = tokio::join!(store.deliver(&consumer), store.deliver(&consumer));
    assert_eq!(both, (Ok(Delivery::Parked(seq)), Ok(Delivery::Idle)));
    assert_eq!(
        standing(&store).await,
        (vec![], Some(seq.0 as i64), vec![seq.0 as i64])
    );
}

/// Many at once, over records of which every third fails for good: each is
/// done once or given up on once, and never both.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn however_many_deliver_at_once_each_record_ends_one_way() {
    /// Fails at every third record, whoever delivers it.
    struct Thirds;
    impl Consumer for Thirds {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = Copier::SPEC;
        fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
            let grant = testkit::athanor(tx, ids().0);
            add(&tx.athanor(&grant), record.seq().0 as i64, "it was done")?;
            if record.seq().0 % 3 == 0 {
                return Err(StoreError::Internal.into());
            }
            Ok(Reaction::Done)
        }
    }
    const RECORDS: i64 = 12;
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let store = admitted(opening).await.store;
    for record in 0..RECORDS {
        owe(&store, &record.to_string(), serde_json::json!({}))
            .await
            .unwrap();
    }
    let consumer = Arc::new(Thirds);
    let deliverers = (0..8).map(|_| {
        let (store, consumer) = (store.clone(), consumer.clone());
        tokio::spawn(async move {
            let mut ended = Vec::new();
            loop {
                match store.deliver(&consumer).await.unwrap() {
                    Delivery::Idle => return ended,
                    Delivery::Passed(seq) => ended.push((seq.0 as i64, true)),
                    Delivery::Parked(seq) => ended.push((seq.0 as i64, false)),
                    Delivery::Failed(..) | Delivery::More(_) | Delivery::Waits(..) => {}
                }
            }
        })
    });
    let mut ended = Vec::new();
    for deliverer in deliverers.collect::<Vec<_>>() {
        ended.extend(soon(deliverer).await.unwrap());
    }
    ended.sort();
    let each: Vec<_> = (1..=RECORDS).map(|seq| (seq, seq % 3 != 0)).collect();
    assert_eq!(ended, each);
    let of = |well: bool| {
        let these = each.iter().filter(|(_, it)| *it == well);
        these.map(|(seq, _)| *seq).collect::<Vec<_>>()
    };
    assert_eq!(standing(&store).await, (of(true), Some(RECORDS), of(false)));
}

/// Two revisions past what SQLite keeps are not one.
#[tokio::test]
async fn a_revision_that_cannot_be_kept_is_refused() {
    let store = home(&testkit::clock()).await.store;
    let last = i64::MAX.unsigned_abs();
    let emit = |revision| {
        store.write(Lane::Normal, move |tx| {
            let record = OutboxRecord {
                source_revision: Revision(revision),
                ..changed("a", serde_json::json!({}))
            };
            tx.athanor(&testkit::athanor(tx, ids().0)).emit(record)
        })
    };
    assert_eq!(emit(last).await, Ok(Seq(1)));
    for past in [last + 1, last + 2, u64::MAX] {
        assert_eq!(emit(past).await, Err(StoreError::Internal), "{past}");
    }
    let copier = Arc::new(Copier);
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(Seq(1))));
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Idle));
}

/// Passes whatever it is handed.
pub(super) struct Other;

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

/// The last of them: it ends once the others did. It counts how often it is
/// asked, which is once for each transaction.
#[derive(Default)]
pub(super) struct Last(AtomicU64);

impl Last {
    fn asked(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }
}

impl Consumer for Last {
    type Domain = NoteTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "note.last",
        ..Copier::SPEC
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        self.0.fetch_add(1, Ordering::SeqCst);
        let through = record.passed_by_others(tx, &Self::SPEC)?;
        Ok(if through {
            Reaction::Done
        } else {
            Reaction::Wait
        })
    }
}

/// `NOTES` with all three of them.
pub(super) const THREE: &[DomainSpec] = &[
    PEOPLE,
    DomainSpec::of::<NoteTables>()
        .emitting(&[CHANGED])
        .consuming(&[Copier::SPEC, Other::SPEC, Last::SPEC]),
];

#[tokio::test]
async fn a_purge_waits_for_every_other_consumer_of_its_record() {
    let opening = testkit::opening_with_domains(&testkit::clock(), THREE);
    let store = admitted(opening).await.store;
    let (copier, other, last) = (Arc::new(Copier), Arc::new(Other), Arc::new(Last::default()));
    let well = owe(&store, "w", serde_json::json!({})).await.unwrap();
    assert_eq!(
        store.deliver(&last).await,
        Ok(Delivery::Waits(well, CHANGED))
    );
    store.deliver(&copier).await.unwrap();
    assert_eq!(
        store.deliver(&last).await,
        Ok(Delivery::Waits(well, CHANGED))
    );
    store.deliver(&other).await.unwrap();
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Passed(well)));

    let seq = owe(&store, "a", serde_json::json!({"do": "fail"}))
        .await
        .unwrap();
    assert_eq!(
        store.deliver(&last).await,
        Ok(Delivery::Waits(seq, CHANGED))
    );
    assert_eq!(store.deliver(&other).await, Ok(Delivery::Passed(seq)));
    // One that is behind may still be through with it.
    for _ in 1..MAX_FAILURES {
        store.deliver(&copier).await.unwrap();
    }
    assert_eq!(
        store.deliver(&last).await,
        Ok(Delivery::Waits(seq, CHANGED))
    );
}

/// What a record names is kept for as long as this says so: until each of its
/// consumers passed it, and for good where one gave up on it.
#[tokio::test]
async fn a_record_is_owed_until_everyone_is_through_with_it() {
    let opening = testkit::opening_with_domains(&testkit::clock(), THREE);
    let store = admitted(opening).await.store;
    let (copier, other, last) = (Arc::new(Copier), Arc::new(Other), Arc::new(Last::default()));
    let is_owed = async |source: &'static str| {
        let owed = store.write(Lane::Normal, move |tx| tx.is_owed(CHANGED, source));
        owed.await.unwrap()
    };
    assert!(!is_owed("w").await);
    owe(&store, "w", serde_json::json!({})).await.unwrap();
    store.deliver(&copier).await.unwrap();
    store.deliver(&other).await.unwrap();
    assert!(is_owed("w").await);
    store.deliver(&last).await.unwrap();
    assert!(!is_owed("w").await);

    let failing = serde_json::json!({"do": "fail"});
    owe(&store, "a", failing).await.unwrap();
    for _ in 0..MAX_FAILURES {
        store.deliver(&copier).await.unwrap();
    }
    store.deliver(&other).await.unwrap();
    store.deliver(&last).await.unwrap();
    assert!(is_owed("a").await && !is_owed("w").await);
}

/// It is past the record and never through with it, so whoever waits for it
/// gives up on the record as well, and not on those after it.
#[tokio::test]
async fn whoever_waits_for_one_that_gave_up_gives_up_too() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, THREE, &clock).unwrap();
    let Opening { store, lease, .. } = admitted(opening).await;
    let (copier, last) = (Arc::new(Copier), Arc::new(Last::default()));
    let mut told = store.signal(Head::PARKED);
    let lost = owe(&store, "a", serde_json::json!({"do": "fail"}))
        .await
        .unwrap();
    let whole = owe(&store, "b", serde_json::json!({})).await.unwrap();
    clock.advance_ms(5);
    for _ in 1..MAX_FAILURES {
        store.deliver(&copier).await.unwrap();
    }
    assert_eq!(store.parked().await, Ok(vec![]));
    assert!(!told.has_changed().unwrap());

    // It sleeps by now, or is about to.
    let (stop, token) = Token::new();
    let consuming = {
        let (store, last) = (store.clone(), last.clone());
        tokio::spawn(async move { store.consume(last, token).await })
    };
    while last.asked() == 0 {
        tokio::task::yield_now().await;
    }
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Parked(lost)));
    let of = |consumer: &str, why: &str| Parked {
        consumer: consumer.to_owned(),
        seq: lost,
        scope: Some(athanor_scope()),
        kind: CHANGED.name().to_owned(),
        at: clock.now(),
        reason: Some(why.to_owned()),
        undone: Copier::SPEC.undone,
        erases: false,
    };
    let both = vec![
        of("note.copier", "store_failed"),
        of("note.last", "another_gave_up"),
    ];
    // Whoever is told so finds it there.
    soon(async {
        while store.parked().await != Ok(both.clone()) {
            told.changed().await.unwrap();
        }
    })
    .await;
    // The next is not held up.
    store.deliver(&copier).await.unwrap();
    store.deliver(&Arc::new(Other)).await.unwrap();
    store.deliver(&Arc::new(Other)).await.unwrap();
    soon(place(&store, "note.last", whole)).await;
    stop.cancel();
    soon(consuming).await.unwrap();
    lease.release().await.unwrap();

    // Nobody saw to it, so the next opening says so too.
    let next = testkit::opening_in(&folder, None, THREE, &clock).unwrap();
    assert_eq!(next.store.parked().await, Ok(both));
}

/// Waits until `consumer` has passed `seq`.
async fn place(store: &Store, consumer: &'static str, seq: Seq) {
    loop {
        let read = store.read(move |tx| {
            let of = [("consumer", Value::Text(consumer))];
            tx.home::<NoteTables>().one::<Num>(PLACE, of)
        });
        if read.await.unwrap() == Some(Num(seq.0 as i64)) {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
    }
}

/// Waits until a consumer that counts in `count` was asked so many `times`,
/// and finds it asked no more.
async fn asked(store: &Store, count: &AtomicU64, times: u64) {
    while count.load(Ordering::SeqCst) < times {
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
    }
    // One that asked again and again would have by now, with the writer free
    // and with others at it.
    for _ in 0..50 {
        store
            .write(Lane::Normal, |_| Ok::<_, StoreError>(()))
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
    }
    assert_eq!(count.load(Ordering::SeqCst), times);
}

/// Each time it is asked is a transaction that nobody else writes in.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn one_that_waits_for_others_leaves_the_writer_alone_until_they_move() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, THREE, &clock).unwrap();
    let store = admitted(opening).await.store;
    let last = Arc::new(Last::default());
    let consume = || {
        let (store, last) = (store.clone(), last.clone());
        let (stop, token) = Token::new();
        let consuming = tokio::spawn(async move { store.consume(last, token).await });
        (stop, consuming)
    };
    let asked = |times| asked(&store, &last.0, times);
    let seq = owe(&store, "a", serde_json::json!({})).await.unwrap();
    let (stop, consuming) = consume();
    soon(asked(1)).await;
    // Another record is no reason to ask for this one again.
    owe(&store, "b", serde_json::json!({})).await.unwrap();
    soon(asked(1)).await;
    // It ends when it is told to, though it waits for others.
    stop.cancel();
    soon(consuming).await.unwrap();

    let (_stop, _consuming) = consume();
    soon(asked(2)).await;
    // Each of the others wakes it, and the last of them lets it go on: it is
    // at the next record, and waits there.
    store.deliver(&Arc::new(Copier)).await.unwrap();
    soon(asked(3)).await;
    store.deliver(&Arc::new(Other)).await.unwrap();
    soon(place(&store, "note.last", seq)).await;
    soon(asked(5)).await;
}

/// Whoever waits at a record of one kind is not asked again for one of
/// another, whether who passed that hears both kinds or the other alone.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn one_that_waits_is_woken_by_records_of_that_kind_alone() {
    const UNRELATED: RecordKind = RecordKind::new("note.unrelated");
    const MANY: u64 = 20;
    /// It waits at `CHANGED`, and has nothing to wait for at the other.
    #[derive(Default)]
    struct Waits(AtomicU64);
    impl Consumer for Waits {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = ConsumerSpec {
            subscribes: &[CHANGED, UNRELATED],
            ..Last::SPEC
        };
        fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
            self.0.fetch_add(1, Ordering::SeqCst);
            let is_over = record.is(UNRELATED) || record.passed_by_others(tx, &Self::SPEC)?;
            Ok(if is_over {
                Reaction::Done
            } else {
                Reaction::Wait
            })
        }
    }
    struct Both;
    impl Consumer for Both {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = ConsumerSpec {
            name: "note.both",
            ..Waits::SPEC
        };
        fn react<'x>(&self, _: &WriteTx<'x>, _: &Delivered<'x>) -> Result<Reaction, Refusal> {
            Ok(Reaction::Done)
        }
    }
    struct Alone;
    impl Consumer for Alone {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = ConsumerSpec {
            name: "note.alone",
            subscribes: &[UNRELATED],
            ..Copier::SPEC
        };
        fn react<'x>(&self, _: &WriteTx<'x>, _: &Delivered<'x>) -> Result<Reaction, Refusal> {
            Ok(Reaction::Done)
        }
    }

    let notes = DomainSpec::of::<NoteTables>()
        .emitting(&[CHANGED, UNRELATED])
        .consuming(&[Waits::SPEC, Both::SPEC, Alone::SPEC]);
    let opening = testkit::opening_with_domains(&testkit::clock(), &[PEOPLE, notes]);
    let store = admitted(opening).await.store;
    let many = store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        for number in 0..MANY {
            let record = OutboxRecord {
                kind: UNRELATED,
                ..changed(&number.to_string(), serde_json::json!({}))
            };
            tx.athanor(&grant).emit(record)?;
        }
        Ok::<_, StoreError>(())
    });
    many.await.unwrap();
    let seq = owe(&store, "a", serde_json::json!({})).await.unwrap();

    let waits = Arc::new(Waits::default());
    let (_stop, token) = Token::new();
    let _consuming = {
        let (store, waits) = (store.clone(), waits.clone());
        tokio::spawn(async move { store.consume(waits, token).await })
    };
    soon(asked(&store, &waits.0, MANY + 1)).await;
    let (both, alone) = (Arc::new(Both), Arc::new(Alone));
    for _ in 0..MANY {
        store.deliver(&alone).await.unwrap();
        store.deliver(&both).await.unwrap();
    }
    soon(asked(&store, &waits.0, MANY + 1)).await;
    assert_eq!(store.deliver(&both).await, Ok(Delivery::Passed(seq)));
    soon(asked(&store, &waits.0, MANY + 2)).await;
    soon(place(&store, "note.last", seq)).await;
}

#[tokio::test]
async fn one_that_waits_for_nobody_fails() {
    struct Waits;
    impl Consumer for Waits {
        type Domain = NoteTables;
        const SPEC: ConsumerSpec = Last::SPEC;
        fn react<'x>(&self, _: &WriteTx<'x>, _: &Delivered<'x>) -> Result<Reaction, Refusal> {
            Ok(Reaction::Wait)
        }
    }
    let opening = testkit::opening_with_domains(&testkit::clock(), THREE);
    let store = admitted(opening).await.store;
    let seq = owe(&store, "a", serde_json::json!({})).await.unwrap();
    let waits = Arc::new(Waits);
    store.deliver(&Arc::new(Copier)).await.unwrap();
    assert_eq!(
        store.deliver(&waits).await,
        Ok(Delivery::Waits(seq, CHANGED))
    );
    store.deliver(&Arc::new(Other)).await.unwrap();
    assert_eq!(store.deliver(&waits).await, Ok(Delivery::Failed(seq, 1)));
}

/// The places in the outbox of the home in `folder` that still have a record.
fn kept(folder: &Folder) -> Vec<i64> {
    let file = rusqlite::Connection::open(folder.join("home.db")).unwrap();
    let mut rows = file.prepare("SELECT seq FROM outbox ORDER BY seq").unwrap();
    let rows = rows.query_map([], |row| row.get(0)).unwrap();
    rows.map(Result::unwrap).collect()
}

/// What it says of the last record holds in the transaction that adds one, for
/// one that came to nothing, and once every record is gone.
#[tokio::test]
async fn the_last_record_is_known_by_its_place_for_as_long_as_the_home_is() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let Opening { store, cap, .. } = admitted(opening).await;
    let cap = Arc::new(cap);
    let last = async |adds: bool, stays: bool| {
        let cap = cap.clone();
        let (sent, seen) = std::sync::mpsc::channel();
        let read = store.write(Lane::Normal, move |tx| {
            let before = tx.security(&cap).last_record()?;
            if adds {
                let record = changed(&before.0.to_string(), serde_json::json!({}));
                tx.athanor(&testkit::athanor(tx, ids().0)).emit(record)?;
            }
            sent.send((before, tx.security(&cap).last_record()?))
                .unwrap();
            if stays {
                Ok(())
            } else {
                Err(StoreError::Internal)
            }
        });
        assert_eq!(read.await.is_ok(), stays);
        seen.recv().unwrap()
    };
    assert_eq!(last(false, true).await, (Seq(0), Seq(0)));
    assert_eq!(last(true, false).await, (Seq(0), Seq(1)));
    assert_eq!(last(true, true).await, (Seq(0), Seq(1)));
    assert_eq!(last(true, true).await, (Seq(1), Seq(2)));
    while store.deliver(&Arc::new(Copier)).await != Ok(Delivery::Idle) {}
    let file = rusqlite::Connection::open(folder.join("home.db")).unwrap();
    assert_eq!(file.execute("DELETE FROM outbox", []).unwrap(), 2);
    assert_eq!(last(false, true).await, (Seq(2), Seq(2)));
}

/// The writer does it by itself, more than one transaction's worth of them,
/// and a place is not used again though nothing is left.
#[tokio::test]
async fn records_that_everyone_passed_are_deleted_once_they_are_old() {
    const MANY: i64 = 600;
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let Opening {
        store, mut lease, ..
    } = admitted(opening).await;
    let copier = Arc::new(Copier);
    let many = store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        for number in 0..MANY {
            let record = changed(&number.to_string(), serde_json::json!({}));
            tx.athanor(&grant).emit(record)?;
        }
        Ok::<_, StoreError>(())
    });
    many.await.unwrap();
    while store.deliver(&copier).await != Ok(Delivery::Idle) {}
    // Whoever keeps the lease is all that asks anything of the writer.
    let mut minutes = async |many: u64| {
        for _ in 0..many * 12 {
            clock.pass_ms(5_000);
            lease.renew().await.unwrap();
        }
    };
    minutes(2).await;
    assert_eq!(kept(&folder).len() as i64, MANY);
    clock.advance_ms(RECORDS_KEPT.as_millis() as u64);
    minutes(2).await;
    let left = async || {
        while !kept(&folder).is_empty() {
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
    };
    soon(left()).await;
    let next = owe(&store, "next", serde_json::json!({"note": 1}))
        .await
        .unwrap();
    assert_eq!(next, Seq(MANY as u64 + 1));
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(next)));
}

/// A later release may have neither the consumer that gave up on it nor its
/// kind. Nobody lists it then, and it is still there, long after it was due to go,
/// until whoever opens the home lets go of it.
#[tokio::test]
async fn a_record_that_was_given_up_on_outlives_its_consumer_and_its_kind() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let Opening { store, lease, .. } = admitted(opening).await;
    let copier = Arc::new(Copier);
    let lost = owe(&store, "a", serde_json::json!({"do": "fail"}))
        .await
        .unwrap();
    for _ in 0..MAX_FAILURES {
        store.deliver(&copier).await.unwrap();
    }
    let given_up = vec![Parked {
        consumer: "note.copier".to_owned(),
        seq: lost,
        scope: Some(athanor_scope()),
        kind: CHANGED.name().to_owned(),
        at: clock.now(),
        reason: Some("store_failed".to_owned()),
        undone: Copier::SPEC.undone,
        erases: false,
    }];
    assert_eq!(store.parked().await, Ok(given_up.clone()));
    let well = owe(&store, "b", serde_json::json!({})).await.unwrap();
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(well)));
    lease.release().await.unwrap();
    drop(store);

    clock.advance_ms(RECORDS_KEPT.as_millis() as u64);
    let without = [PEOPLE, DomainSpec::of::<NoteTables>()];
    let later = testkit::opening_in(&folder, None, &without, &clock).unwrap();
    // The writer deletes what is owed to nobody behind its first job.
    let job = later.store.write(Lane::Normal, |_| Ok::<_, StoreError>(()));
    job.await.unwrap();
    let pruned = async || {
        while kept(&folder).len() > 1 {
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
    };
    soon(pruned()).await;
    assert_eq!(kept(&folder), [lost.0 as i64]);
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
            "is not kept in note_parked",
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
