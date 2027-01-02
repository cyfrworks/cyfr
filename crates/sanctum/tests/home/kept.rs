// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How long a call is answered again under its key: the Gate's record of it
//! and what its owner kept go at the same age, and whichever goes first, it
//! is not done twice and is not taken for another. The record goes whole, with
//! the key and with what the answer was read from, and its number goes to no
//! other.

use arca::testkit::read_by_hand;
use sanctum::IDEMPOTENCY_RETENTION_MS;
use tokio::sync::oneshot;

use super::places::Draw;
use super::restore::closed;
use super::*;

const DAY_MS: u64 = 86_400_000;

/// An owner that keeps what it answered, each under its call's key and once.
#[derive(Clone, Default)]
pub(super) struct Owner(Arc<Mutex<BTreeMap<String, String>>>);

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
    pub(super) async fn asks_of(
        &self,
        owner: &Owner,
        caller: &Caller,
        raw: RawCall,
        answer: &str,
    ) -> Outcome {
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
    pub(super) async fn today(&self) -> Caller {
        self.signs_in(&alice()).await.unwrap().0
    }

    /// How many decisions the home drops now.
    async fn drops(&self) -> usize {
        testing::forget(&self.sanctum).await
    }

    /// The number of the last decision.
    pub(super) async fn last(&self) -> u64 {
        testing::last_decision(&self.sanctum).await
    }
}

/// What the closed home in `folder` keeps of its decisions, in order: the
/// number, the key and the scopes of each.
fn left(folder: &Folder) -> Vec<[String; 3]> {
    let sql = "SELECT decision_id, idem, read_scopes FROM sanctum_decisions ORDER BY decision_id";
    let rows = read_by_hand(&folder.0, sql).into_iter();
    rows.map(|row| [0, 1, 2].map(|at| row[at].1.clone()))
        .collect()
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

    // The first is written down no more. The second is, under its word, and
    // those that were refused are under none.
    let written = testing::decided(&home.sanctum).await;
    let under = written.iter().filter(|it| it.idem.as_deref() == Some("k1"));
    let ended: Vec<_> = under.map(|it| &it.ended).collect();
    assert_eq!(ended, [&Some(Ok(()))]);
}

/// The digest of what a call was asked with is there for as long as the call
/// holds its key, and of no other: not of one without a key, nor of one that the
/// Gate or its owner refused before it held one. None has a place for how large
/// it was.
#[tokio::test]
async fn a_row_has_the_digest_of_a_call_that_holds_its_key_and_of_no_other() {
    fn refuses<O: Operation<Answer = ()>>(
        _: Admitted<O>,
    ) -> BoxFuture<'static, Result<(), Refusal>> {
        let why = Refusal::new(Class::Conflict, prima::Reason::new("over"), "It is over.");
        Box::pin(async { Err(why) })
    }
    let home = home_in_a_file();
    let me = home.alice().await;
    let gate = home.sanctum.gate();
    let said = || json!({ "said": "hunter2" });
    let more = || json!({ "said": "hunter2", "more": true });
    assert!(
        gate.admit::<Typing>(&me, keyed("typed", more()))
            .await
            .is_err()
    );
    let typed = keyed("typed", said());
    let refused = gate.answer::<Typing>(&me, typed, refuses, sanctum::unrepeatable);
    assert!(refused.await.is_err());
    assert!(
        gate.admit::<Probe>(&me, keyed("unread", more()))
            .await
            .is_err()
    );
    answer(done::<Probe>(gate, &me, raw(said())).await);
    answer(done::<Probe>(gate, &me, keyed("held", said())).await);
    // One that its owner refuses holds its key as well: it is refused so again.
    let refused = keyed("refused", said());
    let refused = gate.answer::<Probe>(&me, refused, refuses, sanctum::unrepeatable);
    assert!(refused.await.is_err());

    let folder = closed(home).await;
    let sql = "SELECT named, coalesce(digest, '') FROM sanctum_decisions
        WHERE named LIKE 'test.%' ORDER BY decision_id";
    let rows = read_by_hand(&folder.0, sql).into_iter();
    let rows: Vec<_> = rows.map(|row| [0, 1].map(|at| row[at].1.clone())).collect();
    let held = Digest::of(br#"{"said":"hunter2"}"#).to_string();
    let (typing, probe) = (["test.typing", ""], ["test.probe", ""]);
    let holds = ["test.probe", held.as_str()];
    assert_eq!(rows, [typing, typing, probe, probe, holds, holds]);
    let sizes = "SELECT name FROM pragma_table_info('sanctum_decisions') WHERE name LIKE '%bytes%'";
    assert_eq!(read_by_hand(&folder.0, sizes).len(), 0);
}

/// A decision goes at its age whether or not its key is used again, and
/// nothing of it is left in the file: neither the word its caller chose nor
/// what its answer was read from. The younger ones stay as they were.
#[tokio::test]
async fn a_decision_goes_at_its_age_with_its_key_and_its_scopes() {
    let (home, owner) = (home_in_a_file(), Owner::default());
    let me = home.alice().await;
    let chosen = |key: &str| keyed(key, args(1));
    let first = home.asks_of(&owner, &me, chosen("words-of-my-own"), "one");
    assert_eq!(said(first.await), "one");
    // One that was let in, was never answered, and is at work no more.
    drop(
        home.sanctum
            .gate()
            .admit::<Draw>(&me, chosen("cut-short"))
            .await,
    );
    let old = home.last().await;
    home.clock.advance_ms(DAY_MS);
    let me = home.today().await;
    let later = home.asks_of(&owner, &me, chosen("a-day-after"), "two");
    assert_eq!(said(later.await), "two");
    let last = home.last().await;

    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS - DAY_MS - 1);
    assert_eq!(home.drops().await, 0);
    home.clock.advance_ms(1);
    assert_eq!(home.drops().await as u64, old);
    assert_eq!(home.drops().await, 0);
    let me = home.today().await;
    let again = home.asks_of(&owner, &me, chosen("a-day-after"), "three");
    assert_eq!(said(again.await), "two");

    let folder = closed(home).await;
    let left = left(&folder);
    let numbers = left.iter().map(|[number, ..]| number.parse().unwrap());
    let numbers: Vec<u64> = numbers.filter(|number| *number <= last).collect();
    assert_eq!(numbers, (old + 1..=last).collect::<Vec<_>>());
    let keyed: Vec<_> = left.iter().filter(|[_, key, _]| key != "NULL").collect();
    assert_eq!(keyed.len(), 1, "{keyed:?}");
    assert!(keyed[0][1].contains("a-day-after") && keyed[0][2] != "NULL");
    let bytes = std::fs::read(folder.0.join("home.db")).unwrap();
    let says = |text: &str| bytes.windows(text.len()).any(|at| at == text.as_bytes());
    assert!(says("a-day-after"));
    assert!(!says("words-of-my-own") && !says("cut-short"));
}

/// The number of a decision that is gone goes to no other, also when every
/// one is gone and the home was closed since: what an owner keeps of an old
/// call is met by no new one under the same word.
#[tokio::test]
async fn the_number_of_a_decision_that_is_gone_goes_to_no_other() {
    let (home, owner) = (home_in_a_file(), Owner::default());
    let me = home.alice().await;
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "one").await), "one");
    let last = home.last().await;
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS);
    assert_eq!(home.drops().await as u64, last);
    let folder = closed(home).await;
    assert_eq!(left(&folder), Vec::<[String; 3]>::new());

    let home = home_of(Some(folder));
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS);
    assert_eq!(home.last().await, last);
    let me = home.today().await;
    // The owner would say so if it met what it kept of the first.
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "two").await), "two");
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "six").await), "two");
    assert_eq!(owner.kept(), 2);
    let folder = closed(home).await;
    let numbers = left(&folder).into_iter();
    let numbers: Vec<u64> = numbers.map(|[it, ..]| it.parse().unwrap()).collect();
    let next = last + 1..=last + numbers.len() as u64;
    assert_eq!(numbers, next.collect::<Vec<_>>());
}

/// A call that takes longer than any key is held is not forgotten while it is
/// being answered: its ending is written, and its decision goes after.
#[tokio::test]
async fn the_decision_of_a_call_that_is_being_answered_stays_until_it_is_over() {
    let home = home();
    let me = home.alice().await;
    let (tell, told) = oneshot::channel::<()>();
    let first = move |_: Admitted<Draw>| -> BoxFuture<'static, Result<String, Refusal>> {
        Box::pin(async move {
            told.await.unwrap();
            Ok("one".to_owned())
        })
    };
    let repeat = |_: Repeat<Draw>| -> BoxFuture<'static, Result<String, Refusal>> {
        Box::pin(async { Err(Repeat::<Draw>::unanswerable()) })
    };
    let gate = home.sanctum.gate();
    let long = gate.answer::<Draw>(&me, call(1), first, repeat);
    let meanwhile = async {
        let number = home.last().await;
        let kept = async || testing::decisions(&home.sanctum, number - 1).await;
        assert!(!kept().await[0].ended);
        home.clock.advance_ms(2 * IDEMPOTENCY_RETENTION_MS);
        // Every other of its age goes.
        assert_eq!(home.drops().await as u64, number - 1);
        let still = kept().await;
        assert_eq!((still.len(), still[0].idem.as_deref()), (1, Some("k1")));
        let me = home.today().await;
        let waits = why(home.asks_of(&Owner::default(), &me, call(1), "two").await);
        assert_eq!(waits.1, "call_in_progress");
        tell.send(()).unwrap();
        number
    };
    let (answered, number) = tokio::join!(long, meanwhile);
    assert_eq!(said(answered), "one");
    assert!(testing::decisions(&home.sanctum, number - 1).await[0].ended);
    assert_eq!(home.drops().await, 1);
    let left = testing::decisions(&home.sanctum, 0).await;
    assert!(left.iter().all(|it| it.idem.is_none()));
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
        // Nor does what she is told of it say that it was refused.
        let told = door::decisions(&home, me.clone(), json!({ "limit": 1 })).await;
        let told = (&told[0]["came_to"], &told[0]["class"]);
        assert_eq!(told, (&json!("unknown"), &json!("uncertain")));
    }
    assert_eq!(owner.kept(), 0);
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS);
    let me = home.today().await;
    assert_eq!(said(home.asks_of(&owner, &me, call(1), "two").await), "two");
}

/// Whoever cannot say what came of a call makes it again with the time of the
/// first. While its key is kept that says nothing. After, no row does, and it
/// may have been done: it is not done again, whether its record is there still
/// or went. A call that may be made as often as anyone likes is let in.
#[tokio::test]
async fn a_call_that_was_made_too_long_ago_to_be_known_is_not_made_again() {
    let (home, owner) = (home(), Owner::default());
    let me = home.alice().await;
    let first_at = Some(home.sanctum.store().now());
    let again = |thread| RawCall {
        first_at,
        ..call(thread)
    };
    assert_eq!(
        said(home.asks_of(&owner, &me, again(1), "one").await),
        "one"
    );
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS - 1);
    let me = home.today().await;
    assert_eq!(
        said(home.asks_of(&owner, &me, again(1), "two").await),
        "one"
    );
    // One that never came as far is let in for as long.
    let late = RawCall {
        idem: Some("k2".to_owned()),
        ..again(2)
    };
    assert_eq!(said(home.asks_of(&owner, &me, late, "two").await), "two");

    home.clock.advance_ms(1);
    let me = home.today().await;
    for goes in [false, true] {
        if goes {
            home.drops().await;
        }
        let lost = why(home.asks_of(&owner, &me, again(1), "three").await);
        assert_eq!(lost, at(Class::Uncertain, "answer_lost", Stage::Once));
    }
    // Whoever says nothing of an earlier one makes a call of its own.
    assert_eq!(
        said(home.asks_of(&owner, &me, call(1), "three").await),
        "three"
    );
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
