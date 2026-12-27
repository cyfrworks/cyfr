// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A turn that waits for its person at a card. Whatever else happens in its
//! thread is said there and waits its turn, their answer is good however
//! long they take, and none of it is lost to who was quicker.

use arca::Delivery;
use opus::RunState;
use opus::testkit::Scripted;
use prima::task::Exit;
use prima::{CardId, ScopeSet, ThreadId, TurnId};
use sanctum::testing::{self, Parts, person};
use serde_json::json;

use aqua::ops::ThreadStopAnswer;

use super::assistant::{asked_on, fires, hears, owes, schedule, workspace};
use super::turns::{
    Home, Meanwhile, calls, ended, home, home_with, me, says, turn, turns_of, until_it_waits,
    waiting,
};

fn card(n: u8) -> CardId {
    CardId::mint(1, [n; 10])
}

fn keeps_a_note() -> Result<RunState, prima::Refusal> {
    ended(&calls("note-add", r#"{"body":"Milk"}"#))
}

/// The next call of a tool is answered that its person is asked on `card`.
fn asks_first(home: &Home, card: CardId) {
    home.tool_says(&asked_on(card), ScopeSet::new());
}

/// The next call of a tool keeps the note.
fn keeps(home: &Home) {
    home.tool_says(&json!({ "added": { "note": "1" } }), ScopeSet::new());
}

/// `me` says yes or no on `card`, and whoever asked hears of it.
async fn settles(home: &Home, card: CardId, allowed: bool) {
    testing::settle(&home.sanctum, me(), card, allowed).await;
    hears(home, "aqua.card").await;
}

/// What `me` reads in `thread`, in a word each.
async fn said(home: &Home, thread: ThreadId) -> Vec<String> {
    let read = home.read(me(), thread).await;
    read.into_iter().map(|(_, said)| said).collect()
}

/// A question of `me`'s in a workspace thread, whose turn waits at `card`.
async fn waits_at(home: &Home, card: CardId) -> (ThreadId, TurnId) {
    let thread = workspace(home).await;
    asks_first(home, card);
    let asks = json!({ "body": "Keep a note", "thread": thread });
    home.send(&person(me()), "k1", asks).await.unwrap();
    let id = turn(home, thread).await;
    home.carry().await;
    assert_eq!(said(home, thread).await.last().unwrap(), "Waiting");
    assert_eq!(home.fence(me(), id).await, Some(1));
    (thread, id)
}

#[tokio::test]
async fn a_schedule_that_fires_ends_no_turn_that_waits_and_is_answered_after_it() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(ended(&says("Kept.")))
        .then(ended(&says("Good morning to you.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let (thread, id) = waits_at(&home, card(5)).await;
    let schedule = schedule(&home, thread, "Good morning").await;
    fires(&home, schedule, thread, 1).await;
    // It is said there, and waits for the thread to be free.
    assert!(home.begun().is_none());
    assert_eq!(home.fence(me(), id).await, Some(1));
    assert!(
        said(&home, thread)
            .await
            .contains(&"home: Good morning".to_owned())
    );

    keeps(&home);
    settles(&home, card(5), true).await;
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
    let read = said(&home, thread).await;
    let after = [
        "aqua: Kept.",
        "Answered",
        "aqua: Good morning to you.",
        "Answered",
    ];
    assert_eq!(read[read.len() - 4..], after);
}

#[tokio::test]
async fn a_build_that_ends_ends_no_turn_that_waits_and_not_the_one_that_ordered_it() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(ended(&says("Kept.")))
        .then(ended(&says("Good.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let (thread, id) = waits_at(&home, card(5)).await;
    let built = compendium::BuildEnded {
        build: prima::RunId::mint(1, [3; 10]),
        entry: prima::EntryRef::parse("t:local.clock:1.0.0").unwrap(),
        by: prima::Actor::Turn { id, person: me() },
        built: true,
    };
    let source = "build-1".to_owned();
    owes(&home, compendium::BUILD_ENDED, source, json!(built)).await;
    hears(&home, "aqua.work").await;
    assert!(home.begun().is_none());
    assert_eq!(home.fence(me(), id).await, Some(1));

    keeps(&home);
    settles(&home, card(5), true).await;
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
    let read = said(&home, thread).await;
    let after = [
        "home: t:local.clock:1.0.0 is built.",
        "aqua: Kept.",
        "Answered",
        "aqua: Good.",
        "Answered",
    ];
    assert_eq!(read[read.len() - 5..], after);
}

/// A turn nobody watched ended at `older`, and one its person asked for
/// waits at `newer`, in the same thread.
async fn two_wait(home: &Home, older: CardId, newer: CardId) -> (ThreadId, [TurnId; 2]) {
    let thread = workspace(home).await;
    let schedule = schedule(home, thread, "Water the plants").await;
    asks_first(home, older);
    fires(home, schedule, thread, 1).await;
    home.carry().await;
    let first = turn(home, thread).await;
    assert_eq!(home.fence(me(), first).await, None);
    asks_first(home, newer);
    let asks = json!({ "body": "Keep a note", "thread": thread });
    home.send(&person(me()), "k1", asks).await.unwrap();
    home.carry().await;
    let found = turns_of(home, thread).await;
    let second = *found.iter().find(|it| **it != first).unwrap();
    assert_eq!(home.fence(me(), second).await, Some(1));
    (thread, [first, second])
}

#[tokio::test]
async fn a_yes_to_an_older_card_waits_for_the_turn_that_waits_now() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(keeps_a_note())
        .then(ended(&says("Kept.")))
        .then(ended(&says("Watered.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let (thread, [first, second]) = two_wait(&home, card(5), card(6)).await;
    // Her yes to the older one stops nothing: it waits for the thread.
    settles(&home, card(5), true).await;
    assert!(home.begun().is_none());
    assert_eq!(home.fence(me(), second).await, Some(1));
    assert_eq!(home.fence(me(), first).await, None);

    keeps(&home);
    keeps(&home);
    settles(&home, card(6), true).await;
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.add"; 4]);
    let read = said(&home, thread).await;
    assert!(read.contains(&"aqua: Kept.".to_owned()), "{read:?}");
    assert_eq!(read[read.len() - 2..], ["aqua: Watered.", "Answered"]);
    assert!(!read.contains(&"Stopped".to_owned()), "{read:?}");
}

#[tokio::test]
async fn a_stop_lets_what_waited_for_the_thread_go_on() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(Ok(RunState::Running))
        .then(ended(&says("Watered.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Water the plants").await;
    asks_first(&home, card(5));
    fires(&home, schedule, thread, 1).await;
    home.carry().await;
    let first = turn(&home, thread).await;
    let asks = json!({ "body": "Hi", "thread": thread });
    home.send(&person(me()), "k1", asks).await.unwrap();
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    // Her yes waits for the turn that goes on, and her stop of that one
    // lets it go on.
    settles(&home, card(5), true).await;
    assert!(home.begun().is_none());
    keeps(&home);
    let stopped = home.stop(me(), thread).await.unwrap();
    assert!(matches!(stopped, ThreadStopAnswer::Stopped { turn } if turn != first));
    assert_eq!(carried.await, Exit::Done);
    assert_eq!(home.fence(me(), first).await, Some(2));
    home.carry().await;
    let read = said(&home, thread).await;
    assert_eq!(read[read.len() - 2..], ["aqua: Watered.", "Answered"]);
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
}

#[tokio::test]
async fn a_yes_after_more_than_an_hour_is_a_yes() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(ended(&says("Kept.")));
    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_with(script, parts, None);
    testing::resident(&home.sanctum, me()).await;
    let (_, id) = waits_at(&home, card(5)).await;
    clock.advance_ms(61 * 60 * 1_000);
    keeps(&home);
    settles(&home, card(5), true).await;
    home.carry().await;
    // What she allowed is done, and its brain is told what came of it. Her
    // session of an hour ago reads nothing any more, and the turn's rows do.
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
    let told = prima::json::write(&home.runs.started()[1].input);
    assert!(told.contains(r#"{\"added\":{\"note\":\"1\"}}"#), "{told}");
    assert_eq!(home.fence(me(), id).await, None);
    assert_eq!(stands(&home, id).await, "answered");
}

/// How the turn `id` of `me`'s ended, as its row says.
async fn stands(home: &Home, id: TurnId) -> String {
    use arca::Tx as _;
    let read = home.sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, sanctum::testing::athanor_of(me()));
        aqua::testkit::ended(&tx.read_athanor(&grant), id)
    });
    read.await.unwrap().unwrap_or_default()
}

/// `me` says yes on `card` once the call that raised it was made, before
/// whoever made it is answered.
fn says_yes_first(home: &Home, card: CardId) {
    let (sanctum, aqua) = (home.sanctum.clone(), home.aqua.clone());
    let yes: Meanwhile = Box::new(move || {
        Box::pin(async move {
            testing::settle(&sanctum, me(), card, true).await;
            let heard = aqua::testkit::delivers(&aqua, "aqua.card").await;
            assert!(matches!(heard, Ok(Delivery::Passed(_))));
        })
    });
    home.before_the_answer(yes);
}

#[tokio::test]
async fn a_yes_that_is_quicker_than_the_answer_that_asks_is_not_lost() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(ended(&says("Kept.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    asks_first(&home, card(5));
    says_yes_first(&home, card(5));
    keeps(&home);
    let thread = home.say("k1", "Keep a note").await;
    // Whoever carries it finds her yes as the answer lands, and goes on.
    assert_eq!(home.carried().unwrap().await, Exit::Done);
    assert!(home.begun().is_none());
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
    let read = said(&home, thread).await;
    assert_eq!(read[read.len() - 2..], ["aqua: Kept.", "Answered"]);
    // Nothing of it is kept for a card of another call.
    asks_first(&home, card(5));
    let waited = waiting(&mut home.events(&person(me()), thread, None).await.unwrap()).await;
    assert_eq!(waited.last().unwrap().1, "Answered");
}

#[tokio::test]
async fn a_yes_that_is_quicker_goes_on_with_a_turn_nobody_watches_too() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(ended(&says("Watered.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Water the plants").await;
    asks_first(&home, card(5));
    says_yes_first(&home, card(5));
    keeps(&home);
    fires(&home, schedule, thread, 1).await;
    let id = turn(&home, thread).await;
    // It ends there with nobody to ask, and goes on at once: she was asked,
    // and has answered.
    assert_eq!(home.carried().unwrap().await, Exit::Done);
    assert_eq!(home.fence(me(), id).await, Some(2));
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
    let read = said(&home, thread).await;
    assert_eq!(read[read.len() - 2..], ["aqua: Watered.", "Answered"]);
    assert_eq!(turns_of(&home, thread).await, [id]);
}

/// A turn that waits for its person with nobody to ask has not ended: it
/// goes on as the same turn. So nobody is told that it ended before it has
/// for good, who would take back what it asks after.
#[tokio::test]
async fn a_turn_is_said_to_have_ended_once_and_only_when_it_has_for_good() {
    let script = Scripted::default()
        .then(keeps_a_note())
        .then(keeps_a_note())
        .then(ended(&says("Watered.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Water the plants").await;
    asks_first(&home, card(5));
    fires(&home, schedule, thread, 1).await;
    let id = turn(&home, thread).await;
    home.carry().await;
    assert_eq!(said(&home, thread).await.last().unwrap(), "Waiting");
    let owed = async || testing::work_ended(&home.sanctum).await.unwrap();
    assert_eq!(owed().await, Delivery::Idle);

    // Her first yes, and the call that is made for it asks her again.
    home.tool_says(&json!({ "added": { "note": "1" } }), ScopeSet::new());
    asks_first(&home, card(6));
    settles(&home, card(5), true).await;
    home.carry().await;
    assert_eq!(home.fence(me(), id).await, Some(2));
    assert_eq!(said(&home, thread).await.last().unwrap(), "Waiting");
    // Nothing has been said to have ended, so nothing it asks is taken back.
    assert_eq!(owed().await, Delivery::Idle);

    keeps(&home);
    settles(&home, card(6), true).await;
    home.carry().await;
    assert_eq!(said(&home, thread).await.last().unwrap(), "Answered");
    assert!(matches!(owed().await, Delivery::Passed(_)));
    assert_eq!(owed().await, Delivery::Idle);
}
