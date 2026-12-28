// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a person asked their Aqua something, and who is told what it came to.
//! They have one Daily thread, whether they write in CYFR, beside a shared
//! thread or in a chat; and a chat's app reads all that is said to the chat.

use aqua::ops::{
    CardHandlers, CardList, CardListAnswer, MessageSendAnswer, ThreadHandlers, ThreadStop,
    ThreadStopAnswer,
};
use opus::RunState;
use opus::testkit::Scripted;
use prima::digest::Digest;
use prima::json;
use prima::{
    Actor, Class, EntryRef, Generation, Refusal, RunId, StandingId, ThreadId, ThreadRef, TurnId,
};
use sanctum::testing::{channel, people, person, resident};
use sanctum::{Caller, TurnClaim};
use serde_json::json;

use super::assistant::{fires, hears, owes, schedule};
use super::turns::{
    Home, calls, ended, home, me, raw, says, turn, turns_of, until_it_waits, waiting,
};

const PRIVATE: &str = "Private marker: maple 95.";

/// A chat of `me`'s, one of several.
fn a_chat(n: u8) -> (StandingId, Caller) {
    let id = StandingId::mint(1, [n; 10]);
    (id, channel(id, me()))
}

async fn asks(home: &Home, caller: &Caller, body: &str) -> ThreadId {
    let key = Digest::of(format!("{:?} {body}", caller.standing()).as_bytes()).hex();
    let sent = home.send(caller, &key, json!({ "body": body })).await;
    let MessageSendAnswer::Sent {
        thread: ThreadRef::Own(thread),
        ..
    } = sent.unwrap()
    else {
        panic!("it is their own")
    };
    thread
}

/// What `caller` reads of `thread`, without the places.
async fn reads(home: &Home, caller: &Caller, thread: ThreadId) -> Vec<String> {
    let mut events = home.events(caller, thread, None).await.unwrap();
    let read = waiting(&mut events).await.into_iter();
    read.map(|(_, said)| said).collect()
}

/// One Daily thread, in which each was answered something of its own.
#[tokio::test]
async fn a_chat_is_told_what_was_asked_from_it_and_nothing_of_the_rest() {
    let script = Scripted::default()
        .then(ended(&says(&format!("You said: {PRIVATE}"))))
        .then(ended(&says("Hello, chat.")))
        .then(ended(&says(&format!("Beside it: {PRIVATE}"))))
        .then(ended(&says("Hello, other chat.")))
        .then(ended(&says("The first again.")));
    let home = home(script);
    let ((_, first), (_, other)) = (a_chat(1), a_chat(2));
    let thread = asks(&home, &person(me()), PRIVATE).await;
    home.carry().await;
    assert_eq!(asks(&home, &first, "Hi").await, thread);
    home.carry().await;
    // To their Aqua alone, beside a thread others sit in: it is said, and
    // answered, among what is their own.
    let aside = json!({ "body": "And this?", "thread": people().thread, "aside": true });
    home.send(&person(me()), "aside", aside).await.unwrap();
    home.carry().await;
    asks(&home, &other, "Ho").await;
    home.carry().await;
    asks(&home, &first, "Still there?").await;
    home.carry().await;

    assert_eq!(
        reads(&home, &first, thread).await,
        [
            "person: Hi",
            "aqua: Hello, chat.",
            "Answered",
            "person: Still there?",
            "aqua: The first again.",
            "Answered",
        ]
    );
    let theirs = ["person: Ho", "aqua: Hello, other chat.", "Answered"];
    assert_eq!(reads(&home, &other, thread).await, theirs);
    // Their own page has all of it, wherever it was asked.
    let all = reads(&home, &person(me()), thread).await;
    let answers = all.iter().filter(|said| said.starts_with("aqua: "));
    assert_eq!(answers.count(), 5, "{all:?}");
    // One that was paired after is told nothing that was said before.
    let none: [&str; 0] = [];
    assert_eq!(reads(&home, &a_chat(3).1, thread).await, none);
}

/// However much was said elsewhere meanwhile, what is a chat's own comes.
#[tokio::test]
async fn what_a_chat_is_not_told_holds_up_nothing_it_is() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let (_, chat) = a_chat(1);
    let thread = asks(&home, &person(me()), "First").await;
    let mut events = home.events(&chat, thread, None).await.unwrap();
    // More than are read at once.
    for n in 0..120 {
        asks(&home, &person(me()), &format!("{PRIVATE} {n}")).await;
    }
    assert_eq!(waiting(&mut events).await, []);
    asks(&home, &chat, "Hi").await;
    let told = waiting(&mut events).await;
    assert_eq!(told.len(), 1);
    assert_eq!(told[0].1, "person: Hi");
}

/// What a schedule says, and what comes of it, is no chat's. Nor is what its
/// person has done on their own page.
#[tokio::test]
async fn what_nobody_wrote_in_a_chat_is_told_to_none() {
    let script = Scripted::default()
        .then(ended(&says("Hello.")))
        .then(ended(&says("Water the plants.")));
    let home = home(script);
    resident(&home.sanctum, me()).await;
    let (_, chat) = a_chat(1);
    let thread = asks(&home, &chat, "Hi").await;
    home.carry().await;
    let set = schedule(&home, thread, "Plants").await;
    fires(&home, set, thread, 1).await;
    home.carry().await;
    let all = reads(&home, &person(me()), thread).await;
    assert!(
        all.contains(&"aqua: Water the plants.".to_owned()),
        "{all:?}"
    );
    let own = ["person: Hi", "aqua: Hello.", "Answered"];
    assert_eq!(reads(&home, &chat, thread).await, own);
}

/// What was said in two places while a turn went on is answered in two turns,
/// each where it was asked and neither with what the other was asked.
#[tokio::test]
async fn what_was_asked_in_two_places_is_answered_in_each() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("To the chat.")))
        .then(ended(&says("To the page.")));
    let home = home(script);
    let (_, chat) = a_chat(1);
    let thread = asks(&home, &person(me()), "Begin").await;
    let mut going = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut going).await, None);
    asks(&home, &chat, "Milk?").await;
    asks(&home, &chat, "And eggs?").await;
    asks(&home, &person(me()), PRIVATE).await;
    asks(&home, &person(me()), "What was that?").await;
    home.answers(0, &says("Begun.")).await;
    going.await;
    home.carry().await;

    let told: Vec<_> = home
        .runs
        .started()
        .iter()
        .map(|run| json::write(&run.input))
        .collect();
    assert_eq!(told.len(), 3);
    // The turn that answers the chat answers both it said there, and was not
    // told what waits to be answered elsewhere.
    assert!(told[1].contains("Milk?") && told[1].contains("And eggs?"));
    assert!(!told[1].contains(PRIVATE), "{}", told[1]);
    assert!(told[2].contains(PRIVATE) && told[2].contains("What was that?"));
    assert_eq!(
        reads(&home, &chat, thread).await,
        [
            "person: Milk?",
            "person: And eggs?",
            "aqua: To the chat.",
            "Answered"
        ]
    );
    assert_eq!(turns_of(&home, thread).await.len(), 3);
}

async fn stops(home: &Home, caller: &Caller, thread: ThreadId) -> Option<TurnId> {
    let call = raw(&json!({ "thread": thread }), "stop");
    let call = home.sanctum.gate().admit::<ThreadStop>(caller, call).await;
    match home.aqua.stop(call.unwrap()).await.unwrap() {
        ThreadStopAnswer::Stopped { turn } => Some(turn),
        ThreadStopAnswer::Idle {} => None,
    }
}

/// Whoever stops a turn from a chat is told there that it stopped, whoever
/// began it: and nothing else of it.
#[tokio::test]
async fn a_chat_is_told_of_the_turn_it_stopped_and_of_no_other_stop() {
    let ((_, chat), (_, other), page) = (a_chat(1), a_chat(2), person(me()));
    for (by, told) in [(&chat, vec!["Stopped"]), (&page, vec![])] {
        let home = home(Scripted::default().then(Ok(RunState::Running)));
        let thread = asks(&home, &page, PRIVATE).await;
        let mut going = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut going).await, None);
        assert!(stops(&home, by, thread).await.is_some());
        going.await;
        assert_eq!(reads(&home, &chat, thread).await, told);
        assert!(reads(&home, &other, thread).await.is_empty());
        assert_eq!(reads(&home, &page, thread).await.last().unwrap(), "Stopped");
    }
}

/// What a chat had built is said to that chat once it is, though its person
/// said nothing more; and what their page had built is not.
#[tokio::test]
async fn whoever_ordered_a_build_is_told_that_it_ended() {
    for from_chat in [true, false] {
        let script = Scripted::default()
            .then(ended(&says("Ordered.")))
            .then(ended(&says("Your clock is there.")));
        let home = home(script);
        resident(&home.sanctum, me()).await;
        let (id, chat) = a_chat(1);
        let by = if from_chat {
            chat.clone()
        } else {
            person(me())
        };
        let thread = asks(&home, &by, "Build a clock").await;
        let ordered = turn(&home, thread).await;
        home.carry().await;
        let built = compendium::BuildEnded {
            build: RunId::mint(1, [3; 10]),
            entry: EntryRef::parse("t:local.clock:1.0.0").unwrap(),
            by: Actor::Turn {
                id: ordered,
                person: me(),
            },
            built: true,
        };
        let source = "build-1".to_owned();
        owes(&home, compendium::BUILD_ENDED, source, json!(built)).await;
        hears(&home, "aqua.work").await;
        home.carry().await;
        let told = reads(&home, &chat, thread).await;
        let is_told = told.contains(&"aqua: Your clock is there.".to_owned());
        assert_eq!(is_told, from_chat, "{id}: {told:?}");
        assert_eq!(told.is_empty(), !from_chat, "{told:?}");
    }
}

/// The cards a turn puts are told where the turn was asked for.
#[tokio::test]
async fn a_chat_is_told_of_the_cards_its_own_turns_put() {
    let puts = |title: &str| {
        let cards = json!({ "cards": [{ "card_kind": "note", "title": title }] });
        ended(&calls("put_cards", &cards.to_string()))
    };
    let script = Scripted::default()
        .then(puts(PRIVATE))
        .then(ended(&says("Put.")))
        .then(puts("Milk"))
        .then(ended(&says("Put there.")));
    let home = home(script);
    let (_, chat) = a_chat(1);
    let thread = asks(&home, &person(me()), "Note it").await;
    home.carry().await;
    asks(&home, &chat, "Note milk").await;
    home.carry().await;
    let told = reads(&home, &chat, thread).await;
    let cards: Vec<_> = told.iter().filter(|said| said.contains("Milk")).collect();
    assert_eq!(cards.len(), 1, "{told:?}");
    assert!(!told.iter().any(|said| said.contains(PRIVATE)), "{told:?}");
}

/// The step `turn` of `me`'s is at, as whoever carries it calls by it.
async fn step_of(home: &Home, turn: TurnId) -> Caller {
    let fence = home.fence(me(), turn).await.unwrap();
    let fence = Generation::new(fence).unwrap();
    Caller::Turn(TurnClaim::new(turn, fence, me(), None))
}

/// How many cards of the shared thread `caller` is told of.
async fn lists(home: &Home, caller: &Caller) -> Result<usize, Refusal> {
    let thread = json!({ "thread": people().thread });
    let gate = home.sanctum.gate();
    let call = gate.admit::<CardList>(caller, raw(&thread, "l")).await;
    let CardListAnswer::Cards { cards, .. } =
        CardHandlers::list(&*home.aqua, call.unwrap()).await?;
    Ok(cards.len())
}

/// The cards of a shared thread are what is said there. A turn asked elsewhere
/// reads them where its person has their Aqua listen, and one they asked beside
/// the thread reads them whatever they have it do; a person reads them always.
#[tokio::test]
async fn an_aqua_reads_the_cards_of_a_thread_it_listens_to_or_was_asked_about() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(Ok(RunState::Running));
    let home = home(script);
    let shared = people().thread;
    let thread = asks(&home, &person(me()), "What is new?").await;
    let mut going = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut going).await, None);
    let daily = step_of(&home, turn(&home, thread).await).await;
    let refused = lists(&home, &daily).await.unwrap_err();
    let why = (refused.class, refused.reason.as_str());
    assert_eq!(why, (Class::Forbidden, "aqua_not_listening"));
    assert_eq!(lists(&home, &person(me())).await, Ok(0));
    home.rights.listens(me(), shared, true);
    assert_eq!(lists(&home, &daily).await, Ok(0));
    home.rights.listens(me(), shared, false);
    assert!(lists(&home, &daily).await.is_err());

    stops(&home, &person(me()), thread).await;
    going.await;
    let aside = json!({ "body": "What is new there?", "thread": shared, "aside": true });
    home.send(&person(me()), "aside", aside).await.unwrap();
    let mut going = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut going).await, None);
    let beside = step_of(&home, *turns_of(&home, thread).await.last().unwrap()).await;
    assert_eq!(lists(&home, &beside).await, Ok(0));
}
