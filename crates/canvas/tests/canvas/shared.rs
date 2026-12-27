// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Drawing where others read: a hand chose to speak there, and a turn is
//! cleared of exactly what it draws, or its person is asked.

use arca::Lane;
use canvas::ops::CanvasApply;
use canvas::testkit::{Passage, commit_shared, drawn};
use prima::digest::Digest;
use prima::{Generation, Refusal, Revision, ScopeId, ScopeSet, ThreadRef};
use sanctum::{Caller, Clearance, Said};
use serde_json::{Value as Json, json};

use super::support::*;

/// A turn of Alice's asked beside the shared thread, which read her own rows.
fn beside(home: &Home) -> Caller {
    home.turn(&home.alice, 1, home.own, Some(home.shared))
}

fn scopes(home: &Home, all: &[ThreadRef], of_alice: bool) -> ScopeSet {
    let shared = all.iter().map(|it| ScopeId::Shared(shared_id(*it)));
    let own = of_alice.then(|| home.scope(&home.alice));
    shared.chain(own).collect()
}

#[tokio::test]
async fn what_everyone_there_could_have_read_is_drawn_and_nobody_is_asked() {
    let home = Home::new().await;
    let turn = beside(&home);
    home.drew_on(&turn, &[ScopeId::Shared(shared_id(home.shared))]);
    let drew = home
        .apply(&turn, batch(home.shared, 0, json!([note("a", "x")])))
        .await;
    drew.is("applied");
    let a = home.node(&home.bob, home.shared, "a").await;
    let by = json!({ "person": person_of(&home.alice), "through": "aqua" });
    assert_eq!(a["by"], by);
}

#[tokio::test]
async fn what_draws_on_more_is_asked_about_once_and_drawn_after_a_yes() {
    let home = Home::new().await;
    let turn = beside(&home);
    let ops = json!([note("a", "From my notes: Tuesday."), note("b", "x")]);
    let drawn = batch(home.shared, 0, ops);
    let asked = home.applies(&turn, keyed("k1", &drawn), None).await;
    let card = asked.is("asked")["card"].clone();
    // What it was asked from is the turn's to have read, whatever comes. It
    // touched nothing but what is that thread's.
    assert_eq!(asked.1, scopes(&home, &[home.shared], false));
    assert_eq!(home.revision(&home.alice, home.shared).await, 0);
    // The same call again is the same answer, and another call the same card.
    assert_eq!(home.applies(&turn, keyed("k1", &drawn), None).await, asked);
    let again = home.applies(&turn, keyed("k2", &drawn), None).await;
    assert_eq!(again.is("asked")["card"], card);

    home.settles(&home.alice, &card, "allow_once").await;
    // The first call still says that it was asked.
    assert_eq!(home.applies(&turn, keyed("k1", &drawn), None).await, asked);
    let done = home.applies(&turn, keyed("k3", &drawn), None).await;
    assert_eq!(done.is("applied")["revision"], 1);
    // What stands there was said to everyone there, and is of nothing else.
    let turn = home.turn(&home.bob, 2, home.own, Some(home.shared));
    home.drew_on(&turn, &[]);
    let read = home.read(&turn, json!({ "thread": home.shared })).await;
    assert_eq!(read.1, scopes(&home, &[home.shared], false));
}

/// One decision covers one thing: this batch, by this turn, for whoever sat
/// there.
#[tokio::test]
async fn a_yes_is_to_one_batch_one_turn_and_one_audience() {
    let home = Home::new().await;
    let turn = beside(&home);
    let ask = |ops: Json| batch(home.shared, 0, ops);
    let asked = home.apply(&turn, ask(json!([note("a", "x")]))).await;
    let card = asked.is("asked")["card"].clone();
    home.settles(&home.alice, &card, "allow_once").await;
    // Other words, and the same words of another turn.
    let other = home.apply(&turn, ask(json!([note("a", "y")]))).await;
    assert_ne!(other.is("asked")["card"], card);
    let another = home.turn(&home.alice, 2, home.other, Some(home.shared));
    let theirs = home.apply(&another, ask(json!([note("a", "x")]))).await;
    assert_ne!(theirs.is("asked")["card"], card);
    // It is used up by what it was for.
    home.apply(&turn, ask(json!([note("a", "x")])))
        .await
        .is("applied");

    // Somebody else sits there by the time it is drawn.
    let ask = |base: u64, ops: Json| batch(home.pair, base, ops);
    let turn = home.turn(&home.alice, 3, home.own, Some(home.pair));
    let asked = home.apply(&turn, ask(0, json!([note("a", "x")]))).await;
    let card = asked.is("asked")["card"].clone();
    home.settles(&home.alice, &card, "allow_once").await;
    joins(&home, home.pair, &home.carol).await;
    let again = home.apply(&turn, ask(0, json!([note("a", "x")]))).await;
    assert_ne!(again.is("asked")["card"], card);
}

/// Seats `caller` in `thread` as one who sits there does.
async fn joins(home: &Home, thread: ThreadRef, caller: &Caller) {
    use sanctum::ops::{SharedThreadAdd, SharedThreadHandlers};
    let args = json!({ "thread": thread, "person": person_of(caller) });
    let gate = home.sanctum.gate();
    let call = gate
        .admit::<SharedThreadAdd>(&home.alice, raw(&args))
        .await
        .unwrap();
    SharedThreadHandlers::add(&*home.sanctum, call)
        .await
        .unwrap();
}

#[tokio::test]
async fn a_no_draws_nothing_and_says_nothing_of_the_canvas() {
    let home = Home::new().await;
    home.draws(
        &home.bob,
        home.shared,
        json!([note("theirs", "marked words")]),
    )
    .await;
    let turn = beside(&home);
    let drawn = batch(home.shared, 1, json!([text("theirs", "mine")]));
    let card = home.apply(&turn, drawn.clone()).await.is("asked")["card"].clone();
    home.settles(&home.alice, &card, "deny").await;
    let denied = home.apply(&turn, drawn).await;
    let why = denied.0.unwrap_err();
    assert_eq!(why.reason.as_str(), "line_denied");
    assert!(!why.message.contains("marked") && !why.message.contains("theirs"));
    let node = home.node(&home.alice, home.shared, "theirs").await;
    assert_eq!(node["is"]["note"]["text"], "marked words");
}

#[tokio::test]
async fn the_card_shows_all_of_a_batch_or_there_is_none() {
    let home = Home::new().await;
    let turn = beside(&home);
    let long = "a".repeat(4_000);
    let four = json!([
        note("a", &long),
        note("b", &long),
        note("c", &long),
        note("d", &long)
    ]);
    let too_long = home.apply(&turn, batch(home.shared, 0, four.clone())).await;
    assert_eq!(too_long.refused(), "disclosure_too_long");
    let three = json!([note("a", &long), note("b", &long), note("c", &long)]);
    home.apply(&turn, batch(home.shared, 0, three))
        .await
        .is("asked");
    // It binds only what widens: a hand draws as much, and so does a turn
    // that read nothing they could not.
    home.apply(&home.alice, batch(home.shared, 0, four.clone()))
        .await
        .is("applied");
    home.drew_on(&turn, &[]);
    let more = json!([
        note("e", &long),
        note("f", &long),
        note("g", &long),
        note("h", &long)
    ]);
    home.apply(&turn, batch(home.shared, 1, more))
        .await
        .is("applied");
}

#[tokio::test]
async fn what_a_card_shows_is_every_word_that_would_be_drawn() {
    let home = Home::new().await;
    home.draws(
        &home.bob,
        home.shared,
        json!([note("b", "old"), { "set": { "node": "b", "name": "Bob's" } }]),
    )
    .await;
    let turn = beside(&home);
    let ops = json!([note("a", "One two three"), { "set": { "node": "b", "rect": { "x": 12, "y": 345 } } }]);
    let card = home
        .apply(&turn, batch(home.shared, 1, ops))
        .await
        .is("asked")["card"]
        .clone();
    let facts = facts(&home, &card).await;
    let shown: String = facts
        .iter()
        .filter(|it| it.0 == "Draws")
        .map(|it| it.1.as_str())
        .collect();
    assert!(
        shown.contains("add {\"is\":{\"note\":{\"text\":\"One two three\"}},\"node\":\"a\"}"),
        "{shown}"
    );
    assert!(
        shown.contains("set b (note \"Bob's\") {\"node\":\"b\",\"rect\":{\"x\":12,\"y\":345}}"),
        "{shown}"
    );
    let labels: Vec<_> = facts.iter().map(|it| it.0.as_str()).collect();
    assert_eq!(labels[..4], ["Asked by", "In", "Read by", "Draws on"]);
}

/// What the card `card` shows, by its labels and values.
async fn facts(home: &Home, card: &Json) -> Vec<(String, String)> {
    let card = home.card(&home.alice, card).await;
    let facts = find(&card, "facts")
        .expect("a card has facts")
        .as_array()
        .unwrap()
        .clone();
    let text = |it: &Json, name: &str| it[name].as_str().unwrap().to_owned();
    facts
        .iter()
        .map(|it| (text(it, "label"), text(it, "value")))
        .collect()
}

fn find<'a>(value: &'a Json, name: &str) -> Option<&'a Json> {
    match value {
        Json::Object(held) => held
            .get(name)
            .or_else(|| held.values().find_map(|it| find(it, name))),
        Json::Array(held) => held.iter().find_map(|it| find(it, name)),
        _ => None,
    }
}

/// A file is of its person's own, so a turn that brings one draws on that.
#[tokio::test]
async fn a_file_that_is_brought_in_draws_on_whose_it_is() {
    let home = Home::new().await;
    let turn = beside(&home);
    home.drew_on(&turn, &[]);
    let seen = home.writes(&home.alice, "data/p.png", png(10, 10)).await;
    let ops = json!([{ "bring": { "asset": "p", "file": "data/p.png", "seen": seen } },
        { "add": { "node": "i", "is": { "image": { "asset": "p", "says": "A picture" } } } }]);
    let drawn = batch(home.shared, 0, ops);
    let asked = home.apply(&turn, drawn.clone()).await;
    let card = asked.is("asked")["card"].clone();
    assert_eq!(asked.1, scopes(&home, &[home.shared], true));
    home.settles(&home.alice, &card, "allow_once").await;
    // It was written again meanwhile, at another revision with the same path.
    home.writes(&home.alice, "data/p.png", png(20, 20)).await;
    assert_eq!(home.apply(&turn, drawn).await.refused(), "file_changed");
    assert_eq!(home.revision(&home.bob, home.shared).await, 0);
}

/// Every refusal of a canvas whose nodes hold marked text, with none of it:
/// each is for what the batch alone says, or for a revision.
#[tokio::test]
async fn no_refusal_says_what_is_on_a_canvas() {
    const MARKED: &str = "marked-9f2c";
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    let ops = json!([note(MARKED, MARKED), { "set": { "node": MARKED, "name": MARKED } },
        { "add": { "node": "s", "name": MARKED, "is": { "scene": {} } } },
        { "add": { "node": "g", "name": MARKED, "is": { "group": {} } } }]);
    home.draws(&home.alice, home.own, ops).await;
    let mut met = std::collections::BTreeSet::new();
    for ops in [
        json!([{ "place": { "node": "g", "at": { "inside": "g" } } }]),
        json!([{ "add": { "node": "x", "is": { "light": { "form": "sun" } } } }]),
        json!([{ "add": { "node": "x", "is": { "card": {} } } }]),
        json!([{ "set": { "node": "g", "to": { "group": { "pose": {}, "layout": {} } } } }]),
        json!([{ "set": { "node": "g", "align_to": { "node": "g", "side": "below" } } }]),
        json!([{ "set": { "node": "s", "without": ["nothing"] } }]),
        json!([{ "undo": 1 }]),
        json!([{ "undo": 9 }]),
    ] {
        let why = home
            .apply(&turn, batch(home.own, 1, ops))
            .await
            .0
            .unwrap_err();
        assert!(
            !why.message.contains(MARKED) && !why.reason.as_str().contains(MARKED),
            "{why:?}"
        );
        met.insert(why.reason.as_str().to_owned());
    }
    assert_eq!(met.len(), 8, "{met:?}");
    let ahead = home
        .apply(&turn, batch(home.own, 99, json!([note("x", "x")])))
        .await;
    assert_eq!(ahead.refused(), "revision_unknown");
}

/// What lets a batch in was given for that batch: it lets no other in, of the
/// same turn and in the same transaction either.
#[tokio::test]
async fn a_clearance_lets_in_what_it_was_given_for_and_nothing_else() {
    let home = Home::new().await;
    let turn = beside(&home);
    let args = |text: &str| batch(home.shared, 0, json!([note("n", text)]));
    let read = |text: &str| serde_json::from_value(args(text)).unwrap();
    let alice = person_of(&home.alice);
    let [one, other] = ["One", "Two"].map(|it| drawn(alice, &read(it)).unwrap());
    let gate = home.sanctum.gate();
    let call = gate.admit::<CanvasApply>(&turn, raw(&args("One"))).await;
    let (call, sanctum) = (call.unwrap(), home.sanctum.clone());
    let thread = shared_id(home.shared);
    let writes = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.shared(&call.seat(tx, thread)?);
        let said = Said {
            by: call.actor(),
            fence: Generation::FIRST,
            manifest: Digest::of(b"an Aqua"),
            read_scopes: ScopeSet::from_iter([ScopeId::Shared(thread)]),
            digest: one.digest().unwrap(),
        };
        let given = || match sanctum.flow().clear(&rows, &said)? {
            Clearance::Cleared(clear) => Ok::<_, Refusal>(Passage::Cleared(clear)),
            Clearance::Wider(_) => panic!("everyone there could have read it"),
        };
        let refused = commit_shared(&rows, given()?, other).unwrap_err();
        assert_eq!(refused.reason.as_str(), "clearance_of_another_batch");
        commit_shared(&rows, given()?, one)
    });
    assert_eq!(writes.await.unwrap(), Revision(1));
    let node = home.node(&home.bob, home.shared, "n").await;
    assert_eq!(node["is"]["note"]["text"], "One");
}
