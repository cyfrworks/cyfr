// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Thread cards: what a turn puts in a thread, what whoever reads it does
//! with them, and what a canvas is told of all that
//! (`contracts/vectors/cards_stream.json`).

use std::collections::{BTreeMap, BTreeSet};

use aqua::ops::card::{Card, CardAsks, CardStands};
use aqua::ops::{
    CardAct, CardActAnswer, CardHandlers, CardList, CardListAnswer, CardOpenLink,
    CardOpenLinkAnswer, CardsChanges, CardsHandlers, ThreadHandlers, ThreadUpdate,
};
use arca::Lane;
use opus::RunState;
use opus::testkit::Scripted;
use prima::json::{Document, write};
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{
    Class, PersonId, Refusal, ScopeId, ScopeSet, SharedThreadId, StandingId, ThreadCardId,
    ThreadId, ThreadRef, TurnId,
};
use sanctum::testing::{AllowGate, Parts, athanor_of, people, person};
use sanctum::{Event, RawSubject, Source};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use super::assistant::{admitted, read_by, workspace};
use super::turns::{Home, Named, calls, ended, home, home_of, me, says, turns_of, until_it_waits};

const DAY_MS: u64 = 24 * 60 * 60 * 1_000;

/// Puts `cards` in `thread` as a turn of `me`'s does that drew on `read`.
async fn puts_from(
    home: &Home,
    thread: impl Into<Named>,
    cards: Value,
    read: ScopeSet,
) -> Result<Vec<(ThreadCardId, String, u64)>, String> {
    puts_by(home, None, (thread, cards, read)).await
}

/// The same of a turn that `standing` began.
pub(super) async fn puts_by(
    home: &Home,
    standing: Option<StandingId>,
    (thread, cards, read): (impl Into<Named>, Value, ScopeSet),
) -> Result<Vec<(ThreadCardId, String, u64)>, String> {
    let (thread, args) = (thread.into().0, json!({ "cards": cards }).to_string());
    let by = (me(), TurnId::mint(1, [3; 10]), standing);
    let put = home
        .sanctum
        .store()
        .write(Lane::Normal, move |tx| match thread {
            ThreadRef::Own(_) => {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
                aqua::testkit::put_cards(&rows, thread, by, &args, &read)
            }
            ThreadRef::Shared(shared) => {
                let rows = tx.shared(&arca::testkit::seated(tx, shared, me()));
                aqua::testkit::put_cards(&rows, thread, by, &args, &read)
            }
        });
    put.await.unwrap()
}

async fn puts(
    home: &Home,
    thread: impl Into<Named>,
    cards: Value,
) -> Result<Vec<(ThreadCardId, String, u64)>, String> {
    puts_from(home, thread, cards, ScopeSet::new()).await
}

/// The cards of `thread` that `args` ask for, as `me` lists them.
pub(super) async fn list(home: &Home, thread: ThreadId, mut args: Value) -> Vec<Card> {
    args["thread"] = json!(thread);
    let call = admitted::<CardList>(home, me(), "l", &args).await;
    let CardListAnswer::Cards { cards, next } =
        CardHandlers::list(&*home.aqua, call).await.unwrap();
    assert_eq!(next, None);
    cards
}

/// The dismissal of `card` as `me` reads it alone now: at its revision, with
/// what stands inside it.
async fn dismissal(home: &Home, thread: ThreadId, card: ThreadCardId) -> Value {
    let shown = list(home, thread, json!({ "card": card })).await.remove(0);
    json!({ "dismiss": { "card": card, "seen": shown.revision, "holds": shown.holds } })
}

/// What `who` is answered when they do `acts` in `thread`.
pub(super) async fn acts(
    home: &Home,
    who: PersonId,
    thread: impl Into<Named>,
    acts: Value,
) -> Result<CardActAnswer, Class> {
    let args = json!({ "thread": thread.into().0, "acts": acts });
    let call = admitted::<CardAct>(home, who, "a", &args).await;
    let done: Result<_, Refusal> = CardHandlers::act(&*home.aqua, call).await;
    done.map_err(|why| why.class)
}

/// The revisions `acted` says its cards are at.
fn revisions(acted: Result<CardActAnswer, Class>) -> Vec<u64> {
    match acted {
        Ok(CardActAnswer::Acted { cards }) => cards.iter().map(|it| it.revision).collect(),
        other => panic!("{other:?}"),
    }
}

/// What the home said in `thread`, in order.
async fn home_said(home: &Home, thread: ThreadId) -> Vec<String> {
    let read = home.read(me(), thread).await.into_iter();
    read.filter_map(|(_, it)| it.strip_prefix("home: ").map(str::to_owned))
        .collect()
}

#[tokio::test]
async fn a_turn_puts_cards_and_changes_them_and_is_told_once_what_was_done_with_them() {
    let first = json!({ "cards": [
        { "as": "move", "card_kind": "group", "title": "Move the blog" },
        { "as": "write", "card_kind": "task", "title": "Write the pages", "inside": "move" },
        { "card_kind": "question", "title": "Where should it run?", "asks": "one",
          "choices": ["Netlify", "Fly"], "inside": "move", "after": ["write"] },
    ]});
    let script = Scripted::default()
        .then(ended(&calls("put_cards", &first.to_string())))
        .then(ended(&says("Asked.")))
        .then(ended(&says("Fly it is.")));
    let home = home(script);
    let thread = home.say("k1", "Move my blog").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, it)| it.as_str()).collect();
    let expected = [
        "person: Move my blog",
        "card: group: Move the blog",
        "card: task: Write the pages",
        "card: question: Where should it run?",
        "aqua: Asked.",
        "Answered",
    ];
    assert_eq!(said, expected);
    // The brain is told each by its id, its name and its revision.
    let told = write(&home.runs.started()[1].input);
    for named in [
        r#"\"key\":\"C1\""#,
        r#"\"key\":\"C3\""#,
        r#"\"revision\":1"#,
    ] {
        assert!(told.contains(named), "{named}: {told}");
    }

    let cards = list(&home, thread, json!({})).await;
    let [group, task, question] = &cards[..] else {
        panic!("{cards:?}")
    };
    assert_eq!(
        (task.inside, question.inside),
        (Some(group.card), Some(group.card))
    );
    assert_eq!(question.after, [task.card]);
    assert!(question.waits && question.asks == CardAsks::One && !task.waits);
    // All that is done at once is said once, and answered by one turn.
    let which = asked(&home, thread, question.card).await;
    // Whoever lists a card reads the question an answer names, and none of a
    // card that asks nothing.
    assert_eq!(
        (question.question.as_deref(), &task.question),
        (Some(which.as_str()), &None)
    );
    // And whose Aqua put it there.
    assert_eq!(question.by, me());
    let done = json!([
        { "answer": { "card": question.card, "question": which, "picked": [1], "words": "It is \"ours\"" } },
        { "change": { "card": task.card, "set": { "title": "Write four pages" }, "base": 1 } },
        { "dismiss": { "card": group.card, "seen": group.revision, "holds": group.holds } },
    ]);
    assert_eq!(revisions(acts(&home, me(), thread, done).await), [2, 2, 2]);
    home.carry().await;
    let lines = [
        r#"Answered C3 "Where should it run?": "Fly", "It is \"ours\"""#,
        r#"Changed C2 at revision 2 to title "Write four pages""#,
        r#"Dismissed C1 "Move the blog""#,
    ];
    assert_eq!(home_said(&home, thread).await, [lines.join("\n")]);
    assert_eq!(turns_of(&home, thread).await.len(), 2);
    // What is inside what was dismissed is dropped with it.
    assert!(list(&home, thread, json!({})).await.is_empty());
    let closed = list(&home, thread, json!({ "closed": true })).await;
    assert!(closed.iter().all(|it| it.stands == CardStands::Dropped) && closed.len() == 3);
    assert_eq!(closed[2].answer.as_ref().unwrap().picked, ["Fly"]);
}

/// Which question `card` asks now, as a canvas is told it.
async fn asked(home: &Home, thread: impl Into<Named>, card: ThreadCardId) -> String {
    let (picture, _) = picture(&mut changes(home, thread.into().0).await).await;
    let of = picture
        .iter()
        .find(|it| it["id"] == card.to_string())
        .unwrap();
    of["question"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn cards_are_put_whole_or_not_at_all() {
    let home = home(Scripted::default());
    let (thread, other) = (home.say("k1", "Hi").await, workspace(&home).await);
    let known = puts(
        &home,
        thread,
        json!([{ "card_kind": "note", "title": "A" }]),
    )
    .await;
    let (a, key, revision) = known.unwrap().remove(0);
    assert_eq!((key.as_str(), revision), ("C1", 1));
    let elsewhere = puts(
        &home,
        other,
        json!([{ "card_kind": "group", "title": "B" }]),
    )
    .await;
    let elsewhere = elsewhere.unwrap()[0].0;
    let new = json!({ "card_kind": "note", "title": "New" });
    let inside = |of: &str| json!({ "as": "x", "card_kind": "note", "title": "X", "inside": of });
    let id = a.to_string();
    for (cards, why) in [
        // Somebody changed it since it was read, or it is another's.
        (
            json!([new, { "card": a, "base": 7, "title": "Z" }]),
            "1: stale at 1",
        ),
        (
            json!([new, { "card": elsewhere, "base": 1, "title": "Z" }]),
            "1: thread_card_not_found",
        ),
        (
            json!([new, inside(&elsewhere.to_string())]),
            "1: thread_card_link",
        ),
        // Around in a circle, among new ones and with one there is.
        (
            json!([{ "as": "y", "card_kind": "note", "title": "Y", "inside": "x" }, inside("y")]),
            "0: thread_card_loops",
        ),
        (
            json!([inside(&id), { "card": a, "base": 1, "inside": "x" }]),
            "0: thread_card_loops",
        ),
        (
            json!([new, { "card": a, "base": 1, "inside": a }]),
            "1: thread_card_loops",
        ),
        (
            json!([new, { "card": a, "base": 1, "after": [a] }]),
            "1: thread_card_link",
        ),
        // It asks nothing, so nothing is picked.
        (
            json!([new, { "card": a, "base": 1, "choices": ["a"] }]),
            "1: thread_card_choices",
        ),
        (
            json!([new, { "card": a, "base": 1, "asks": "one" }]),
            "1: thread_card_choices",
        ),
    ] {
        assert_eq!(
            puts(&home, thread, cards.clone()).await.unwrap_err(),
            why,
            "{cards}"
        );
        let there = list(&home, thread, json!({})).await;
        let there: Vec<_> = there
            .iter()
            .map(|it| (it.title.as_str(), it.revision))
            .collect();
        assert_eq!(there, [("A", 1)], "{cards}");
    }
    // Once its person dismissed it, it is theirs to have done so.
    let gone = json!([dismissal(&home, thread, a).await]);
    revisions(acts(&home, me(), thread, gone).await);
    for cards in [
        json!([{ "card": a, "base": 2, "title": "Z" }]),
        json!([inside(&id)]),
    ] {
        let refused = puts(&home, thread, cards).await.unwrap_err();
        assert_eq!(refused, "0: thread_card_dismissed");
    }
}

#[tokio::test]
async fn acts_are_done_together_on_cards_and_questions_as_they_were_seen() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let cards = json!([
        { "card_kind": "question", "title": "Tea?", "asks": "one", "choices": ["Yes", "No"] },
        { "card_kind": "question", "title": "Which?", "asks": "many", "choices": ["Mint", "Oolong"] },
        { "card_kind": "question", "title": "When?", "asks": "words" },
        { "card_kind": "task", "title": "Boil water", "mark": "done" },
        { "card_kind": "note", "title": "Cups" },
    ]);
    let put = puts(&home, thread, cards).await.unwrap();
    let [tea, which, when, water, cups] = [0, 1, 2, 3, 4].map(|at: usize| put[at].0);
    let [tea_asks, which_asks, when_asks] = [
        asked(&home, thread, tea).await,
        asked(&home, thread, which).await,
        asked(&home, thread, when).await,
    ];
    let answers = |card: ThreadCardId, question: &str, answer: Value| {
        let mut of = json!({ "card": card, "question": question });
        for (name, value) in answer.as_object().unwrap() {
            of[name] = value.clone();
        }
        json!({ "answer": of })
    };
    // Nothing stands inside any of them.
    let nothing = list(&home, thread, json!({ "card": cups }))
        .await
        .remove(0)
        .holds;
    let drops =
        |card: ThreadCardId| json!({ "dismiss": { "card": card, "seen": 1, "holds": nothing } });
    let titles = |card: ThreadCardId, base: u64| json!({ "change": { "card": card, "set": { "title": "Mugs" }, "base": base } });
    // What was seen is another by now, and so nothing is done.
    for (acts_, at) in [
        (json!([drops(tea), titles(cups, 3)]), 1),
        (
            json!([
                drops(tea),
                drops(which),
                answers(when, &tea_asks, json!({ "words": "Now" }))
            ]),
            2,
        ),
        (
            json!([
                answers(cups, &tea_asks, json!({ "words": "Now" })),
                drops(tea)
            ]),
            0,
        ),
    ] {
        let stale = acts(&home, me(), thread, acts_.clone()).await.unwrap();
        let CardActAnswer::Refused {
            at: of, revision, ..
        } = stale
        else {
            panic!("{acts_}")
        };
        assert_eq!((of, revision), (at, 1), "{acts_}");
    }
    let refused = [
        // What is closed stays so.
        (json!([drops(tea), drops(water)]), Class::Conflict),
        (json!([drops(tea), titles(water, 1)]), Class::Conflict),
        (
            json!([drops(tea), drops(ThreadCardId::mint(1, [9; 10]))]),
            Class::NotFound,
        ),
        (json!([drops(tea), titles(tea, 1)]), Class::InvalidArgument),
        (
            json!([drops(tea), { "change": { "card": cups, "set": {}, "base": 1 } }]),
            Class::InvalidArgument,
        ),
        (
            json!([{ "change": { "card": cups, "set": { "params": "null" }, "base": 1 } }]),
            Class::InvalidArgument,
        ),
        (
            json!([{ "change": { "card": cups, "set": { "title": "a\nb" }, "base": 1 } }]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(tea, &tea_asks, json!({ "picked": [0, 1] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(tea, &tea_asks, json!({ "picked": [2] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(which, &which_asks, json!({ "picked": [1, 1] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(when, &when_asks, json!({ "picked": [0] }))]),
            Class::InvalidArgument,
        ),
        (
            json!([answers(when, &when_asks, json!({ "words": " " }))]),
            Class::InvalidArgument,
        ),
    ];
    for (acts_, class) in refused {
        assert_eq!(
            acts(&home, me(), thread, acts_.clone()).await.unwrap_err(),
            class,
            "{acts_}"
        );
    }
    assert!(home_said(&home, thread).await.is_empty());
    let all = list(&home, thread, json!({})).await;
    assert!(
        all.len() == 4 && all.iter().all(|it| it.revision == 1),
        "{all:?}"
    );

    // A question is answered once, and anew once it is another.
    let answer = json!([answers(tea, &tea_asks, json!({ "picked": [0] }))]);
    assert_eq!(
        revisions(acts(&home, me(), thread, answer.clone()).await),
        [2]
    );
    assert_eq!(
        acts(&home, me(), thread, answer.clone()).await.unwrap_err(),
        Class::Conflict
    );
    let kept = puts(
        &home,
        thread,
        json!([{ "card": tea, "base": 2, "mark": "open" }]),
    )
    .await;
    assert_eq!(kept.unwrap()[0].2, 3);
    let of_tea = list(&home, thread, json!({ "card": tea })).await.remove(0);
    assert!(of_tea.answer.is_some() && !of_tea.waits);
    let again = json!([{ "change": { "card": tea, "set": { "text": "Or coffee" }, "base": 3 } }]);
    assert_eq!(revisions(acts(&home, me(), thread, again).await), [4]);
    // A card is dismissed as it was shown, and not once it is another.
    let late = json!([{ "dismiss": { "card": tea, "seen": 3, "holds": nothing } }]);
    let stale = acts(&home, me(), thread, late).await.unwrap();
    assert!(matches!(stale, CardActAnswer::Refused { revision: 4, .. }));
    let of_tea = list(&home, thread, json!({ "card": tea })).await.remove(0);
    assert!(of_tea.answer.is_none() && of_tea.waits);
    let stale = acts(&home, me(), thread, answer).await.unwrap();
    assert!(matches!(stale, CardActAnswer::Refused { revision: 4, .. }));
    // Nobody else acts in a thread that is not theirs.
    let stranger = people().seated[1];
    let refused = acts(&home, stranger, thread, json!([drops(cups)])).await;
    assert_eq!(refused.unwrap_err(), Class::NotFound);
}

#[tokio::test]
async fn what_only_a_page_keeps_on_a_card_is_told_to_nobody() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    let put = puts(
        &home,
        thread,
        json!([{ "card_kind": "task", "title": "A" }]),
    )
    .await;
    let card = put.unwrap()[0].0;
    let set = |params: &str, base: u64| json!([{ "change": { "card": card, "set": { "params": params }, "base": base } }]);
    let kept = acts(
        &home,
        me(),
        thread,
        set(r#"{"column":"doing","n":1.50}"#, 1),
    )
    .await;
    assert_eq!(revisions(kept), [2]);
    let listed = list(&home, thread, json!({})).await.remove(0);
    let kept: Value = serde_json::from_str(listed.params.as_deref().unwrap()).unwrap();
    assert_eq!(kept, json!({ "column": "doing", "n": 1.5 }));
    // Nothing is left of an empty one.
    assert_eq!(
        revisions(acts(&home, me(), thread, set("{}", 2)).await),
        [3]
    );
    assert_eq!(list(&home, thread, json!({})).await[0].params, None);
    assert!(home_said(&home, thread).await.is_empty());
    assert!(turns_of(&home, thread).await.is_empty() && home.begun().is_none());
}

/// What a turn reads of a card it has read all of, wherever it was written
/// from, and in a shared thread the thread as well.
#[tokio::test]
async fn whoever_lists_cards_has_read_what_they_were_written_from() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let home = home(Scripted::default());
    let (thread, shared) = (home.say("k1", "Hi").await, people().thread);
    let from = ScopeSet::from_iter([lent]);
    let cards = json!([{ "card_kind": "note", "title": "A" }]);
    puts_from(&home, thread, cards.clone(), from.clone())
        .await
        .unwrap();
    puts_from(&home, shared, cards, from).await.unwrap();
    for (of, reads) in [
        (
            json!({ "thread": thread }),
            vec![lent, ScopeId::Athanor(athanor_of(me()))],
        ),
        (
            json!({ "thread": shared }),
            vec![lent, ScopeId::Shared(shared)],
        ),
    ] {
        let caller = person(me());
        let answered = home.sanctum.gate().answer::<CardList>(
            &caller,
            super::turns::raw(&of, "l"),
            |call| {
                let aqua = home.aqua.clone();
                Box::pin(async move { CardHandlers::list(&*aqua, call).await })
            },
            |_| unreachable!("a list is no keyed call"),
        );
        let read = answered.await.unwrap().read;
        for scope in reads {
            assert!(read.contains(&scope), "{of}: {read:?}");
        }
    }
}

#[tokio::test]
async fn a_turn_lists_the_cards_of_its_own_thread_and_says_which_otherwise() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let script = Scripted::default()
        .then(ended(&calls("card-list", "{}")))
        .then(Ok(RunState::Running));
    let home = home(script);
    let thread = workspace(&home).await;
    let cards = json!([{ "card_kind": "note", "title": "Lent" }]);
    puts_from(&home, thread, cards, ScopeSet::from_iter([lent]))
        .await
        .unwrap();
    home.answers_itself();
    let asks = json!({ "body": "What is there?", "thread": thread });
    home.send(&person(me()), "k1", asks).await.unwrap();
    // It goes on: what a turn has read is asked of one that does.
    let mut turn = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut turn).await, None);
    assert!(write(&home.runs.started()[1].input).contains("Lent"));
    let turn = *turns_of(&home, thread).await.last().unwrap();
    assert!(read_by(&home, turn).await.unwrap().contains(&lent));
    // A person says whose cards they mean.
    let call = admitted::<CardList>(&home, me(), "l", &json!({})).await;
    let refused = CardHandlers::list(&*home.aqua, call).await.unwrap_err();
    assert_eq!(refused.class, Class::InvalidArgument);
}

#[tokio::test]
async fn long_lists_are_read_in_pages() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let long = "x".repeat(4_000);
    let cards: Vec<_> = (0..20)
        .map(|n| json!({ "card_kind": "note", "title": format!("{n}"), "text": long }))
        .collect();
    puts(&home, thread, json!(cards)).await.unwrap();
    let (mut titles, mut args) = (Vec::new(), json!({ "thread": thread }));
    loop {
        let call = admitted::<CardList>(&home, me(), "l", &args).await;
        let CardListAnswer::Cards { cards, next } =
            CardHandlers::list(&*home.aqua, call).await.unwrap();
        assert!((1..=7).contains(&cards.len()), "{}", cards.len());
        titles.extend(cards.into_iter().map(|it| it.title));
        match next {
            Some(next) => args["after"] = json!(next),
            None => break,
        }
    }
    let all: Vec<_> = (0..20).map(|n| n.to_string()).collect();
    assert_eq!(titles, all);
}

#[tokio::test]
async fn a_link_is_opened_where_the_card_holds_it_now() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let text = "See (https://a.example/x), or xhttps://b.example.";
    let cards = json!([{ "card_kind": "note", "title": "A", "text": text }]);
    let card = puts(&home, thread, cards).await.unwrap()[0].0;
    let opens = async |who: PersonId, revision: u64, url: &str| {
        let args = json!({ "thread": thread, "card": card, "revision": revision, "url": url });
        let call = admitted::<CardOpenLink>(&home, who, "o", &args).await;
        let opened = CardHandlers::open_link(&*home.aqua, call).await;
        opened.map(|it| match it {
            CardOpenLinkAnswer::Found {} => "found".to_owned(),
            CardOpenLinkAnswer::Refused { reason } => format!("{reason:?}"),
        })
    };
    let link = "https://a.example/x";
    assert_eq!(opens(me(), 1, link).await.unwrap(), "found");
    // Exactly as it is spelt, and no part of another word.
    for other in [
        "https://a.example",
        "https://a.example/x)",
        "https://b.example",
    ] {
        assert_eq!(opens(me(), 1, other).await.unwrap(), "NoLink", "{other}");
    }
    assert_eq!(opens(me(), 2, link).await.unwrap(), "Stale");
    let moves = json!([{ "card": card, "base": 1, "text": "Nothing." }]);
    puts(&home, thread, moves).await.unwrap();
    assert_eq!(opens(me(), 1, link).await.unwrap(), "Stale");
    assert_eq!(opens(me(), 2, link).await.unwrap(), "NoLink");
    let refused = opens(people().seated[1], 2, link).await.unwrap_err();
    assert_eq!(refused.class, Class::NotFound);
}

/// Whatever a page of cards holds, a turn is told all of it, and where to go
/// on.
#[tokio::test]
async fn a_page_of_cards_fits_what_a_turn_is_told() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    // Most of each is its choices, and what is written of its parameters
    // twice over.
    let choices: Vec<_> = (0..8).map(|n| format!("{n}{}", "\"".repeat(99))).collect();
    let params = json!({ "a": "\"".repeat(1_500) });
    let card = |n: usize| {
        json!({ "card_kind": "question", "title": format!("{n}"), "asks": "one",
            "choices": choices, "params": params })
    };
    let cards: Vec<_> = (0..20).map(card).collect();
    puts(&home, thread, json!(cards)).await.unwrap();
    let (mut titles, mut args) = (Vec::new(), json!({ "thread": thread }));
    loop {
        let (cards, next) = told_page(&home, &args).await;
        assert!(cards.len() > 1 || next.is_none(), "{}", cards.len());
        titles.extend(cards.into_iter().map(|it| it.title));
        match next {
            Some(next) => args["after"] = json!(next),
            None => break,
        }
    }
    assert_eq!(titles, (0..20).map(|n| n.to_string()).collect::<Vec<_>>());
}

/// What a turn is told of an answer of `card.list`, which is all of it.
async fn told_page(home: &Home, args: &Value) -> (Vec<Card>, Option<ThreadCardId>) {
    let call = admitted::<CardList>(home, me(), "l", args).await;
    let answer = CardHandlers::list(&*home.aqua, call).await.unwrap();
    let written = serde_json::to_string(&answer).unwrap();
    let told = aqua_core::ToolOutcome::of(prima::json::read(written.as_bytes()).unwrap());
    let aqua_core::ToolOutcome::Done(told) = told else {
        panic!("{told:?}")
    };
    let told = write(told.value());
    assert!(told.len() <= aqua_core::MAX_RESULT_BYTES, "{}", told.len());
    // One that was cut as text would be no such answer.
    let CardListAnswer::Cards { cards, next } = serde_json::from_str(&told).unwrap();
    (cards, next)
}

/// One card may be more than a turn is told at once. Its words end early then,
/// which it says, and what comes after it is reached all the same.
#[tokio::test]
async fn a_card_too_long_to_tell_is_cut_and_the_next_one_is_reached() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let wave = "\u{1f30a}".repeat(4_096);
    // Written as six bytes each, beside the most of all else a card holds.
    let bell = "\u{7}".repeat(4_096);
    let choices: Vec<_> = (0..8)
        .map(|n| format!("{n}{}", "\u{1f30a}".repeat(99)))
        .collect();
    let params = json!("\"".repeat(2_047));
    for (text, words, card) in [
        (&wave, Some(&wave), json!({ "asks": "words" })),
        (
            &bell,
            Some(&bell),
            json!({ "asks": "many", "choices": choices, "params": params }),
        ),
        (&bell, None, json!({ "params": params })),
    ] {
        let mut long = card;
        long["card_kind"] = json!("question");
        long["title"] = json!("\u{1f30a}".repeat(120));
        long["text"] = json!(text);
        let short = json!({ "card_kind": "note", "title": "Whole", "text": "All of it." });
        let put = puts(&home, thread, json!([long, short])).await.unwrap();
        let (long, last) = (put[0].0, put[1].0);
        // A person who reads the one card reads all of it, whatever a turn
        // is told of it.
        let of = list(&home, thread, json!({ "card": long })).await.remove(0);
        assert_eq!((&of.text, of.cut), (text, None));
        if let Some(words) = words {
            let picked: Vec<_> = (0..of.choices.map_or(0, |it| it.len())).collect();
            let answer = json!([{ "answer": {
                "card": long, "question": asked(&home, thread, long).await,
                "picked": picked, "words": words,
            } }]);
            revisions(acts(&home, me(), thread, answer).await);
        }

        let mut args = json!({ "thread": thread });
        let (cards, next) = told_page(&home, &args).await;
        let [first] = &cards[..] else {
            panic!("{} cards", cards.len())
        };
        let expected = (long, Some(true), Some(long));
        assert_eq!((first.card, first.cut, next), expected);
        // Each is a beginning of what is there, and as much as fits is told.
        let told = first.answer.as_ref().map_or("", |it| it.words.as_str());
        assert!(text.starts_with(&first.text) && !first.text.is_empty());
        assert!(words.is_none_or(|it| it.starts_with(told) && !told.is_empty()));
        let whole = serde_json::to_string(first).unwrap().len();
        assert!(whole > aqua_core::MAX_RESULT_BYTES - 1_100, "{whole}");

        args["after"] = json!(next);
        let (cards, next) = told_page(&home, &args).await;
        let [second] = &cards[..] else {
            panic!("{} cards", cards.len())
        };
        assert_eq!((second.card, second.cut, next), (last, None, None));
        assert_eq!(second.text, "All of it.");
        let gone = json!([
            dismissal(&home, thread, long).await,
            dismissal(&home, thread, last).await,
        ]);
        revisions(acts(&home, me(), thread, gone).await);
    }
}

/// A dismissal drops what is inside a card with it, so it names what stood
/// there when the card was shown: a card that came in since is not dropped
/// unseen.
#[tokio::test]
async fn a_dismissal_drops_nothing_that_came_into_the_card_after_it_was_shown() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let cards = json!([{ "card_kind": "group", "title": "Move" }]);
    let group = puts(&home, thread, cards).await.unwrap()[0].0;
    let shown = dismissal(&home, thread, group).await;
    let child = json!([{ "card_kind": "task", "title": "Pack", "inside": group }]);
    puts(&home, thread, child).await.unwrap();
    // The group itself is at the revision it was shown at.
    let stale = acts(&home, me(), thread, json!([shown])).await.unwrap();
    assert!(matches!(stale, CardActAnswer::Refused { revision: 1, .. }));
    assert_eq!(list(&home, thread, json!({})).await.len(), 2);
    let now = json!([dismissal(&home, thread, group).await]);
    assert_eq!(revisions(acts(&home, me(), thread, now).await), [2]);
    assert!(list(&home, thread, json!({})).await.is_empty());
}

/// Whoever is to dismiss a card reads first what goes with it: all inside it,
/// however deep, that is open or done, and nothing that is dropped already or
/// is beside it.
#[tokio::test]
async fn what_a_dismissal_drops_with_a_card_is_listed_before_it() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let cards = json!([
        { "as": "move", "card_kind": "group", "title": "Move" },
        { "as": "pack", "card_kind": "group", "title": "Pack", "inside": "move" },
        { "card_kind": "task", "title": "Books", "inside": "pack", "mark": "done" },
        { "card_kind": "task", "title": "Lamps", "inside": "pack", "mark": "dropped" },
        { "card_kind": "task", "title": "Tea" },
    ]);
    let put = puts(&home, thread, cards).await.unwrap();
    let (group, tea) = (put[0].0, put[4].0);
    let inside = async |of: ThreadCardId| {
        let listed = list(&home, thread, json!({ "inside": of })).await;
        listed.into_iter().map(|it| it.title).collect::<Vec<_>>()
    };
    assert_eq!(inside(group).await, ["Pack", "Books"]);
    assert!(inside(tea).await.is_empty());
    let gone = json!([dismissal(&home, thread, group).await]);
    revisions(acts(&home, me(), thread, gone).await);
    assert!(inside(group).await.is_empty());
    // A card that is not in the thread has nothing inside it to read.
    let args = json!({ "thread": thread, "inside": ThreadCardId::mint(1, [9; 10]) });
    let call = admitted::<CardList>(&home, me(), "l", &args).await;
    let refused = CardHandlers::list(&*home.aqua, call).await.unwrap_err();
    assert_eq!(refused.class, Class::NotFound);
}

/// What an entry leaves out of a card stays, and an empty `inside` takes it
/// out of the one it was in.
#[tokio::test]
async fn a_card_is_taken_out_of_its_group_by_an_empty_inside_and_by_nothing_else() {
    let home = home(Scripted::default());
    let thread = home.say("k1", "Hi").await;
    let cards = json!([
        { "as": "move", "card_kind": "group", "title": "Move" },
        { "card_kind": "task", "title": "Pack", "inside": "move" },
    ]);
    let put = puts(&home, thread, cards).await.unwrap();
    let (group, task) = (put[0].0, put[1].0);
    let inside = async || {
        let of = list(&home, thread, json!({ "card": task })).await;
        of[0].inside
    };
    assert_eq!(inside().await, Some(group));
    let edits = json!([{ "card": task, "base": 1, "title": "Pack the books" }]);
    puts(&home, thread, edits).await.unwrap();
    assert_eq!(inside().await, Some(group));
    let edits = json!([{ "card": task, "base": 2, "inside": "" }]);
    puts(&home, thread, edits).await.unwrap();
    assert_eq!(inside().await, None);
    // What becomes of the group is nothing to it any more.
    let gone = json!([dismissal(&home, thread, group).await]);
    revisions(acts(&home, me(), thread, gone).await);
    let open = list(&home, thread, json!({})).await;
    assert_eq!(open.iter().map(|it| it.card).collect::<Vec<_>>(), [task]);
}

type Changes = Source<Event<Projected<Document>>>;

async fn changes(home: &Home, thread: ThreadRef) -> Changes {
    let subject = json!({ "thread": thread });
    let subject = RawSubject(to_raw_value(&subject).unwrap().into());
    let caller = person(me());
    let grant = home.sanctum.gate().open::<CardsChanges>(&caller, subject);
    CardsHandlers::changes(&*home.aqua, grant.await.unwrap(), None)
        .await
        .unwrap()
}

/// Whoever comes back is drawn it all anew, whatever they had.
#[tokio::test]
async fn a_canvas_that_comes_back_is_drawn_anew_past_its_place() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    let subject = to_raw_value(&json!({ "thread": thread })).unwrap();
    let gate = home.sanctum.gate();
    let caller = person(me());
    let grant = gate.open::<CardsChanges>(&caller, RawSubject(subject.into()));
    let after = Some(prima::Seq(40));
    let changes = CardsHandlers::changes(&*home.aqua, grant.await.unwrap(), after);
    let mut changes = changes.await.unwrap();
    let first = changes.next().await.unwrap();
    assert_eq!((first.seq.0, first.data), (41, Projected::Resync {}));
    assert!(matches!(
        changes.next().await.unwrap().data,
        Projected::Item { refresh: true, .. }
    ));
    let last = changes.next().await.unwrap();
    assert!(last.seq.0 == 43 && matches!(last.data, Projected::Snapshot { .. }));
}

/// Everything `changes` has to say by now: each item, and whether it is of a
/// picture; and the other things that were said, in a word, where they were.
async fn told(changes: &mut Changes) -> Vec<Result<(bool, Value), String>> {
    let mut told = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(changes.next());
        let Some(event) = until_it_waits(&mut next).await else {
            return told;
        };
        told.push(match event.unwrap().data {
            Projected::Item { refresh, data } => {
                Ok((refresh, serde_json::from_str(&write(data.value())).unwrap()))
            }
            Projected::Snapshot { .. } => Err("snapshot".to_owned()),
            Projected::Resync {} => Err("resync".to_owned()),
        });
    }
}

/// The one picture `changes` begins with, and what comes before it.
async fn picture(changes: &mut Changes) -> (Vec<Value>, Vec<String>) {
    let (mut items, mut before) = (Vec::new(), Vec::new());
    let told = told(changes).await;
    let last = told.len() - 1;
    for (at, said) in told.into_iter().enumerate() {
        match said {
            Ok((true, item)) => items.push(item),
            Ok((false, item)) => before.push(item["kind"].as_str().unwrap().to_owned()),
            Err(said) if at == last => assert_eq!(said, "snapshot"),
            Err(said) => before.push(said),
        }
    }
    (items, before)
}

/// The picture of `thread` after a change `changes` has said of it: by a
/// `reset` and no more, after which whoever reads it reads it again.
async fn again(home: &Home, changes: &mut Changes, thread: impl Into<Named>) -> Vec<Value> {
    let thread = thread.into().0;
    let said = told(changes).await;
    let [Ok((false, reset))] = &said[..] else {
        panic!("{said:?}")
    };
    let of = (&reset["kind"], &reset["id"]);
    assert_eq!(of, (&json!("reset"), &json!(thread)));
    assert_eq!(
        names(reset),
        BTreeSet::from(["at", "id", "kind", "revision"].map(str::to_owned))
    );
    *changes = self::changes(home, thread).await;
    picture(changes).await.0
}

/// The names of the members of each kind of item, as the canvas reads them.
fn shapes() -> BTreeMap<(String, bool), BTreeSet<String>> {
    let fixture = include_str!("../../../../contracts/vectors/cards_stream.json");
    let fixture: Value = serde_json::from_str(fixture).unwrap();
    let mut shapes = BTreeMap::new();
    for binding in fixture["bindings"].as_object().unwrap().values() {
        for item in binding["picture"].as_array().unwrap() {
            let own = item["id"] == binding["subject"];
            shapes.insert(shape(item, own), names(item));
        }
    }
    shapes
}

/// A thread is drawn as the one a canvas is open on, or as another beside it.
fn shape(item: &Value, own: bool) -> (String, bool) {
    let kind = item["kind"].as_str().unwrap();
    (kind.to_owned(), kind == "thread" && own)
}

fn names(item: &Value) -> BTreeSet<String> {
    item.as_object().unwrap().keys().cloned().collect()
}

#[tokio::test]
async fn a_canvas_is_drawn_every_card_it_shows_and_drawn_anew_after_each_change() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    let cards = json!([
        { "as": "move", "card_kind": "group", "title": "Move" },
        { "as": "write", "card_kind": "task", "title": "Write", "inside": "move" },
        { "as": "pick", "card_kind": "task", "title": "Pick", "inside": "move", "mark": "done" },
        { "card_kind": "task", "title": "Not now", "inside": "move", "mark": "dropped" },
        { "card_kind": "question", "title": "Where?", "asks": "many", "choices": ["A", "B"],
          "after": ["write", "pick"], "params": [1, { "a": null }] },
        { "card_kind": "group", "title": "Gone", "as": "gone" },
        { "card_kind": "task", "title": "Gone too", "inside": "gone" },
    ]);
    let put = puts(&home, thread, cards).await.unwrap();
    let gone = json!([dismissal(&home, thread, put[5].0).await]);
    revisions(acts(&home, me(), thread, gone).await);

    let mut changes = changes(&home, ThreadRef::Own(thread)).await;
    let (items, before) = picture(&mut changes).await;
    assert!(before.is_empty(), "{before:?}");
    let shapes = shapes();
    for item in &items {
        let own = item["id"] == thread.to_string();
        assert_eq!(&names(item), &shapes[&shape(item, own)], "{item}");
    }
    // Its own item first, then those that wait, the others, and the closed.
    let titles: Vec<_> = items
        .iter()
        .map(|it| it["title"].as_str().unwrap())
        .collect();
    assert_eq!(titles[..2], ["Mornings", "Where?"]);
    let shown: BTreeSet<_> = titles.iter().copied().collect();
    assert_eq!(
        shown,
        BTreeSet::from(["Mornings", "Where?", "Move", "Write", "Pick", "Not now"])
    );
    let own = &items[0];
    assert_eq!(
        (&own["status"], &own["done"], &own["of"]),
        (&json!("needs_you"), &json!(1), &json!(2))
    );
    assert_eq!(
        (&own["at_work"], &own["open_more"]),
        (&json!([]), &json!(0))
    );
    let of = |title: &str| items.iter().find(|it| it["title"] == title).unwrap();
    assert_eq!(
        (&of("Move")["done"], &of("Move")["of"]),
        (&json!(1), &json!(2))
    );
    assert_eq!(
        (&of("Move")["order"], &of("Where?")["order"]),
        (&json!(0), &json!(4))
    );
    assert_eq!(of("Write")["inside"], of("Move")["id"]);
    assert_eq!(
        of("Where?")["after"],
        json!([of("Write")["id"], of("Pick")["id"]])
    );
    assert_eq!(of("Where?")["params"], json!([1, { "a": null }]));
    assert_eq!(
        (&of("Where?")["waits"], &of("Write")["question"]),
        (&json!(true), &Value::Null)
    );
    assert!(told(&mut changes).await.is_empty());

    // An act on two at once is one change, and what it said is there.
    let asks = of("Where?")["question"].clone();
    let done = json!([
        { "answer": { "card": of("Where?")["id"], "question": asks, "picked": [1, 0] } },
        { "change": { "card": of("Write")["id"], "set": { "params": "7" }, "base": 1 } },
    ]);
    assert_eq!(revisions(acts(&home, me(), thread, done).await), [2, 2]);
    let items = again(&home, &mut changes, thread).await;
    let of = |title: &str| items.iter().find(|it| it["title"] == title).unwrap();
    assert_eq!(of("Where?")["answer"]["picked"], json!(["A", "B"]));
    assert_eq!(
        names(&of("Where?")["answer"]),
        BTreeSet::from(["at", "picked", "words"].map(str::to_owned))
    );
    assert_eq!(
        (&items[0]["status"], &of("Write")["params"]),
        (&json!("open"), &json!(7))
    );
    // What is done elsewhere is no change here.
    puts(
        &home,
        home.say("k1", "Hi").await,
        json!([{ "card_kind": "note", "title": "A" }]),
    )
    .await
    .unwrap();
    assert!(told(&mut changes).await.is_empty());
}

#[tokio::test]
async fn a_day_draws_what_is_open_of_the_days_before_and_every_workspace() {
    // The day before the one a test begins on.
    let clock = arca::testkit::clock();
    clock.set_back_ms(DAY_MS);
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_of(Scripted::default(), parts, |parts| {
        AllowGate::default().sanctum(parts)
    });
    let first = home.say("k1", "Hi").await;
    let cards = json!([
        { "card_kind": "task", "title": "Call the plumber" },
        { "card_kind": "task", "title": "Pay the rent", "mark": "done" },
    ]);
    let earlier = puts(&home, first, cards).await.unwrap();
    let day = home.sanctum.store().now().0 / DAY_MS;
    clock.advance_ms(DAY_MS);
    let today = home.say("k2", "Hi again").await;
    assert_ne!(first, today);
    let cards = json!([{ "card_kind": "question", "title": "Lunch?", "asks": "words" }]);
    puts(&home, today, cards.clone()).await.unwrap();
    let busy = workspace(&home).await;
    puts(&home, busy, cards).await.unwrap();

    let mut changes = changes(&home, ThreadRef::Own(today)).await;
    let (items, _) = picture(&mut changes).await;
    let shapes = shapes();
    for item in &items {
        let own = item["id"] == today.to_string();
        assert_eq!(&names(item), &shapes[&shape(item, own)], "{item}");
    }
    let written = |day: u64| opus::utc(day * DAY_MS)[..10].to_owned();
    assert_eq!(items[0]["title"], written(day + 1));
    assert_eq!(
        (&items[0]["status"], &items[0]["threads_more"]),
        (&Value::Null, &json!(0))
    );
    let keys: Vec<_> = items[1..].iter().map(|it| it["card_key"].clone()).collect();
    let before = format!("{}/C1", written(day));
    // What closed on a day before is drawn no more.
    assert_eq!(keys, [json!("C1"), json!(before), Value::Null]);
    assert_eq!(
        (&items[3]["id"], &items[3]["status"]),
        (&json!(busy), &json!("needs_you"))
    );
    // What is still open is acted on where it is shown.
    let drops = json!([dismissal(&home, today, earlier[0].0).await]);
    assert_eq!(revisions(acts(&home, me(), today, drops).await), [2]);
    assert_eq!(
        home_said(&home, today).await,
        [format!(r#"Dismissed {before} "Call the plumber""#)]
    );
    // A workspace that is renamed or put away is told as a card is.
    again(&home, &mut changes, today).await;
    let away = json!({ "thread": busy, "archived": true });
    let call = admitted::<ThreadUpdate>(&home, me(), "u", &away).await;
    ThreadHandlers::update(&*home.aqua, call).await.unwrap();
    let items = again(&home, &mut changes, today).await;
    assert_eq!(items.len(), 2, "{items:?}");
}

#[tokio::test]
async fn so_many_cards_are_drawn_and_the_rest_counted() {
    let home = home(Scripted::default());
    let thread = workspace(&home).await;
    for batch in 0..13 {
        let mark = if batch < 3 { "done" } else { "open" };
        let cards: Vec<_> = (0..20)
            .map(|n| json!({ "card_kind": "note", "title": format!("{batch}/{n}"), "mark": mark }))
            .collect();
        puts(&home, thread, json!(cards)).await.unwrap();
    }
    let more = json!([{ "card_kind": "question", "title": "Which?", "asks": "words" }]);
    puts(&home, thread, more).await.unwrap();
    let (items, _) = picture(&mut changes(&home, ThreadRef::Own(thread)).await).await;
    assert_eq!(items.len(), 1 + 200 + 50);
    assert_eq!(
        (&items[0]["open_more"], &items[0]["closed_more"]),
        (&json!(1), &json!(10))
    );
    assert_eq!(
        (&items[1]["title"], &items[1]["order"]),
        (&json!("Which?"), &json!(260))
    );
}

/// A shared thread's canvas is of several people, and is told of no one's.
#[tokio::test]
async fn a_shared_thread_draws_its_cards_and_itself_and_wakes_nobody() {
    let home = home(Scripted::default());
    let shared: SharedThreadId = people().thread;
    let mine = json!([{ "card_kind": "note", "title": "Mine alone" }]);
    puts(&home, home.say("k1", "Hi").await, mine).await.unwrap();
    let begun = home.begun();
    let cards = json!([{ "card_kind": "task", "title": "Book the train" }]);
    let card = puts(&home, shared, cards).await.unwrap()[0].0;
    let mut changes = changes(&home, ThreadRef::Shared(shared)).await;
    let (items, _) = picture(&mut changes).await;
    let titles: Vec<_> = items
        .iter()
        .map(|it| it["kind"].as_str().unwrap())
        .collect();
    assert_eq!(titles, ["thread", "card"]);
    assert_eq!(
        (&items[0]["status"], &items[0]["at_work"]),
        (&json!("active"), &json!([]))
    );
    assert_eq!(items[1]["title"], "Book the train");
    // Whoever sits there acts on it, and no Aqua is told.
    let other = people().seated[1];
    let done = json!([
        { "change": { "card": card, "set": { "title": "Book two seats" }, "base": 1 } },
    ]);
    assert_eq!(revisions(acts(&home, other, shared, done).await), [2]);
    let items = again(&home, &mut changes, shared).await;
    assert_eq!(items[1]["title"], "Book two seats");
    assert!(begun.is_some() && home.begun().is_none());
    let said = home.read(me(), ThreadRef::Shared(shared)).await;
    assert_eq!(said.len(), 1, "{said:?}");
}
