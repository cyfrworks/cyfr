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
    Actor, Class, EntryRef, Generation, Refusal, RunId, ScopeSet, StandingId, ThreadId, ThreadRef,
    TurnId,
};
use sanctum::testing::{channel, people, person, resident};
use sanctum::{Caller, TurnClaim};
use serde_json::json;

use super::assistant::{fires, hears, owes, schedule, workspace};
use super::cards::{acts, puts_by};
use super::turns::{
    Home, Named, calls, ended, home, me, raw, says, turn, turns_of, until_it_waits, waiting,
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
async fn reads(home: &Home, caller: &Caller, thread: impl Into<Named>) -> Vec<String> {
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
    fires(&home, set, 1).await;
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

/// All each run was started with, in order.
fn told(home: &Home) -> Vec<String> {
    let started = home.runs.started();
    started.iter().map(|run| json::write(&run.input)).collect()
}

/// What is asked beside a shared thread is answered by a turn that was told
/// what is said there, and what is asked of the day by one that was not,
/// whichever of the two waited longer.
#[tokio::test]
async fn what_waits_beside_a_thread_and_of_the_day_is_answered_apart() {
    const THERE: &str = "The harbour opens at seven.";
    const ORDERS: [[bool; 2]; 2] = [[true, false], [false, true]];
    for order in ORDERS {
        let script = Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("One.")))
            .then(ended(&says("Two.")));
        let home = home(script);
        let shared = people().thread;
        let there = json!({ "body": THERE, "thread": shared });
        home.send(&person(me()), "there", there).await.unwrap();
        let thread = asks(&home, &person(me()), "Begin").await;
        let mut going = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut going).await, None);
        for beside in order {
            if beside {
                let aside = json!({ "body": "When is that?", "thread": shared, "aside": true });
                home.send(&person(me()), "aside", aside).await.unwrap();
            } else {
                asks(&home, &person(me()), "Milk?").await;
            }
        }
        home.answers(0, &says("Begun.")).await;
        going.await;
        home.carry().await;

        let told = told(&home);
        assert_eq!(told.len(), 3, "{told:?}");
        for (told, beside) in told[1..].iter().zip(order) {
            assert_eq!(told.contains(THERE), beside, "{order:?}: {told}");
            assert!(told.contains(if beside { "When is that?" } else { "Milk?" }));
        }
        assert_eq!(turns_of(&home, thread).await.len(), 3);
    }
}

/// However much waits to be answered elsewhere, what was asked from a chat is
/// answered, and nothing that was asked is left unread.
#[tokio::test]
async fn what_waits_is_answered_however_much_was_said_after_it() {
    const MANY: usize = 45;
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("To the chat.")))
        .then(ended(&says("To the first of them.")))
        .then(ended(&says("To the rest.")));
    let home = home(script);
    let (_, chat) = a_chat(1);
    let thread = asks(&home, &person(me()), "Begin").await;
    let mut going = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut going).await, None);
    asks(&home, &chat, "Milk?").await;
    for n in 0..MANY {
        asks(&home, &person(me()), &format!("Number {n}.")).await;
    }
    home.answers(0, &says("Begun.")).await;
    going.await;
    home.carry().await;

    let own = ["person: Milk?", "aqua: To the chat.", "Answered"];
    assert_eq!(reads(&home, &chat, thread).await, own);
    let told = told(&home);
    assert_eq!(told.len(), 4);
    assert!(!told[1].contains("Number"), "{}", told[1]);
    for n in 0..MANY {
        let of_them = told[2..]
            .iter()
            .any(|it| it.contains(&format!("Number {n}.")));
        assert!(of_them, "{n}");
    }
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
            drew_on: prima::ScopeSet::new(),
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

/// A card a chat's turn put is told there for as long as nothing else wrote of
/// it. What a page or another chat made of it since is not the chat's to read,
/// nor is a card that one of its turns changed and another place began.
#[tokio::test]
async fn a_chat_is_told_nothing_that_was_written_elsewhere_on_its_card() {
    let ((id, chat), (another, _)) = (a_chat(1), a_chat(2));
    let title = |of: &str| json!({ "card_kind": "note", "title": of });
    for (put, changed, is_told) in [
        (Some(id), Some(id), true),
        (Some(id), None, false),
        (Some(id), Some(another), false),
        (None, Some(id), false),
    ] {
        let home = home(Scripted::default());
        let thread = asks(&home, &chat, "Hi").await;
        let read = ScopeSet::new;
        let cards = json!([title("First")]);
        let cards = puts_by(&home, put, (thread, cards, read())).await.unwrap();
        let on = format!("{put:?}, {changed:?}");
        assert_eq!(
            reads(&home, &chat, thread)
                .await
                .contains(&"card: note: First".to_owned()),
            put == Some(id),
            "{on}"
        );
        let edit = json!([{ "card": cards[0].0, "base": 1, "title": "Second" }]);
        puts_by(&home, changed, (thread, edit, read()))
            .await
            .unwrap();
        let told = reads(&home, &chat, thread).await;
        let says = told.iter().any(|it| it.contains("Second"));
        assert_eq!(says, is_told, "{on}: {told:?}");
        let page = reads(&home, &person(me()), thread).await;
        assert!(page.contains(&"card: note: Second".to_owned()), "{page:?}");
    }

    // What its person writes on the card themselves is written in CYFR.
    let home = home(Scripted::default());
    let thread = asks(&home, &chat, "Hi").await;
    let cards = (thread, json!([title("Milk")]), ScopeSet::new());
    let card = puts_by(&home, Some(id), cards).await.unwrap()[0].0;
    let change = json!([{ "change": { "card": card, "base": 1, "set": { "title": PRIVATE } } }]);
    acts(&home, me(), thread, change).await.unwrap();
    let told = reads(&home, &chat, thread).await;
    assert!(!told.iter().any(|it| it.contains(PRIVATE)), "{told:?}");
}

/// In a shared thread as well a chat reads what was said from it, and what
/// its own turns said there: not what its person says there in CYFR, what
/// others say, nor what a turn begun elsewhere said for them.
#[tokio::test]
async fn a_chat_reads_of_a_shared_thread_what_was_said_from_it_alone() {
    let aloud = |body: &str| {
        let said = json!({ "body": body }).to_string();
        ended(&calls("say_aloud", &said))
    };
    let script = Scripted::default()
        .then(aloud("Asked on the page."))
        .then(ended(&says("Said.")))
        .then(aloud("Asked in the chat."))
        .then(ended(&says("Said there.")));
    let home = home(script);
    let (shared, (id, chat)) = (people().thread, a_chat(1));
    let (me_, other) = (person(me()), person(people().seated[1]));
    for (nth, (caller, body)) in [
        (&me_, PRIVATE),
        (&other, "Not theirs to tell."),
        (&chat, "From the chat."),
    ]
    .into_iter()
    .enumerate()
    {
        let says = json!({ "body": body, "thread": shared });
        home.send(caller, &format!("s{nth}"), says).await.unwrap();
    }
    for (nth, caller) in [&me_, &chat].into_iter().enumerate() {
        let aside = json!({ "body": "Tell them", "thread": shared, "aside": true });
        home.send(caller, &format!("a{nth}"), aside).await.unwrap();
        home.carry().await;
    }
    for (by, title) in [(None, PRIVATE), (Some(id), "From the chat")] {
        let cards = json!([{ "card_kind": "note", "title": title }]);
        puts_by(&home, by, (shared, cards, ScopeSet::new()))
            .await
            .unwrap();
    }

    assert_eq!(
        reads(&home, &chat, shared).await,
        [
            "person: From the chat.",
            "aqua: Asked in the chat.",
            "card: note: From the chat"
        ]
    );
    // Whoever sits there reads all of it on their own page.
    assert_eq!(reads(&home, &other, shared).await.len(), 7);
}

/// The step `turn` of `me`'s is at, as whoever carries it calls by it.
async fn step_of(home: &Home, turn: TurnId) -> Caller {
    let fence = home.fence(me(), turn).await.unwrap();
    let fence = Generation::new(fence).unwrap();
    Caller::Turn(TurnClaim::new(turn, fence, me(), None))
}

/// How many cards of `thread` `caller` is told of.
async fn lists(
    home: &Home,
    caller: &Caller,
    thread: impl serde::Serialize,
) -> Result<usize, Refusal> {
    let thread = json!({ "thread": thread });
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
    let refused = lists(&home, &daily, shared).await.unwrap_err();
    let why = (refused.class, refused.reason.as_str());
    assert_eq!(why, (Class::Forbidden, "aqua_not_listening"));
    assert_eq!(lists(&home, &person(me()), shared).await, Ok(0));
    home.rights.listens(me(), shared, true);
    assert_eq!(lists(&home, &daily, shared).await, Ok(0));
    home.rights.listens(me(), shared, false);
    assert!(lists(&home, &daily, shared).await.is_err());

    stops(&home, &person(me()), thread).await;
    going.await;
    let aside = json!({ "body": "What is new there?", "thread": shared, "aside": true });
    home.send(&person(me()), "aside", aside).await.unwrap();
    let mut going = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut going).await, None);
    let beside = step_of(&home, *turns_of(&home, thread).await.last().unwrap()).await;
    assert_eq!(lists(&home, &beside, shared).await, Ok(0));
}

/// A turn reads the cards of its own thread. Another thread of its person's is
/// to it as one that was never there, and its person reads either.
#[tokio::test]
async fn a_turn_is_told_of_no_cards_in_another_thread_of_its_persons() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let elsewhere = workspace(&home).await;
    let thread = asks(&home, &person(me()), "What is new?").await;
    for at in [elsewhere, thread] {
        let card = json!([{ "card_kind": "note", "title": "A" }]);
        let put = puts_by(&home, None, (at, card, ScopeSet::new())).await;
        put.unwrap();
    }
    let mut going = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut going).await, None);
    let step = step_of(&home, turn(&home, thread).await).await;
    assert_eq!(lists(&home, &step, thread).await, Ok(1));
    for at in [elsewhere, ThreadId::mint(1, [9; 10])] {
        let refused = lists(&home, &step, at).await.unwrap_err();
        let why = (refused.class, refused.reason.as_str());
        assert_eq!(why, (Class::NotFound, "not_found"));
    }
    assert_eq!(lists(&home, &person(me()), elsewhere).await, Ok(1));
}
