// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading a page at a time, following what changes, and what each answer to
//! a turn says it was worked out from.

use std::collections::BTreeMap;
use std::time::Duration;

use canvas::ops::canvas::Change;
use prima::{ScopeId, ScopeSet, Seq, ThreadRef};
use sanctum::{Caller, Event, Source};
use serde_json::{Value as Json, json};

use super::support::*;

async fn next(changes: &mut Source<Event<Change>>) -> (u64, Json) {
    let next = tokio::time::timeout(Duration::from_secs(5), changes.next()).await;
    let Event {
        seq: Seq(seq),
        data,
    } = next.expect("a change comes").expect("the stream goes on");
    (seq, serde_json::to_value(&data).unwrap())
}

/// Every page of `of`, each held to `most` bytes, and that each names a node.
async fn pages(home: &Home, caller: &Caller, mut args: Json, case: &str, most: usize) -> Vec<Json> {
    let mut nodes = Vec::new();
    loop {
        let page = home.read(caller, args.clone()).await;
        let bytes = page.0.as_ref().unwrap().to_string().len();
        assert!(bytes <= most, "{bytes}");
        let page = page.is(case);
        let told = page["nodes"].as_array().unwrap();
        nodes.extend(told.iter().cloned());
        let Some(next) = page.get("next") else {
            return nodes;
        };
        assert!(!told.is_empty());
        args["after"] = next.clone();
    }
}

#[tokio::test]
async fn a_page_holds_what_its_reader_can_be_told_and_the_next_goes_on() {
    let home = Home::new().await;
    let words = "a".repeat(4_000);
    let ops: Vec<Json> = (0..30)
        .map(|nth| note(&format!("n{nth:02}"), &words))
        .collect();
    home.draws(&home.alice, home.own, json!(ops)).await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    let all = json!({ "thread": home.own });
    for (caller, most) in [(&home.alice, 240 * 1024), (&turn, 31 * 1024)] {
        let nodes = pages(&home, caller, all.clone(), "canvas", most).await;
        let names: Vec<_> = nodes
            .iter()
            .map(|it| it["node"].as_str().unwrap().to_owned())
            .collect();
        let expected: Vec<_> = (0..30).map(|nth| format!("n{nth:02}")).collect();
        assert_eq!(names, expected);
        let outline = json!({ "thread": home.own, "of": { "outline": {} } });
        assert_eq!(
            pages(&home, caller, outline, "outline", most).await.len(),
            30
        );
    }
    // These, and all inside them, once each.
    let group = json!({ "add": { "node": "g", "is": { "group": {} } } });
    let place = |node: &str| json!({ "place": { "node": node, "at": { "inside": "g" } } });
    home.draws(
        &home.alice,
        home.own,
        json!([group, place("n03"), place("n01")]),
    )
    .await;
    let some = json!({ "thread": home.own, "of": { "nodes": ["g", "n03", "n07", "never"] } });
    let nodes = pages(&home, &turn, some, "canvas", 31 * 1024).await;
    let names: Vec<_> = nodes.iter().map(|it| it["node"].clone()).collect();
    assert_eq!(names, ["g", "n01", "n03", "n07"]);
}

#[tokio::test]
async fn each_revision_is_one_change_and_a_reader_comes_back_from_any() {
    let home = Home::new().await;
    let mut follows = home.changes(&home.bob, home.shared, None).await.unwrap();
    home.draws(
        &home.alice,
        home.shared,
        json!([note("a", "x"), note("b", "x")]),
    )
    .await;
    home.draws(&home.bob, home.shared, json!([{ "remove": "a" }]))
        .await;
    let (first, change) = next(&mut follows).await;
    let batch = &change["batch"];
    assert_eq!(
        (first, &batch["revision"], &batch["by"]["person"]),
        (1, &json!(1), &json!(person_of(&home.alice)))
    );
    // Read after its revision, it says how things stand by then.
    let is_gone = batch["gone"] == json!([{ "node": "a", "at": 2 }]);
    assert!(
        is_gone || batch["nodes"].as_array().unwrap().len() == 2,
        "{batch}"
    );
    let (second, change) = next(&mut follows).await;
    assert_eq!(
        (second, &change["batch"]["gone"]),
        (2, &json!([{ "node": "a", "at": 2 }]))
    );
    let mut again = home
        .changes(&home.carol, home.shared, Some(1))
        .await
        .unwrap();
    assert_eq!(next(&mut again).await.0, 2);
    let gap = home
        .changes(&home.carol, home.shared, Some(9))
        .await
        .err()
        .unwrap();
    assert_eq!(
        (gap.class, gap.reason.as_str()),
        (prima::Class::Stale, "replay_gap")
    );
    // A seat that is lost ends it.
    home.unseats(home.shared, &home.carol).await;
    home.draws(&home.alice, home.shared, json!([note("c", "x")]))
        .await;
    let ended = tokio::time::timeout(Duration::from_secs(5), again.next()).await;
    assert!(ended.unwrap().is_none());
}

#[tokio::test]
async fn a_batch_that_is_more_than_an_item_has_its_reader_begin_again() {
    let home = Home::new().await;
    let words = "a".repeat(4_000);
    // Each batch writes a third of what an item holds, and the last lays all
    // of them out again.
    let group =
        json!({ "add": { "node": "g", "is": { "group": { "layout": { "flow": "stack" } } } } });
    home.draws(&home.alice, home.own, json!([group])).await;
    for third in 0..3 {
        let ops = (0..28).map(|nth| {
            let mut op = note(&format!("n{third}{nth:02}"), &words);
            op["add"]["at"] = json!({ "inside": "g" });
            op
        });
        home.draws(&home.alice, home.own, ops.collect()).await;
    }
    let mut follows = home.changes(&home.alice, home.own, None).await.unwrap();
    let gap = json!([{ "set": { "node": "g", "to": { "group": { "layout": { "flow": "stack", "gap": 9 } } } } }]);
    home.draws(&home.alice, home.own, gap).await;
    assert_eq!(next(&mut follows).await, (5, json!({ "reread": true })));
}

/// Any interleaving, repetition and delay of read pages and change items ends
/// at the home's document, by the one rule a reader goes by.
#[tokio::test]
async fn pages_and_changes_merge_to_the_document_in_any_order() {
    let home = Home::new().await;
    let mut pages = Vec::new();
    let read = || async {
        home.read(&home.alice, json!({ "thread": home.own }))
            .await
            .is("canvas")
    };
    home.draws(
        &home.alice,
        home.own,
        json!([note("a", "0"), note("b", "0"), note("c", "0")]),
    )
    .await;
    pages.push(read().await);
    for ops in [
        json!([{ "remove": "a" }]),
        json!([text("b", "1")]),
        json!([note("a", "1")]),
        json!([note("d", "0"), { "remove": "c" }]),
        json!([{ "set": { "node": "b", "align_to": { "node": "a", "side": "below" } } }]),
        json!([{ "remove": "a" }]),
        json!([{ "undo": 7 }]),
    ] {
        home.draws(&home.alice, home.own, ops).await;
        pages.push(read().await);
    }
    let home_has = pages.last().unwrap().clone();
    let mut changes = Vec::new();
    let mut follows = home.changes(&home.alice, home.own, Some(1)).await.unwrap();
    for _ in 1..8 {
        changes.push(next(&mut follows).await.1["batch"].clone());
    }
    // What a reader is told, in some order that is another for each seed.
    let told: Vec<&Json> = pages.iter().chain(&changes).chain(&changes).collect();
    for seed in 0..200_u64 {
        let mut order: Vec<_> = (0..told.len() as u64).collect();
        order.sort_by_key(|at| {
            (at + 1)
                .wrapping_mul(seed * 2 + 1)
                .wrapping_mul(0x9e37_79b9_7f4a_7c15)
                >> 7
        });
        let mut stands: BTreeMap<String, (u64, Option<Json>)> = BTreeMap::new();
        for at in order {
            let item = told[at as usize];
            let mut takes = |node: &Json, at: u64, view: Option<Json>| {
                let held = stands
                    .entry(node.as_str().unwrap().to_owned())
                    .or_insert((0, None));
                if at > held.0 {
                    *held = (at, view);
                }
            };
            for node in item["nodes"].as_array().unwrap() {
                takes(
                    &node["node"],
                    node["changed"].as_u64().unwrap(),
                    Some(node.clone()),
                );
            }
            for gone in item["gone"].as_array().into_iter().flatten() {
                takes(&gone["node"], gone["at"].as_u64().unwrap(), None);
            }
        }
        let ends: Vec<Json> = stands.into_values().filter_map(|it| it.1).collect();
        assert_eq!(json!(ends), home_has["nodes"], "{seed}");
    }
}

/// Another scope each, as if a turn had read a thread its person sits in.
fn scope(nth: u8) -> ScopeId {
    ScopeId::Shared(prima::SharedThreadId::mint(1, [nth; 10]))
}

/// Everything an answer to a turn was worked out from is said with it, and
/// nothing that it was not.
#[tokio::test]
async fn an_answer_to_a_turn_says_what_it_was_worked_out_from() {
    let home = Home::new().await;
    let writes = |nth: u8, base: u64, ops: Json| {
        let turn = home.turn(&home.alice, nth, home.own, None);
        home.drew_on(&turn, &[scope(nth)]);
        let home = &home;
        async move {
            home.apply(&turn, batch(home.own, base, ops))
                .await
                .is("applied")
        }
    };
    let inside = |mut op: Json| {
        op["add"]["at"] = json!({ "inside": "g" });
        op
    };
    let group =
        json!({ "add": { "node": "g", "is": { "group": { "layout": { "flow": "row" } } } } });
    writes(10, 0, json!([group])).await;
    writes(11, 1, json!([inside(note("first", "x"))])).await;
    writes(12, 2, json!([inside(note("last", "x"))])).await;
    writes(13, 3, json!([note("alone", "x")])).await;
    let table = json!({ "add": { "node": "t", "is": { "table": { "columns": [{ "key": "c" }], "rows": [{ "key": "r", "about": { "node": "alone" } }] } } } });
    writes(14, 4, json!([table])).await;
    // One that somebody wrote over, and what it took is of it still.
    writes(15, 5, json!([text("alone", "y")])).await;
    home.draws(&home.alice, home.own, json!([text("alone", "by hand")]))
        .await;

    let turn = home.turn(&home.alice, 1, home.own, None);
    let own = home.scope(&home.alice);
    let read = |of: Json| {
        let (home, turn) = (&home, &turn);
        async move {
            home.read(turn, json!({ "thread": home.own, "of": of }))
                .await
                .1
        }
    };
    let all =
        |nths: &[u8]| -> ScopeSet { nths.iter().map(|nth| scope(*nth)).chain([own]).collect() };
    let nodes = |node: &str| json!({ "nodes": [node] });
    assert_eq!(read(nodes("alone")).await, all(&[13, 15]));
    // Where the last of a row is follows from what is before it.
    assert_eq!(read(nodes("last")).await, all(&[10, 11, 12]));
    // What a row is about is told with it.
    assert_eq!(read(nodes("t")).await, all(&[13, 14, 15]));
    assert_eq!(
        read(json!({ "outline": {} })).await,
        all(&[10, 11, 12, 13, 14, 15])
    );
    assert_eq!(
        read(json!({ "pointed": { "revision": 7, "nodes": ["alone"] } })).await,
        all(&[13, 15])
    );
    assert_eq!(read(json!({ "acts": "alone" })).await, all(&[13, 15]));
    assert_eq!(read(nodes("never")).await, all(&[]));
    // And what was not done says what stopped it.
    let stale = home
        .apply(&turn, batch(home.own, 1, json!([text("alone", "z")])))
        .await;
    stale.is("changed");
    assert_eq!(stale.1, all(&[13, 15]));
    // One that is gone is told with what it was.
    let removed = home
        .apply(&turn, batch(home.own, 7, json!([{ "remove": "alone" }])))
        .await;
    removed.is("applied");
    assert_eq!(removed.1, all(&[13, 14, 15]));
    // A person's own reading is not followed.
    let mine = home.read(&home.alice, json!({ "thread": home.own })).await;
    assert_eq!(mine.1, all(&[]));
}

#[tokio::test]
async fn whoever_is_told_a_place_there_never_was_is_refused() {
    let home = Home::new().await;
    home.draws(&home.alice, home.own, json!([note("a", "x")]))
        .await;
    let read = |args: Json| {
        let home = &home;
        async move {
            let mut whole = json!({ "thread": home.own });
            whole
                .as_object_mut()
                .unwrap()
                .extend(args.as_object().unwrap().clone());
            home.read(&home.alice, whole).await.refused()
        }
    };
    assert_eq!(
        read(json!({ "of": { "acts": "a" }, "after": "x" })).await,
        "place_unreadable"
    );
    assert_eq!(
        read(json!({ "of": { "nodes": ["A"] } })).await,
        "name_unreadable"
    );
    assert_eq!(
        read(json!({ "of": { "parts": format!("sha256:{}", "0".repeat(64)) } })).await,
        "not_found"
    );
    assert_eq!(
        read(json!({ "of": { "parts": "0".repeat(71) } })).await,
        "digest_unreadable"
    );
    let ahead = json!({ "of": { "pointed": { "revision": 9, "nodes": ["a"] } } });
    assert_eq!(read(ahead).await, "revision_unknown");
    let _ = ThreadRef::parse;
}
