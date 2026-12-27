// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How long a call is answered again under its key: the Gate's record of it
//! and what its owner kept go at the same age, and whichever goes first, it
//! is not done twice and is not taken for another.

use sanctum::IDEMPOTENCY_RETENTION_MS;

use super::places::Draw;
use super::*;

const DAY_MS: u64 = 86_400_000;

/// An owner that keeps what it answered, each under its call's key and once.
#[derive(Clone, Default)]
struct Owner(Arc<Mutex<BTreeMap<String, String>>>);

impl Owner {
    /// Its kept answers have come to their age.
    fn forgets(&self) {
        self.0.lock().unwrap().clear();
    }

    fn kept(&self) -> usize {
        self.0.lock().unwrap().len()
    }
}

impl Home {
    /// Has `owner` do what the call says and keep its answer, or say what it
    /// answered before.
    async fn asks_of(&self, owner: &Owner, caller: &Caller, raw: RawCall, answer: &str) -> Outcome {
        let (first, again, answer) = (owner.clone(), owner.clone(), answer.to_owned());
        let first = move |call: Admitted<Draw>| -> BoxFuture<'static, Result<String, Refusal>> {
            let key = call.key().unwrap().key().to_owned();
            let before = first.0.lock().unwrap().insert(key, answer.clone());
            assert_eq!(before, None, "a first call met what another left");
            Box::pin(async move { Ok(answer) })
        };
        let repeat = move |call: Repeat<Draw>| -> BoxFuture<'static, Result<String, Refusal>> {
            let kept = again.0.lock().unwrap().get(call.key().key()).cloned();
            Box::pin(async move { kept.ok_or(Repeat::<Draw>::unanswerable()) })
        };
        let gate = self.sanctum.gate();
        gate.answer::<Draw>(caller, raw, first, repeat).await
    }

    /// Alice in a session of today.
    async fn today(&self) -> Caller {
        self.signs_in(&alice()).await.unwrap().0
    }
}

fn args(thread: u8) -> Value {
    json!({ "thread": prima::ThreadId::mint(1, [thread; 10]) })
}

fn call(thread: u8) -> RawCall {
    keyed("k1", args(thread))
}

fn said(answered: Outcome) -> String {
    serde_json::from_str(answered.unwrap().answer.get()).unwrap()
}

#[tokio::test]
async fn a_call_is_answered_again_for_thirty_days_and_is_another_after() {
    assert_eq!(IDEMPOTENCY_RETENTION_MS, 30 * DAY_MS);
    let (home, owner) = (home(), Owner::default());
    let me = home.alice().await;
    let since = testing::decided(&home.sanctum).await.len();
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "one").await), "one");

    // To the last moment of it, and for no other call.
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS - 1);
    let me = home.today().await;
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "two").await), "one");
    let taken = why(home.asks_of(&owner, &me, call(2), "two").await);
    assert_eq!(taken.1, "idempotency_key_reused");

    // Its record goes first, and the key is free, for this very call or for
    // another. What the owner still keeps of the last one is in nobody's way.
    home.clock.advance_ms(1);
    assert_eq!(said(home.asks_of(&owner, &me, call(2), "two").await), "two");
    assert_eq!(owner.kept(), 2);
    assert_eq!(
        said(home.asks_of(&owner, &me, call(2), "three").await),
        "two"
    );
    let taken = why(home.asks_of(&owner, &me, call(1), "three").await);
    assert_eq!(taken.1, "idempotency_key_reused");

    // Each that was let through is written down still, under the word it came
    // with: the first, the second, and two repeats that hold no key.
    let written = testing::decided(&home.sanctum).await.split_off(since);
    let done = written
        .iter()
        .filter(|it| it.idem.as_deref() == Some("k1") && it.ended == Some(Ok(())));
    assert_eq!(done.count(), 2);
}

/// The owner's answer goes first: the call was done, and nobody can say what
/// came of it. It is not done again until its key is free.
#[tokio::test]
async fn a_call_whose_kept_answer_went_first_is_uncertain_and_not_done_again() {
    let (home, owner) = (home(), Owner::default());
    let me = home.alice().await;
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "one").await), "one");
    owner.forgets();
    for _ in 0..2 {
        let lost = why(home.asks_of(&owner, &me, call(1), "two").await);
        assert_eq!(lost, at(Class::Uncertain, "answer_lost", Stage::Once));
    }
    assert_eq!(owner.kept(), 0);
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS);
    let me = home.today().await;
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "two").await), "two");
}

/// Interrupted, a call holds its key as long as one that was answered does.
/// While it is being answered it holds it however long that takes.
#[tokio::test]
async fn a_call_that_is_still_being_answered_keeps_its_key() {
    let (home, owner) = (home(), Owner::default());
    let me = home.alice().await;
    let at_work = home.sanctum.gate().admit::<Draw>(&me, call(1)).await;
    let at_work = at_work.map_err(|why| why.class()).unwrap();
    home.clock.advance_ms(2 * IDEMPOTENCY_RETENTION_MS);
    let me = home.today().await;
    let waits = why(home.asks_of(&owner, &me, call(1), "two").await);
    assert_eq!(waits.1, "call_in_progress");
    // Whoever did it is gone, and its key was due long ago.
    drop(at_work);
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "two").await), "two");

    let again = || keyed("k2", args(1));
    drop(home.sanctum.gate().admit::<Draw>(&me, again()).await);
    let lost = why(home.asks_of(&owner, &me, again(), "three").await);
    assert_eq!(lost.1, "answer_lost");
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS);
    let me = home.today().await;
    assert_eq!(
        said(home.asks_of(&owner, &me, again(), "three").await),
        "three"
    );
}

/// An owner of the home's own, whose rows no two calls of a person have under
/// one key: the thread the last one made stands, and another is made.
#[tokio::test]
async fn what_an_owner_has_one_of_for_each_key_is_made_by_both_calls() {
    let home = home();
    let me = home.alice().await;
    let makes = async |me: &Caller, title: &str| {
        let call = keyed("k1", json!({ "title": title }));
        let made = home.thread(me, "create", call).await;
        made.unwrap().answer.get().to_owned()
    };
    let first = makes(&me, "Studio").await;
    assert_eq!(makes(&me, "Studio").await, first);
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS);
    let me = home.today().await;
    let second = makes(&me, "Garden").await;
    assert_ne!(second, first);
    assert_eq!(makes(&me, "Garden").await, second);
}
