// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What becomes of a record that a consumer gave up on, once whoever looks after
//! the home sees to it.

use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use arca::{Became, Delivery, LOG_KEPT, MAX_FAILURES, Unseen};
use prima::task::Token;
use prima::{Class, Reason, Seq};

use super::outbox::{Last, Other, THREE, owe};
use super::*;

/// `Copier`, which fails at everything until it is mended. Why it does names
/// something of a person's, as a refusal's words may, and once a name that no
/// code has.
#[derive(Default)]
struct Mended(AtomicBool);

const WHY: Refusal = Refusal::new(Class::Internal, Reason::new("note_lost"), "Alice's note");

impl Consumer for Mended {
    type Domain = NoteTables;
    const SPEC: ConsumerSpec = Copier::SPEC;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        if self.0.load(Ordering::SeqCst) {
            return outbox::copy(tx, record);
        }
        if record.source_id() == "read" {
            let read = r#""alices_secret""#;
            return Err(Refusal {
                reason: serde_json::from_str(read).unwrap(),
                ..WHY
            });
        }
        Err(WHY)
    }
}

impl Mended {
    fn mends(&self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

/// Has `consumer` give up on what it is owed next.
async fn gives_up<C: Consumer>(store: &Store, consumer: &Arc<C>, seq: Seq) {
    for times in 1..MAX_FAILURES {
        let failed = store.deliver(consumer).await;
        assert_eq!(failed, Ok(Delivery::Failed(seq, times)));
    }
    assert_eq!(store.deliver(consumer).await, Ok(Delivery::Parked(seq)));
}

/// Who has the records parked, and why each does.
async fn given_up(store: &Store) -> Vec<(String, Seq, Option<String>)> {
    let parked = store.parked().await.unwrap().into_iter();
    parked.map(|it| (it.consumer, it.seq, it.reason)).collect()
}

/// What was done about them, the first first.
async fn done(store: &Store) -> Vec<(String, Seq, Became)> {
    let done = store.seen_to(100).await.unwrap().into_iter().rev();
    done.map(|it| (it.consumer, it.seq, it.what)).collect()
}

fn note(number: i64) -> serde_json::Value {
    serde_json::json!({ "note": number })
}

async fn kept(store: &Store) -> Vec<i64> {
    let read = store.read(|tx| {
        let grant = testkit::athanor(tx, ids().0);
        notes(&tx.athanor(&grant))
    });
    read.await.unwrap()
}

/// It is handed again though later ones were passed, before what is new, and
/// once: whoever is asleep is woken for it. That it was tried again and passed
/// is said, and why it had failed is said by a name the code has and by nothing
/// else.
#[tokio::test]
async fn a_record_is_tried_again_and_passed_and_that_is_written_down() {
    let store = home(&testkit::clock()).await.store;
    let copier = Arc::new(Mended::default());
    let lost = owe(&store, "a", note(1)).await.unwrap();
    let read = owe(&store, "read", note(2)).await.unwrap();
    gives_up(&store, &copier, lost).await;
    gives_up(&store, &copier, read).await;
    let named = |seq, why: &str| ("note.copier".to_owned(), seq, Some(why.to_owned()));
    let both = [named(lost, "note_lost"), named(read, "unnamed")];
    assert_eq!(given_up(&store).await, both);
    assert_eq!(done(&store).await, []);

    copier.mends();
    let later = owe(&store, "b", note(3)).await.unwrap();
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(later)));
    assert_eq!(store.is_behind().await, Ok(false));
    let mut told = store.signal(Head::PARKED);
    let (stop, token) = Token::new();
    let consuming = {
        let (store, copier) = (store.clone(), copier.clone());
        tokio::spawn(async move { store.consume(copier, token).await })
    };
    tokio::task::yield_now().await;
    let again = store.retry(lost).await.unwrap();
    assert_eq!((again.len(), again[0].seq), (1, lost));
    soon(async {
        while kept(&store).await != [1, 3] {
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
    })
    .await;
    stop.cancel();
    soon(consuming).await.unwrap();
    assert!(told.has_changed().unwrap());
    told.mark_unchanged();
    assert_eq!(given_up(&store).await, both[1..]);
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Idle));
    let of = |what| ("note.copier".to_owned(), lost, what);
    assert_eq!(
        done(&store).await,
        [of(Became::Retried), of(Became::Passed)]
    );
    // What is seen to is there to be seen to no more.
    assert_eq!(store.retry(lost).await, Err(Unseen::NotParked));
    assert_eq!(store.dismiss(lost).await, Err(Unseen::NotParked));
    assert_eq!(store.dismiss(Seq(99)).await, Err(Unseen::NotParked));
}

/// It is owed until then, in the next opening too, and one that fails once more
/// is parked once more after as many tries. What comes after it is not lost.
#[tokio::test]
async fn a_record_that_fails_again_is_given_up_on_again() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let Opening { store, lease, .. } = admitted(opening).await;
    let copier = Arc::new(Mended::default());
    let lost = owe(&store, "a", note(1)).await.unwrap();
    gives_up(&store, &copier, lost).await;
    let later = owe(&store, "b", note(2)).await.unwrap();
    // It has failed at that one already, which counts for nothing here.
    let failed = store.deliver(&copier).await;
    assert_eq!(failed, Ok(Delivery::Failed(later, 1)));
    store.retry(lost).await.unwrap();
    assert_eq!(given_up(&store).await, []);
    assert_eq!(store.is_behind().await, Ok(true));
    let owed = store.write(Lane::Normal, |tx| tx.is_owed(CHANGED, "a"));
    assert_eq!(owed.await, Ok(true));
    lease.release().await.unwrap();
    drop(store);

    let next = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let store = next.store.clone();
    clock.advance_ms(7);
    gives_up(&store, &copier, lost).await;
    let parked = store.parked().await.unwrap();
    assert_eq!((parked.len(), parked[0].at), (1, clock.now()));
    let of = |what| ("note.copier".to_owned(), lost, what);
    assert_eq!(done(&store).await, [of(Became::Retried)]);
    copier.mends();
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(later)));
    assert_eq!(kept(&store).await, [2]);
}

/// Whoever waits for the others gave up with the one that did. Tried again, all
/// of them are: it waits as before, and is through once they are.
#[tokio::test]
async fn whoever_gave_up_with_another_waits_for_it_again() {
    let opening = testkit::opening_with_domains(&testkit::clock(), THREE);
    let store = admitted(opening).await.store;
    let (copier, last) = (Arc::new(Mended::default()), Arc::new(Last::default()));
    let lost = owe(&store, "a", note(1)).await.unwrap();
    store.deliver(&Arc::new(Other)).await.unwrap();
    gives_up(&store, &copier, lost).await;
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Parked(lost)));

    copier.mends();
    assert_eq!(store.retry(lost).await.map(|both| both.len()), Ok(2));
    let waits = Ok(Delivery::Waits(lost, CHANGED));
    assert_eq!(store.deliver(&last).await, waits);
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Passed(lost)));
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Passed(lost)));
    assert_eq!(given_up(&store).await, []);
}

/// One that waits for the others would take one that let go of it to be through
/// with it. So nobody lets go of a record while anyone has it still, and then
/// all who gave up on it do at once.
#[tokio::test]
async fn a_record_is_let_go_of_once_nobody_waits_for_it() {
    let clock = testkit::clock();
    let store = admitted(testkit::opening_with_domains(&clock, THREE))
        .await
        .store;
    let (copier, last) = (Arc::new(Mended::default()), Arc::new(Last::default()));
    let lost = owe(&store, "a", note(1)).await.unwrap();
    store.deliver(&Arc::new(Other)).await.unwrap();
    gives_up(&store, &copier, lost).await;
    assert_eq!(store.dismiss(lost).await, Err(Unseen::Owed));
    assert_eq!(given_up(&store).await.len(), 1);
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Parked(lost)));

    let let_go = store.dismiss(lost).await.unwrap();
    let undone: Vec<_> = let_go.iter().filter_map(|it| it.undone).collect();
    assert_eq!(undone, [Copier::SPEC.undone; 2]);
    assert_eq!(given_up(&store).await, []);
    copier.mends();
    assert_eq!(store.deliver(&copier).await, Ok(Delivery::Idle));
    assert_eq!(store.deliver(&last).await, Ok(Delivery::Idle));
    assert_eq!(kept(&store).await, Vec::<i64>::new());
    let owed = store.write(Lane::Normal, |tx| tx.is_owed(CHANGED, "a"));
    assert_eq!(owed.await, Ok(false));
    let of = |who: &str| (who.to_owned(), lost, Became::Dismissed);
    let both = [of("note.copier"), of("note.last")];
    assert_eq!(done(&store).await, both);
}

/// What became of it is kept as long as a decision is, and for as long as it
/// waits to be seen to.
#[tokio::test]
async fn what_became_of_a_record_is_kept_for_its_time() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let Opening { store, lease, .. } = admitted(opening).await;
    let copier = Arc::new(Mended::default());
    let gone = owe(&store, "a", note(1)).await.unwrap();
    gives_up(&store, &copier, gone).await;
    let waits = owe(&store, "b", note(2)).await.unwrap();
    gives_up(&store, &copier, waits).await;
    store.dismiss(gone).await.unwrap();
    lease.release().await.unwrap();
    drop(store);

    let logged = || {
        let rows = testkit::read_by_hand(&folder, "SELECT seq FROM outbox_log ORDER BY id");
        rows.into_iter()
            .map(|row| row[0].1.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(logged(), ["1", "2", "1"]);
    // The writer deletes what is old behind its first job.
    clock.advance_ms(LOG_KEPT.as_millis() as u64);
    let next = testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let job = next.store.write(Lane::Normal, |_| Ok::<_, StoreError>(()));
    job.await.unwrap();
    soon(async {
        while logged() != ["2"] {
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
    })
    .await;
    let why = Some("note_lost".to_owned());
    let left = [("note.copier".to_owned(), waits, why)];
    assert_eq!(given_up(&next.store).await, left);
}
