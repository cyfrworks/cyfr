// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Drawing where others read: a hand chose to speak there, and a turn is
//! cleared of exactly what it draws, or its person is asked.

use arca::Lane;
use canvas::ops::CanvasApply;
use canvas::testkit::{Passage, commit_shared, drawn};
use prima::digest::Digest;
use prima::{Generation, Refusal, Revision, ScopeId, ScopeSet, ThreadRef};
use sanctum::cards::Chain;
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

/// What one of two people there took back or removed themselves does not come
/// back by what the other undoes, and what they removed does by their own.
#[tokio::test]
async fn an_undo_brings_back_nothing_that_somebody_else_took_away() {
    let home = Home::new().await;
    let (alice, bob, there) = (&home.alice, &home.bob, home.shared);
    let undo = |at: u64| json!([{ "undo": at }]);
    home.draws(bob, there, json!([note("n", "Bob's")])).await;
    home.draws(alice, there, json!([{ "remove": "n" }])).await;
    home.draws(alice, there, undo(2)).await;
    home.draws(bob, there, undo(1)).await;
    for at in [3, 2] {
        let came = home.apply(alice, batch(there, 4, undo(at))).await;
        assert_eq!(came.is("changed")["newer"][0]["what"], "gone", "{at}");
    }
    // He has it there again, and she takes back her own two steps.
    home.draws(bob, there, undo(4)).await;
    home.draws(alice, there, undo(3)).await;
    home.draws(alice, there, undo(2)).await;
    let n = home.node(bob, there, "n").await;
    assert_eq!(n["is"]["note"]["text"], "Bob's");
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
        .filter(|it| it.0 == "On the canvas")
        .map(|it| it.1.as_str())
        .collect();
    assert!(
        shown.contains("add a (note): text: \"One two three\""),
        "{shown}"
    );
    assert!(
        shown.contains("change b (note \"Bob's\"): rect: (x: 12, y: 345)"),
        "{shown}"
    );
    let labels: Vec<_> = facts.iter().map(|it| it.0.as_str()).collect();
    assert_eq!(labels[..4], ["Asked by", "In", "Read by", "Based on"]);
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
        json!([{ "add": { "node": "x", "is": { "box": {} } } }]),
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

/// What a turn is told of a node it read nothing of comes with all that this
/// was drawn from, whatever of it the batch did not go with, and so does what
/// it is told of an asset that no node shows.
#[tokio::test]
async fn what_a_batch_does_not_go_with_is_told_with_what_that_was_drawn_from() {
    let home = Home::new().await;
    let drew = home.turn(&home.alice, 1, home.own, Some(home.shared));
    home.drew_on(&drew, &[ScopeId::Shared(shared_id(home.shared))]);
    let slider = json!({ "label": "x", "least": 0, "most": 10, "value": 8 });
    let ops = json!([
        { "add": { "node": "g", "is": { "group": {} } } },
        { "add": { "node": "h", "at": { "inside": "g" }, "is": { "group": {} } } },
        { "add": { "node": "s", "is": { "slider": slider } } },
        { "add": { "node": "yard", "is": { "scene": {} } } },
    ]);
    home.apply(&drew, batch(home.own, 0, ops))
        .await
        .is("applied");
    let png = home.writes(&home.alice, "data/p.png", png(10, 10)).await;
    let bring = json!({ "bring": { "asset": "p", "file": "data/p.png", "seen": png } });
    home.apply(&drew, batch(home.own, 1, json!([bring])))
        .await
        .is("applied");
    let turn = home.turn(&home.alice, 2, home.own, None);
    let all = scopes(&home, &[home.shared], true);
    for (op, what) in [
        (
            json!({ "set": { "node": "g", "without": ["text"] } }),
            "kind",
        ),
        (
            json!({ "set": { "node": "s", "without": ["label"] } }),
            "label",
        ),
        (
            json!({ "set": { "node": "s", "to": { "slider": { "most": 5 } } } }),
            "most",
        ),
        (
            json!({ "place": { "node": "g", "at": { "inside": "h" } } }),
            "place",
        ),
        (
            json!({ "place": { "node": "s", "at": { "inside": "yard" } } }),
            "kind",
        ),
        (
            json!({ "add": { "node": "m", "at": { "inside": "yard" },
                "is": { "model": { "asset": "p" } } } }),
            "asset",
        ),
    ] {
        home.drew_on(&turn, &[]);
        let came = home.apply(&turn, batch(home.own, 2, json!([op]))).await;
        assert_eq!(came.is("changed")["newer"][0]["what"], what, "{op}");
        assert_eq!(came.1, all, "{op}");
    }
}

/// Whatever a turn is answered of a batch that brings a file in, it has read
/// what that was made from: also where no node shows it, and where nothing
/// was done.
#[tokio::test]
async fn a_file_that_is_brought_in_is_read_whatever_becomes_of_the_batch() {
    let home = Home::new().await;
    let (turn, own) = (
        home.turn(&home.alice, 1, home.own, None),
        home.athanor(&home.alice),
    );
    let from = ScopeSet::from_iter([ScopeId::Shared(shared_id(home.pair))]);
    let (glb, store) = (fixture("plate.glb"), home.sanctum.store());
    let blob = Digest::of(&glb);
    let file = home.files.write(store, own, "data/a.glb", glb, from);
    let seen = file.await;
    let bring = json!({ "bring": { "asset": "a", "file": "data/a.glb", "seen": seen } });
    let all = scopes(&home, &[home.pair], true);
    let gone = json!([bring, text("nobody", "x")]);
    let came = home.apply(&turn, batch(home.own, 0, gone)).await;
    came.is("changed");
    assert_eq!(came.1, all);
    let came = home.apply(&turn, batch(home.own, 0, json!([bring]))).await;
    came.is("applied");
    assert_eq!(came.1, all);
    // The asset remembers it for whoever asks of it later.
    let later = home.turn(&home.alice, 2, home.own, None);
    home.drew_on(&later, &[]);
    let of = json!({ "thread": home.own, "of": { "parts": blob.to_string() } });
    let parts = home.read(&later, of).await;
    assert_eq!(parts.is("parts")["parts"][0]["part_name"], "plate");
    assert_eq!(parts.1, all);
    // Where it goes on is read before the file is looked for: it says nothing of
    // whether that is there.
    for blob in [blob.to_string(), format!("sha256:{}", "0".repeat(64))] {
        let of = json!({ "thread": home.own, "of": { "parts": blob }, "after": "nowhere" });
        let came = home.read(&later, of).await;
        assert_eq!(came.refused(), "place_unreadable");
    }
    // Of bytes the canvas has none of, there is nothing to tell.
    let of = json!({ "thread": home.own, "of": { "parts": format!("sha256:{}", "0".repeat(64)) } });
    let nothing = home.read(&later, of).await.is("parts");
    assert_eq!(
        (&nothing["parts"], &nothing["plays"]),
        (&json!([]), &json!([]))
    );
}

/// What falls away with a model's file is told by what that file calls its
/// parts, and a model that goes takes its file along: a turn that swaps the
/// one or removes the other has read what the file was made from, though
/// neither has it any longer.
#[tokio::test]
async fn a_turn_that_takes_an_asset_away_has_read_what_that_was_made_from() {
    let home = Home::new().await;
    let own = home.athanor(&home.alice);
    let store = home.sanctum.store();
    let named = |name: &str| parts_named(std::iter::once(name.to_owned()));
    let lent = ScopeSet::from_iter([ScopeId::Shared(shared_id(home.pair))]);
    let files = &home.files;
    let theirs = files.write(store, own, "data/theirs.glb", named("Tuesday"), lent);
    let theirs = theirs.await;
    let mine = files.write(store, own, "data/mine.glb", named("lid"), ScopeSet::new());
    let mine = mine.await;
    let model = |node: &str, scene: &str| {
        let parts = json!([{ "node_index": 0, "hidden": true }]);
        json!({ "add": { "node": node, "at": { "inside": scene },
            "is": { "model": { "asset": "theirs", "parts": parts } } } })
    };
    // Its person put it there. So no node says where it comes from, and each
    // stands alone: what is beside one is told with it.
    let ops = json!([
        { "add": { "node": "yard", "is": { "scene": {} } } },
        { "add": { "node": "shed", "is": { "scene": {} } } },
        { "bring": { "asset": "theirs", "file": "data/theirs.glb", "seen": theirs } },
        model("swapped", "yard"),
        model("removed", "shed"),
    ]);
    home.draws(&home.alice, home.own, ops).await;

    let turn = home.turn(&home.alice, 1, home.own, None);
    let all = scopes(&home, &[home.pair], true);
    let swap = json!([
        { "bring": { "asset": "mine", "file": "data/mine.glb", "seen": mine } },
        { "set": { "node": "swapped", "to": { "model": { "asset": "mine" } } } },
    ]);
    for (at, ops, fell) in [
        (1, swap, json!("parts.0")),
        (2, json!([{ "remove": "removed" }]), Json::Null),
    ] {
        home.drew_on(&turn, &[]);
        let came = home.apply(&turn, batch(home.own, at, ops)).await;
        assert_eq!(came.is("applied")["replaced"][0]["what"], fell);
        assert_eq!(came.1, all, "at {at}");
    }
}

/// What is carried over as a model's file is replaced goes by what the old file
/// calls its parts, and so does what falls away. Whoever is told of either later
/// has read what that file was made from, though nothing shows it any more. A
/// model of which nothing was said has nothing of it.
#[tokio::test]
async fn what_a_replaced_file_left_on_a_node_is_from_what_that_was_made_from() {
    let home = Home::new().await;
    let (own, store) = (home.athanor(&home.alice), home.sanctum.store());
    let named = |names: &[&str]| parts_named(names.iter().map(|it| (*it).to_owned()));
    let lent = ScopeSet::from_iter([ScopeId::Shared(shared_id(home.pair))]);
    let files = &home.files;
    let bytes = named(&["Tuesday", "gone"]);
    let theirs = files.write(store, own, "data/theirs.glb", bytes, lent);
    let theirs = theirs.await;
    let bytes = named(&["lid", "Tuesday"]);
    let mine = files.write(store, own, "data/mine.glb", bytes, ScopeSet::new());
    let mine = mine.await;
    let model = |node: &str, parts: Json| {
        let mut is = json!({ "asset": "theirs" });
        if parts != json!([]) {
            is["parts"] = parts;
        }
        json!({ "add": { "node": node, "at": { "inside": format!("of_{node}") },
            "is": { "model": is } } })
    };
    let scene =
        |node: &str| json!({ "add": { "node": format!("of_{node}"), "is": { "scene": {} } } });
    let points = |node: &str, at: &str, part: u64| {
        let about = json!({ "node": at, "node_index": part, "point": { "x": 1, "y": 2, "z": 3 } });
        json!({ "add": { "node": node, "at": { "inside": format!("of_{at}") },
            "is": { "annotation": { "about": about, "text": "x" } } } })
    };
    // Its person puts them there and replaces the file: what a hand writes is
    // from nothing by itself.
    let ops = json!([
        { "bring": { "asset": "theirs", "file": "data/theirs.glb", "seen": theirs } },
        scene("carries"),
        scene("falls"),
        scene("held"),
        scene("plain"),
        model("carries", json!([{ "node_index": 0, "hidden": true }])),
        model("falls", json!([{ "node_index": 1, "hidden": true }])),
        model("held", json!([])),
        model("plain", json!([])),
        points("stays", "held", 0),
        points("drops", "held", 1),
    ]);
    home.draws(&home.alice, home.own, ops).await;
    let shows =
        |node: &str| json!({ "set": { "node": node, "to": { "model": { "asset": "mine" } } } });
    let ops = json!([
        { "bring": { "asset": "mine", "file": "data/mine.glb", "seen": mine } },
        shows("carries"),
        shows("falls"),
        shows("held"),
        shows("plain"),
    ]);
    let swapped = home.draws(&home.alice, home.own, ops).await;

    let later = home.turn(&home.alice, 1, home.own, None);
    home.drew_on(&later, &[]);
    let (all, mine) = (scopes(&home, &[home.pair], true), scopes(&home, &[], true));
    for (node, from) in [
        ("carries", &all),
        ("falls", &all),
        ("stays", &all),
        ("drops", &all),
        ("plain", &mine),
    ] {
        let of = json!({ "thread": home.own, "of": { "nodes": [node] } });
        let told = home.read(&later, of).await;
        assert_eq!(told.1, *from, "{node}");
    }
    let carried = home.node(&home.alice, home.own, "carries").await;
    let part = &carried["is"]["model"]["parts"][0];
    assert_eq!(part["node_index"], 1, "{carried}");

    // Whoever goes by how it was is told that the part went.
    let hides = json!([{ "set": { "node": "falls", "to": { "model": {
        "parts": [{ "node_index": 1, "hidden": false }] } } } }]);
    let came = home
        .apply(&later, batch(home.own, swapped - 1, hides))
        .await;
    assert_eq!(came.is("changed")["newer"][0]["what"], "parts.1");
    assert_eq!(came.1, all);
}

/// A model shows another file for a while, and then the first again. What was
/// said of a part of it went by what that other file calls its parts, whether
/// it stayed or fell away, and says so once the file is gone.
#[tokio::test]
async fn what_went_by_a_file_that_is_shown_no_more_is_from_what_that_was_made_from() {
    let named = |names: &[&str]| parts_named(names.iter().map(|it| (*it).to_owned()));
    for (is_override, other) in [
        (true, ["base", "lid"]),
        (true, ["base", "top"]),
        (false, ["base", "lid"]),
        (false, ["base", "top"]),
    ] {
        let home = Home::new().await;
        let (own, store) = (home.athanor(&home.alice), home.sanctum.store());
        let lent = ScopeSet::from_iter([ScopeId::Shared(shared_id(home.pair))]);
        let files = &home.files;
        let mine = files.write(
            store,
            own,
            "data/mine.glb",
            named(&["lid"]),
            ScopeSet::new(),
        );
        let mine = mine.await;
        let theirs = files.write(store, own, "data/theirs.glb", named(&other), lent);
        let theirs = theirs.await;
        let (mut model, mut ops) = (json!({ "asset": "mine" }), Vec::new());
        if is_override {
            model["parts"] = json!([{ "node_index": 0, "hidden": true }]);
        } else {
            let about = json!({ "node": "box", "node_index": 0,
                "point": { "x": 1, "y": 2, "z": 3 } });
            ops.push(json!({ "add": { "node": "note", "at": { "inside": "yard" },
                "is": { "annotation": { "about": about, "text": "x" } } } }));
        }
        let mut draws = vec![
            json!({ "bring": { "asset": "mine", "file": "data/mine.glb", "seen": mine } }),
            json!({ "add": { "node": "yard", "is": { "scene": {} } } }),
            json!({ "add": { "node": "box", "at": { "inside": "yard" },
                "is": { "model": model } } }),
        ];
        draws.append(&mut ops);
        home.draws(&home.alice, home.own, json!(draws)).await;
        let shows = |asset: &str| json!({ "set": { "node": "box", "to": { "model": { "asset": asset } } } });
        let brings = json!({ "bring": { "asset": "theirs", "file": "data/theirs.glb",
            "seen": theirs } });
        for ops in [json!([brings, shows("theirs")]), json!([shows("mine")])] {
            home.draws(&home.alice, home.own, ops).await;
        }

        let later = home.turn(&home.alice, 1, home.own, None);
        home.drew_on(&later, &[]);
        let node = if is_override { "box" } else { "note" };
        let of = json!({ "thread": home.own, "of": { "nodes": [node] } });
        let told = home.read(&later, of).await;
        let case = format!("override: {is_override}, {other:?}");
        assert_eq!(told.1, scopes(&home, &[home.pair], true), "{case}");
        let is = &told.is("canvas")["nodes"][0]["is"];
        let part = if is_override {
            &is["model"]["parts"][0]
        } else {
            &is["annotation"]["about"]
        };
        assert_eq!(part["node_index"] == 0, other[1] == "lid", "{case}: {is}");
    }
}

/// A refusal says something of the file it is for, and of the asset that has
/// the name another was to have: whoever is refused has read what those were
/// made from.
#[tokio::test]
async fn a_refusal_for_a_file_or_an_asset_is_told_with_what_that_was_made_from() {
    let home = Home::new().await;
    let (turn, own) = (
        home.turn(&home.alice, 1, home.own, None),
        home.athanor(&home.alice),
    );
    let writes = async |path: &str, bytes: Vec<u8>, from: ThreadRef| {
        let from = ScopeSet::from_iter([ScopeId::Shared(shared_id(from))]);
        let store = home.sanctum.store();
        home.files.write(store, own, path, bytes, from).await
    };
    let brings = |file: &str, seen: Revision| {
        let bring = json!({ "bring": { "asset": "a", "file": file, "seen": seen } });
        batch(home.own, 0, json!([bring]))
    };
    let words = writes("data/words.png", b"No picture.".to_vec(), home.pair).await;
    let first = writes("data/a.png", png(10, 10), home.pair).await;
    let from = |threads: &[ThreadRef]| scopes(&home, threads, true);

    let came = home.apply(&turn, brings("data/a.png", Revision(9))).await;
    assert_eq!(came.refused(), "file_changed");
    assert_eq!(came.1, from(&[home.pair]));
    let came = home.apply(&turn, brings("data/words.png", words)).await;
    came.refused();
    assert_eq!(came.1, from(&[home.pair]));

    let came = home.apply(&turn, brings("data/a.png", first)).await;
    came.is("applied");
    let other = writes("data/b.png", png(20, 20), home.shared).await;
    let mut taken = brings("data/b.png", other);
    taken["base"] = json!(1);
    let came = home.apply(&turn, taken).await;
    assert_eq!(came.refused(), "asset_name_taken");
    assert_eq!(came.1, from(&[home.pair, home.shared]));
}

/// A change that says nothing, and a row that is new to its table, are refused for
/// what is there, and a bound for all there is: a turn that is told of either has
/// read what that was written from, and one that is refused for its own words has
/// read nothing more.
#[tokio::test]
async fn a_refusal_for_what_is_on_the_canvas_is_told_with_what_that_was_written_from() {
    let home = Home::new().await;
    let table = json!([{ "add": { "node": "t", "is": { "table": {
        "columns": [{ "key": "a" }], "rows": [{ "key": "one", "cells": ["1"] }] } } } },
        note("n", "Beside it")]);
    let writer = home.turn(&home.alice, 1, home.own, None);
    home.drew_on(&writer, &[ScopeId::Shared(shared_id(home.pair))]);
    home.apply(&writer, batch(home.own, 0, table))
        .await
        .is("applied");

    let from = |threads: &[ThreadRef]| scopes(&home, threads, false);
    for (nth, set, why, read) in [
        (
            2,
            json!({ "columns": [{ "key": "a" }] }),
            "set_changes_nothing",
            from(&[home.pair]),
        ),
        (
            3,
            json!({ "rows": [{ "key": "two", "about": { "node": "n" } }] }),
            "row_without_cells",
            from(&[home.pair]),
        ),
    ] {
        let later = home.turn(&home.alice, nth, home.own, None);
        home.drew_on(&later, &[]);
        let set = json!([{ "set": { "node": "t", "to": { "table": set } } }]);
        let came = home.apply(&later, batch(home.own, 1, set)).await;
        assert_eq!(came.refused(), why);
        assert_eq!(came.1, read, "{why}");
    }
    // How full it is and how far it has come are of all there is.
    let deep: Vec<_> = (0..10)
        .map(|nth| {
            let mut op = json!({ "add": { "node": format!("g{nth}"), "is": { "group": {} } } });
            if nth > 0 {
                op["add"]["at"] = json!({ "inside": format!("g{}", nth - 1) });
            }
            op
        })
        .collect();
    for (nth, base, ops, why) in [
        (5, 1, json!(deep), "too_deep"),
        (6, 9, json!([note("m", "A")]), "revision_unknown"),
    ] {
        let later = home.turn(&home.alice, nth, home.own, None);
        home.drew_on(&later, &[]);
        let came = home.apply(&later, batch(home.own, base, ops)).await;
        assert_eq!(came.refused(), why);
        assert_eq!(came.1, from(&[home.pair]), "{why}");
    }
    // It names nothing that is there.
    let later = home.turn(&home.alice, 4, home.own, None);
    home.drew_on(&later, &[]);
    let ops = json!([note("m", "A"), note("m", "B")]);
    let came = home.apply(&later, batch(home.own, 1, ops)).await;
    came.refused();
    assert_eq!(came.1, from(&[]));
}

/// A file that is brought in is looked at once more as the batch is written.
/// What it was written from by then counts too: for a refusal, where it is
/// another file, and for the asset, where the same bytes were written again
/// from more.
#[tokio::test]
async fn a_file_that_is_written_again_meanwhile_counts_with_what_it_is_from_by_then() {
    let home = Home::new().await;
    let (turn, own) = (
        home.turn(&home.alice, 1, home.own, None),
        home.athanor(&home.alice),
    );
    let (one, both) = (
        scopes(&home, &[home.pair], false),
        scopes(&home, &[home.pair, home.shared], true),
    );
    let more = scopes(&home, &[home.shared], false);
    let store = home.sanctum.store();
    let writes = async |path: &str, edge: u32, from: &ScopeSet| {
        let bytes = png(edge, edge);
        home.files
            .write(store, own, path, bytes, from.clone())
            .await
    };
    let (seen, _, _) = (
        writes("data/a.png", 8, &one).await,
        writes("data/other.png", 9, &more).await,
        writes("data/same.png", 8, &more).await,
    );
    let brings = |name: &str| {
        let bring = json!({ "bring": { "asset": name, "file": "data/a.png", "seen": seen } });
        batch(home.own, 0, json!([bring]))
    };
    home.files
        .is_written_anew(own, "data/a.png", "data/other.png");
    let came = home.apply(&turn, brings("a")).await;
    assert_eq!(came.refused(), "file_changed");
    assert_eq!(came.1, both);

    writes("data/b.png", 8, &one).await;
    home.files
        .is_written_anew(own, "data/b.png", "data/same.png");
    let mut same = brings("b");
    same["ops"][0]["bring"]["file"] = json!("data/b.png");
    let came = home.apply(&turn, same).await;
    came.is("applied");
    assert_eq!(came.1, both);
    // The asset has all of it for whoever asks of it later.
    let later = home.turn(&home.alice, 2, home.own, None);
    home.drew_on(&later, &[]);
    let blob = Digest::of(&png(8, 8)).to_string();
    let of = json!({ "thread": home.own, "of": { "parts": blob } });
    assert_eq!(home.read(&later, of).await.1, both);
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
            chain: Chain::whole(Digest::of(b"an Aqua")),
            read_scopes: ScopeSet::from_iter([ScopeId::Shared(thread)]),
            digest: one.digest().unwrap(),
            asked: None,
        };
        let given = || match sanctum.flow().clear(&rows, &said)? {
            Clearance::Cleared(clear) => Ok::<_, Refusal>(Passage::Cleared(clear)),
            Clearance::Wider(_) | Clearance::Refused(_) => {
                panic!("everyone there could have read it")
            }
        };
        let refused = commit_shared(&rows, given()?, other).unwrap_err();
        assert_eq!(refused.reason.as_str(), "clearance_of_another_batch");
        commit_shared(&rows, given()?, one)
    });
    assert_eq!(writes.await.unwrap(), Revision(1));
    let node = home.node(&home.bob, home.shared, "n").await;
    assert_eq!(node["is"]["note"]["text"], "One");
}
