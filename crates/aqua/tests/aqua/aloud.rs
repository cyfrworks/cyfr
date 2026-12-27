// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's Aqua says, places and writes where others read, under
//! Sanctum's own rows: it is judged in the transaction that writes it,
//! against whoever sits there then.

use aqua::ops::MessageSendAnswer;
use aqua::ports::Capture;
use aqua::testkit::delivers;
use arca::{Delivery, Lane};
use opus::testkit::Scripted;
use prima::{CardId, PersonId, ScopeId, SharedThreadId, ThreadId, ThreadRef};
use sanctum::ops::{SystemCards, SystemHandlers, SystemSettle};
use sanctum::testing::{self, alice, bob, numbered};
use sanctum::{Caller, RawCall, RawSubject};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use super::live::{live, signs_in};
use super::turns::{Home, calls, ended, says};

/// Two people in a shared thread, and a home that decides by its rows.
struct Seated {
    home: Home,
    alice: Caller,
    bob: Caller,
    thread: SharedThreadId,
}

impl Seated {
    fn person(&self) -> PersonId {
        self.alice.person().unwrap()
    }

    /// Alice asks her own Aqua `body`, beside the thread, and the turn that
    /// answers her is carried on for as long as it has something to do.
    async fn asks(&self, body: &str) -> ThreadId {
        let aside = json!({ "body": body, "thread": self.thread, "aside": true });
        let key = body.replace(' ', "-");
        let sent = self.home.send(&self.alice, &key, aside).await.unwrap();
        let MessageSendAnswer::Sent {
            thread: ThreadRef::Own(own),
            ..
        } = sent
        else {
            panic!("it is said to her own Aqua")
        };
        self.home.carry().await;
        own
    }

    /// The card Alice is asked on now, and its revision.
    async fn card(&self) -> Option<(CardId, u64)> {
        let gate = self.home.sanctum.gate();
        let every = RawSubject(to_raw_value(&json!({})).unwrap().into());
        let cards = gate.open::<SystemCards>(&self.alice, every).await.unwrap();
        let cards = SystemHandlers::cards(&*self.home.sanctum, cards, None).await;
        let mut cards = Box::pin(cards.unwrap());
        let mut next: prima::task::BoxFuture<'_, _> = Box::pin(cards.next());
        let shown = super::turns::until_it_waits(&mut next).await??;
        Some((shown.data.card, shown.data.revision))
    }

    /// Alice answers the card she is asked on, and her turn hears of it.
    async fn answers(&self, verdict: &str) {
        let (card, revision) = self.card().await.expect("she is asked");
        let verdict = json!({ "card": card, "revision": revision, "verdict": verdict });
        let raw = RawCall::new(to_raw_value(&verdict).unwrap().into());
        let gate = self.home.sanctum.gate();
        let settle = gate.admit::<SystemSettle>(&self.alice, raw).await;
        SystemHandlers::settle(&*self.home.sanctum, settle.unwrap())
            .await
            .unwrap();
        self.hears().await;
    }

    /// Her turn is told of every card that was settled.
    async fn hears(&self) {
        for _ in 0..16 {
            match delivers(&self.home.aqua, "aqua.card").await.unwrap() {
                Delivery::Idle => return,
                Delivery::Passed(_) => {}
                other => panic!("aqua.card: {other:?}"),
            }
        }
        panic!("aqua.card is never through");
    }

    /// What Bob reads in the thread, in a word each.
    async fn read(&self) -> Vec<String> {
        let events = self
            .home
            .events(&self.bob, ThreadRef::Shared(self.thread), None);
        let read = super::turns::waiting(&mut events.await.unwrap()).await;
        read.into_iter().map(|(_, said)| said).collect()
    }

    /// What Alice reads in her own thread.
    async fn own(&self, thread: ThreadId) -> Vec<String> {
        let events = self.home.events(&self.alice, thread, None);
        let read = super::turns::waiting(&mut events.await.unwrap()).await;
        read.into_iter().map(|(_, said)| said).collect()
    }

    /// What the brain of the last asking was told.
    fn told(&self) -> String {
        prima::json::write(&self.home.runs.started().last().unwrap().input)
    }
}

async fn seated(script: Scripted) -> Seated {
    let (home, _teller) = live(script);
    let (alice, _) = signs_in(&home, &alice()).await;
    testing::let_in(&home.sanctum, &bob()).await;
    let (bob, _) = signs_in(&home, &bob()).await;
    let thread = SharedThreadId::mint(1, numbered(7));
    let people = [alice.person().unwrap(), bob.person().unwrap()];
    testing::sits(&home.sanctum, thread, &people).await;
    Seated {
        home,
        alice,
        bob,
        thread,
    }
}

fn says_aloud() -> Value {
    calls("say_aloud", r#"{"body":"Hello, all."}"#)
}

#[tokio::test]
async fn what_draws_on_her_own_is_said_aloud_only_once_she_allowed_it() {
    let script = Scripted::default()
        .then(ended(&says_aloud()))
        .then(ended(&says("Said.")));
    let seated = seated(script).await;
    seated.home.before([None, None]);
    let own = seated.asks("Tell them hello").await;
    // Bob could not have read what her turn drew on, so nothing is said, and
    // she is asked.
    assert_eq!(seated.read().await, Vec::<String>::new());
    assert_eq!(seated.own(own).await.last().unwrap(), "Waiting");
    assert!(seated.card().await.is_some());

    seated.answers("allow_once").await;
    seated.home.carry().await;
    assert_eq!(seated.read().await, ["aqua: Hello, all."]);
    let said = seated.own(own).await;
    assert_eq!(said[said.len() - 2..], ["aqua: Said.", "Answered"]);
    // Nobody reads her question, or its answer, but she.
    assert!(
        !seated
            .read()
            .await
            .iter()
            .any(|it| it.contains("Tell them"))
    );
    // What was said there is kept with all it was drawn from.
    let (thread, bob) = (seated.thread, seated.bob.person().unwrap());
    let kept = seated.home.sanctum.store().write(Lane::Normal, move |tx| {
        let seat = arca::testkit::seated(tx, thread, bob);
        let id = aqua::testkit::shared_message(tx, &seat)?;
        Capture::shared_message(tx, &seat, id)
    });
    let kept = kept.await.unwrap().unwrap();
    let own = testing::athanor_kept(&seated.home.sanctum, seated.person()).await;
    let own = ScopeId::Athanor(own);
    assert!(kept.source_scopes.contains(&own));
    assert_eq!(kept.text, "Hello, all.");
}

#[tokio::test]
async fn a_no_leaves_nothing_said_and_the_brain_is_told() {
    let script = Scripted::default()
        .then(ended(&says_aloud()))
        .then(ended(&says("Then I will not.")));
    let seated = seated(script).await;
    let own = seated.asks("Tell them hello").await;
    seated.answers("deny").await;
    seated.home.carry().await;
    assert_eq!(seated.read().await, Vec::<String>::new());
    assert!(seated.told().contains("Your person said no to this."));
    assert_eq!(seated.own(own).await.last().unwrap(), "Answered");
}

#[tokio::test]
async fn a_seat_lost_between_her_yes_and_the_write_says_nothing_whatever_she_allowed() {
    let script = Scripted::default()
        .then(ended(&says_aloud()))
        .then(ended(&says("I could not.")));
    let seated = seated(script).await;
    let own = seated.asks("Tell them hello").await;
    // She said yes, and the write is decided again. Before it is made, she
    // sits there no more.
    seated.answers("allow_once").await;
    testing::unseat(&seated.home.sanctum, seated.thread, seated.person()).await;
    seated.home.carry().await;
    assert_eq!(seated.read().await, Vec::<String>::new());
    assert!(seated.told().contains("There is no such thread."));
    assert_eq!(seated.own(own).await.last().unwrap(), "Answered");
}

#[tokio::test]
async fn someone_seated_between_her_yes_and_the_write_has_her_asked_again() {
    let script = Scripted::default()
        .then(ended(&says_aloud()))
        .then(ended(&says("Said.")));
    let seated = seated(script).await;
    let own = seated.asks("Tell them hello").await;
    let (first, _) = seated.card().await.unwrap();
    seated.answers("allow_once").await;
    // Her yes was to those who sat there then. Somebody sits there since.
    let third = testing::neighbour(&seated.home.sanctum, 3).await;
    let now = [seated.person(), seated.bob.person().unwrap(), third];
    testing::sits(&seated.home.sanctum, seated.thread, &now).await;
    seated.home.carry().await;
    assert_eq!(seated.read().await, Vec::<String>::new());
    assert_eq!(seated.own(own).await.last().unwrap(), "Waiting");
    let (again, _) = seated.card().await.expect("she is asked again");
    assert_ne!(again, first);
    // And her yes to them is good for them.
    seated.answers("allow_once").await;
    seated.home.carry().await;
    assert_eq!(seated.read().await, ["aqua: Hello, all."]);
}

#[tokio::test]
async fn whoever_left_only_narrows_who_reads_and_she_is_not_asked_again() {
    let script = Scripted::default()
        .then(ended(&says_aloud()))
        .then(ended(&says("Said.")));
    let seated = seated(script).await;
    seated.asks("Tell them hello").await;
    seated.answers("allow_once").await;
    testing::unseat(
        &seated.home.sanctum,
        seated.thread,
        seated.bob.person().unwrap(),
    )
    .await;
    seated.home.carry().await;
    assert!(seated.card().await.is_none());
    let events = seated
        .home
        .events(&seated.alice, ThreadRef::Shared(seated.thread), None);
    let read = super::turns::waiting(&mut events.await.unwrap()).await;
    assert_eq!(read.len(), 1);
}

#[tokio::test]
async fn a_card_and_a_page_s_state_beside_are_held_as_words_are() {
    let card =
        json!({ "kind": "poll", "content": { "q": "Tea?" }, "acts": ["yes"], "beside": true });
    let state = json!({ "key": "board", "value": { "n": 1 }, "at_revision": 0, "beside": true });
    let script = Scripted::default()
        .then(ended(&calls("place_card", &card.to_string())))
        .then(ended(&calls("write_frame_state", &state.to_string())))
        .then(ended(&says("Done.")));
    let seated = seated(script).await;
    let own = seated.asks("Put a poll there").await;
    assert_eq!(seated.read().await, Vec::<String>::new());
    seated.answers("allow_once").await;
    seated.home.carry().await;
    // The card is there, and the write of the page's state is asked about
    // by itself: it is other words.
    assert_eq!(seated.read().await, ["card: poll"]);
    assert_eq!(seated.own(own).await.last().unwrap(), "Waiting");
    seated.answers("allow_once").await;
    seated.home.carry().await;
    assert!(seated.told().contains("written"), "{}", seated.told());
    assert_eq!(seated.own(own).await.last().unwrap(), "Answered");
}

#[tokio::test]
async fn what_everyone_seated_could_read_is_said_without_asking() {
    // Alone in the thread, she tells nobody anything new.
    let script = Scripted::default()
        .then(ended(&says_aloud()))
        .then(ended(&says("Said.")));
    let (home, _teller) = live(script);
    let (alice, _) = signs_in(&home, &alice()).await;
    let thread = SharedThreadId::mint(1, numbered(7));
    testing::sits(&home.sanctum, thread, &[alice.person().unwrap()]).await;
    let aside = json!({ "body": "Note it there", "thread": thread, "aside": true });
    home.send(&alice, "k1", aside).await.unwrap();
    home.carry().await;
    let events = home.events(&alice, ThreadRef::Shared(thread), None).await;
    let read = super::turns::waiting(&mut events.unwrap()).await;
    assert_eq!(read.len(), 1);
    assert_eq!(read[0].1, "aqua: Hello, all.");
}

#[tokio::test]
async fn a_question_aside_is_asked_only_where_its_person_sits() {
    let (home, _teller) = live(Scripted::default());
    let (alice, _) = signs_in(&home, &alice()).await;
    testing::let_in(&home.sanctum, &bob()).await;
    let (bob, _) = signs_in(&home, &bob()).await;
    let thread = SharedThreadId::mint(1, numbered(7));
    testing::sits(&home.sanctum, thread, &[bob.person().unwrap()]).await;
    let aside = json!({ "body": "What do they say?", "thread": thread, "aside": true });
    let refused = home.send(&alice, "k1", aside).await.unwrap_err();
    assert_eq!(refused.class(), prima::Class::NotFound);
    // And one that names no shared thread is beside nothing.
    let alone = json!({ "body": "Hi", "aside": true });
    let refused = home.send(&alice, "k2", alone).await.unwrap_err();
    assert_eq!(refused.class(), prima::Class::InvalidArgument);
}

#[tokio::test]
async fn a_turn_asked_beside_a_thread_ends_when_its_person_sits_there_no_more() {
    let script = Scripted::default().then(ended(&says_aloud()));
    let seated = seated(script).await;
    let own = seated.asks("Tell them hello").await;
    assert_eq!(seated.own(own).await.last().unwrap(), "Waiting");
    // She leaves, as the home has it, and whoever hears of seats is told.
    testing::unseated(&seated.home.sanctum, seated.person()).await;
    for _ in 0..4 {
        delivers(&seated.home.aqua, "aqua.seat").await.unwrap();
    }
    assert_eq!(seated.own(own).await.last().unwrap(), "Stopped");
    assert!(seated.home.begun().is_none());
    assert_eq!(seated.read().await, Vec::<String>::new());
}
