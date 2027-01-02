// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A canvas with everything it may hold: that it is drawn on and read whole,
//! and how soon.

use std::time::{Duration, Instant};

use arca::testkit::{by_hand, opening_in, read_by_hand};
use prima::ThreadRef;
use sanctum::Caller;
use serde_json::{Value as Json, json};

use super::support::*;

const NODES: usize = 5_000;
const INSIDE: usize = 499;
const MODELS: usize = 64;
/// How long the name of a part is beside its two first letters, where 4,096
/// of them come to as much as a file may have.
const LONG: usize = 62;

fn inside(group: usize, nth: usize, words: &str) -> Json {
    json!({ "add": {
        "node": format!("n{group}_{nth:03}"), "at": { "inside": format!("g{group}") },
        "is": { "note": { "text": words } },
    } })
}

/// Fills `thread`: 5,000 nodes, in groups that each hold as many as one
/// may, of words that come to most of 4 MiB.
async fn fills(home: &Home, caller: &Caller, thread: ThreadRef) {
    let words = "w".repeat(400);
    let mut ops: Vec<Json> = Vec::with_capacity(NODES);
    for group in 0..NODES / (INSIDE + 1) {
        ops.push(json!({ "add": { "node": format!("g{group}"), "is": { "group": {} } } }));
        ops.extend((0..INSIDE).map(|nth| inside(group, nth, &words)));
    }
    assert_eq!(ops.len(), NODES);
    for batch in ops.chunks(200) {
        home.draws(caller, thread, json!(batch)).await;
    }
}

/// A batch of as many operations as one may have, all over the canvas.
fn everywhere(words: &str) -> Json {
    let set = |nth: usize| text(&format!("n{}_{:03}", nth % 10, nth), words);
    (0..256).map(set).collect()
}

/// Every page of the whole canvas, and how long each took.
async fn reads(home: &Home, caller: &Caller, thread: ThreadRef) -> (usize, Vec<Duration>) {
    let (mut count, mut took) = (0, Vec::new());
    let mut args = json!({ "thread": thread });
    loop {
        let began = Instant::now();
        let page = home.read(caller, args.clone()).await;
        took.push(began.elapsed());
        let page = page.is("canvas");
        count += page["nodes"].as_array().unwrap().len();
        let Some(next) = page.get("next") else {
            return (count, took);
        };
        args["after"] = next.clone();
    }
}

#[tokio::test]
async fn a_full_canvas_is_drawn_on_and_read_whole() {
    let home = Home::new().await;
    fills(&home, &home.alice, home.shared).await;
    let base = home.revision(&home.bob, home.shared).await;
    let one = batch(home.shared, base, json!([note("one_more", "x")]));
    assert_eq!(home.apply(&home.bob, one).await.refused(), "too_many_nodes");
    let all = batch(home.shared, base, everywhere("x"));
    let applied = home.apply(&home.bob, all).await.is("applied");
    assert_eq!(applied["revision"], json!(base + 1));
    let (count, pages) = reads(&home, &home.carol, home.shared).await;
    assert_eq!(count, NODES);
    assert!(pages.len() > 10);
}

/// Up to when anything may have been taken out of a node is kept with it.
#[tokio::test]
async fn what_nobody_remembers_is_told_as_that() {
    let home = Home::new().await;
    let rows = |keys: &str| -> Json {
        let keys = (0..100).map(|nth| json!({ "key": format!("{keys}{nth}"), "cells": [] }));
        keys.collect()
    };
    let is = |keys: &str| json!({ "table": { "columns": [{ "key": "c" }], "rows": rows(keys) } });
    let add = json!({ "add": { "node": "t", "is": is("a") } });
    let read = home.draws(&home.alice, home.own, json!([add])).await;
    let anew = json!([
        { "set": { "node": "t", "without": ["rows"] } },
        { "set": { "node": "t", "to": is("b") } },
    ]);
    home.draws(&home.alice, home.own, anew).await;
    // Something else is written, which reads its marks and keeps them.
    let name = json!([{ "set": { "node": "t", "name": "Today" } }]);
    home.draws(&home.alice, home.own, name).await;
    let late = json!([{ "set": { "node": "t", "to": { "table": { "rows": rows("a") } } } }]);
    let came = home
        .apply(&home.alice, batch(home.own, read, late))
        .await
        .is("applied");
    // All but those that are remembered are told at revision 0.
    let told = came["replaced"].as_array().unwrap();
    let unknown = told.iter().filter(|it| it["revision"] == 0).count();
    assert!(unknown > 0, "{came}");
    assert_eq!(told.len() as u64 + came["more"].as_u64().unwrap(), 100);
}

/// A table that is kept with any number of marks of what was taken out of it
/// is removed, and neither that nor anything before it is past undoing.
#[tokio::test]
async fn an_old_table_that_is_removed_takes_no_history_with_it() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    let is = json!({ "table": { "columns": [{ "key": "c" }] } });
    let ops = json!([note("n", "first"), { "add": { "node": "t", "is": is } }]);
    home.draws(&home.alice, home.own, ops).await;
    let said = home
        .draws(&home.alice, home.own, json!([text("n", "second")]))
        .await;
    let marks = read_by_hand(&folder.0, "SELECT marks FROM canvas_nodes WHERE node = 't'");
    let marks = marks[0][0].1.strip_suffix('}').unwrap();
    let person = person_of(&home.alice);
    let old = (0..240_000).map(|nth| {
        let at = 3 + nth / 6_000;
        format!(r#","rows.r{nth}":[{at},"hand","{person}",{at}]"#)
    });
    let old: String = old.collect();
    by_hand(
        &folder.0,
        &format!(
            "UPDATE canvas_nodes SET marks = '{marks}{old}}}', changed = 42 WHERE node = 't';
             UPDATE canvas_scenes SET revision = 42;"
        ),
    );
    let gone = home
        .draws(&home.alice, home.own, json!([{ "remove": "t" }]))
        .await;
    for undone in [gone, said] {
        let undo = json!([{ "undo": undone }]);
        let came = home.apply(&home.alice, batch(home.own, gone, undo)).await;
        assert_eq!(came.is("applied")["replaced"], json!([]));
    }
    let node = home.node(&home.alice, home.own, "n").await;
    assert_eq!(node["is"]["note"]["text"], "first");
    home.node(&home.alice, home.own, "t").await;
}

/// How many of the nodes that went are remembered at most.
const REMEMBERED: usize = 20_000;

/// How many more than that a canvas has that a test begins with.
const MORE: usize = 3_000;

/// How many nodes of all canvases in `folder` are remembered as gone, and
/// since which revision.
fn gone_in(folder: &Folder) -> (usize, u64) {
    let rows = read_by_hand(
        &folder.0,
        "SELECT CAST(count(*) AS TEXT), CAST(coalesce(min(revision), 0) AS TEXT) FROM canvas_gone",
    );
    let [(_, count), (_, first)] = &rows[0][..] else {
        panic!("{rows:?}");
    };
    (count.parse().unwrap(), first.parse().unwrap())
}

/// Has `count` notes be gone of the canvas that `folder` has, 255 at each
/// revision from the first on, as if they had been drawn and removed there. It
/// is at the revision after the last of them.
fn went_by_hand(folder: &Folder, person: &str, count: usize) -> u64 {
    let last = 1 + count.div_ceil(255) as u64;
    let scene = "(SELECT scope_id, thread_id FROM canvas_scenes)";
    by_hand(
        &folder.0,
        &format!(
            "WITH RECURSIVE each(nth) AS (SELECT 0 UNION ALL SELECT nth + 1 FROM each WHERE nth < {count} - 1)
             INSERT INTO canvas_gone (scope_id, thread_id, node, made, revision, person_id, by_hand)
             SELECT of.scope_id, of.thread_id, 'r' || nth, 1, 2 + nth / 255, '{person}', 1
             FROM each, {scene} of;
             UPDATE canvas_scenes SET revision = {last};
             UPDATE canvas_log SET revision = {last};"
        ),
    );
    last
}

/// A home from before it was kept which of its id a node was that went opens in
/// a small part of the 14 seconds a migration may take, whatever its canvases
/// were cleared of: nearly all of one at once, three times over, and as many as
/// were remembered, 255 at a time.
#[tokio::test]
async fn a_home_whose_canvases_were_cleared_before_is_opened_in_time() {
    let folder = Folder::new();
    let clock = arca::testkit::clock();
    let old = arca::DomainSpec {
        migrations: &canvas::DOMAIN.migrations[..4],
        statements: &[],
        ..canvas::DOMAIN
    };
    let opened = opening_in(&folder.0, None, &[sanctum::DOMAIN, old], &clock).unwrap();
    opened.lease.release().await.unwrap();
    // As what undoes a removal has each node: some hundred letters, and its marks.
    let mark = r#"[7,"hand","usr_01a0a1b2-c3d4-7e5f-8a6b-7c8d9e0f1a2b",7]"#;
    let words = "w".repeat(100);
    by_hand(
        &folder.0,
        &format!(
            r#"CREATE TABLE each_of (nth INTEGER PRIMARY KEY);
            WITH RECURSIVE each(nth) AS (SELECT 0 UNION ALL SELECT nth + 1 FROM each WHERE nth < 127499)
            INSERT INTO each_of SELECT nth FROM each;
            INSERT INTO canvas_gone (scope_id, thread_id, node, revision, person_id, by_hand)
            SELECT 'owner', 'cleared', 'n' || (nth / 4921) || '_' || nth, 10 * (1 + nth / 4921), 'person', 1
            FROM each_of WHERE nth < 3 * 4921;
            INSERT INTO canvas_history (scope_id, thread_id, revision, person_id, by_hand, pieces, assets, size)
            SELECT 'owner', 'cleared', 10 * (1 + nth / 4921), 'person', 1,
                '[[{{"restore":{{"nodes":[' || group_concat('{{"node":{{"id":"n' || (nth / 4921) || '_' || nth
                    || '","made":7}},"kind":"note","inside":null,"order":0,"held":{{"props":{{"text":"{words}"}},"marks":{{"place":{mark},"text":{mark}}},"folded":0}},"holds":[],"used":null,"stands":null,"sources":[]}}')
                    || ']}}}}]]', '[]', 0
            FROM each_of WHERE nth < 3 * 4921 GROUP BY nth / 4921;
            INSERT INTO canvas_gone (scope_id, thread_id, node, revision, person_id, by_hand)
            SELECT 'owner', 'redrawn', 'n' || nth, 1 + nth / 255, 'person', 1 FROM each_of;
            DROP TABLE each_of;"#
        ),
    );
    let began = Instant::now();
    let opened = opening_in(&folder.0, None, &[sanctum::DOMAIN, canvas::DOMAIN], &clock).unwrap();
    let took = began.elapsed();
    println!("took {took:?}");
    assert!(took < Duration::from_secs(3), "{took:?}");
    let rows = read_by_hand(
        &folder.0,
        "SELECT thread_id, count(*) AS n, max(made) AS made FROM canvas_gone GROUP BY thread_id",
    );
    let rows: Vec<Vec<&str>> = rows
        .iter()
        .map(|row| row.iter().map(|(_, value)| value.as_str()).collect())
        .collect();
    assert_eq!(
        rows,
        [["cleared", "14763", "0"], ["redrawn", "127500", "0"]]
    );
    opened.lease.release().await.unwrap();
}

/// What went before it was kept which of its id it was comes back by undoing
/// the very revision it went by, and that is undone and done again like any
/// other. Where another removed it last, it is said that it was not taken back.
#[tokio::test]
async fn what_went_before_comes_back_by_the_revision_it_went_by() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    let (alice, bob, there) = (&home.alice, &home.bob, home.shared);
    let undo = |at: u64| json!([{ "undo": at }]);
    let is_there = |node: &'static str| {
        let of = json!({ "thread": there, "of": { "nodes": [node] } });
        let read = home.read(alice, of);
        async move {
            !read.await.is("canvas")["nodes"]
                .as_array()
                .unwrap()
                .is_empty()
        }
    };
    home.draws(alice, there, json!([note("a", "x"), note("b", "x")]))
        .await;
    home.draws(alice, there, json!([{ "remove": "a" }])).await;
    home.draws(alice, there, json!([{ "remove": "b" }])).await;
    home.draws(alice, there, undo(3)).await;
    home.draws(bob, there, json!([{ "remove": "b" }])).await;
    // As its migration leaves what was there.
    by_hand(&folder.0, "UPDATE canvas_gone SET made = 0, went = NULL");

    let came = home.apply(alice, batch(there, 5, undo(3))).await;
    assert_eq!(came.is("changed")["newer"][0]["what"], "gone");
    assert!(!is_there("b").await);
    // Her own, there and back, and what was before it.
    for (at, stands) in [(2, true), (6, false), (7, true), (8, false), (2, true)] {
        home.draws(alice, there, undo(at)).await;
        assert_eq!(is_there("a").await, stands, "{at}");
    }
    home.draws(bob, there, undo(5)).await;
    assert!(is_there("b").await);
}

/// Whatever is drawn anew however often, no more than so many are remembered
/// that went, the newest. A canvas that has more comes down to that as it is
/// drawn on, and what went before them is not brought back.
#[tokio::test]
async fn so_many_of_those_that_went_are_remembered_and_the_oldest_go_first() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    let (alice, own) = (&home.alice, home.own);
    home.draws(alice, own, json!([note("n", "x")])).await;
    let person = person_of(alice).to_string();
    let last = went_by_hand(&folder, &person, REMEMBERED + MORE);
    let mut counts = vec![gone_in(&folder).0];
    while counts.last() > Some(&REMEMBERED) {
        assert!(counts.len() < 6, "{counts:?}");
        home.draws(alice, own, json!([text("n", &counts.len().to_string())]))
            .await;
        counts.push(gone_in(&folder).0);
    }
    assert!(counts.is_sorted_by(|one, next| one > next), "{counts:?}");
    let (count, first) = gone_in(&folder);
    // Those that went together with the last to go went with it.
    assert!(count > REMEMBERED - 255, "{count}");
    // Whoever names one is told that it is gone, and when only of the newest.
    for (node, at) in [
        (format!("r{}", REMEMBERED + MORE - 1), last),
        ("r0".to_owned(), 0),
    ] {
        let base = home.revision(alice, own).await;
        let came = home
            .apply(alice, batch(own, base, json!([text(&node, "x")])))
            .await;
        let newer = came.is("changed")["newer"][0].clone();
        assert_eq!(
            (&newer["what"], &newer["revision"]),
            (&json!("gone"), &json!(at))
        );
    }
    // One more that goes is remembered, and those that went first are not.
    let base = home.draws(alice, own, json!([{ "remove": "n" }])).await;
    assert!(gone_in(&folder).0 <= REMEMBERED);
    assert!(gone_in(&folder).1 >= first);
    home.draws(alice, own, json!([{ "undo": base }])).await;
    home.node(alice, own, "n").await;
}

/// Who follows a canvas of which it is no longer remembered when something
/// went reads it anew.
#[tokio::test]
async fn whoever_missed_what_is_no_longer_remembered_reads_anew() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    let (alice, own) = (&home.alice, home.own);
    home.draws(alice, own, json!([note("a", "x"), note("b", "x")]))
        .await;
    home.draws(alice, own, json!([{ "remove": "a" }])).await;
    home.draws(alice, own, json!([{ "remove": "b" }])).await;
    by_hand(&folder.0, "DELETE FROM canvas_gone WHERE node = 'a'");
    let mut follows = home.changes(alice, own, Some(1)).await.unwrap();
    let mut told = Vec::new();
    for _ in 0..2 {
        let event = follows.next().await.unwrap();
        told.push(serde_json::to_value(&event.data).unwrap());
    }
    assert_eq!(told[0], json!({ "reread": true }));
    assert_eq!(told[1]["batch"]["gone"], json!([{ "node": "b", "at": 3 }]));
}

/// It says nothing of a build that is not optimised, or of a machine that is
/// busy, so it runs when asked: `CARGO_PROFILE_TEST_OPT_LEVEL=3 cargo test -p
/// canvas --test canvas bounds -- --ignored --nocapture`.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "a speed is of an optimised build on a machine that is not busy"]
async fn a_full_canvas_is_drawn_on_and_read_in_time() {
    let home = Home::new().await;
    fills(&home, &home.alice, home.shared).await;
    let mut follows = home.changes(&home.bob, home.shared, None).await.unwrap();
    let least = |took: &[Duration]| took.iter().min().copied().unwrap();
    let (mut applies, mut told) = (Vec::new(), Vec::new());
    for nth in 0..5 {
        let base = home.revision(&home.alice, home.shared).await;
        let all = batch(home.shared, base, everywhere(&nth.to_string()));
        let began = Instant::now();
        home.apply(&home.alice, all).await.is("applied");
        applies.push(began.elapsed());
        let began = Instant::now();
        while follows.next().await.unwrap().seq.0 <= base {}
        told.push(began.elapsed());
    }
    let (_, pages) = reads(&home, &home.carol, home.shared).await;
    let mut bytes = png(64, 64);
    bytes.resize(20_000_000, 7);
    let seen = home.writes(&home.alice, "data/p.png", bytes).await;
    let bring = json!({ "bring": { "asset": "p", "file": "data/p.png", "seen": seen } });
    let shows =
        json!({ "add": { "node": "p", "is": { "image": { "asset": "p", "says": "It" } } } });
    home.draws(&home.alice, home.own, json!([bring, shows]))
        .await;
    let of = json!({ "thread": home.own, "of": { "nodes": ["p"] } });
    let read = home.read(&home.alice, of).await.is("canvas");
    let (blob, mut pieces, mut from) = (read["assets"][0]["blob"].clone(), Vec::new(), json!(0));
    while !from.is_null() {
        let piece = json!({ "thread": home.own, "blob": blob, "from": from });
        let began = Instant::now();
        let piece = home.asset(&home.alice, piece).await.is("piece");
        pieces.push(began.elapsed());
        from = piece["next"].clone();
    }
    assert_eq!(pieces.len(), 153);
    pages
        .iter()
        .for_each(|it| assert!(*it < Duration::from_millis(250)));
    pieces.sort_unstable();
    let mut pages = pages;
    pages.sort_unstable();
    let (page, piece) = (pages[pages.len() / 2], pieces[pieces.len() / 2]);
    let (applied, change) = (least(&applies), least(&told));
    println!("a batch {applied:?}, its change {change:?}, a page {page:?}, a piece {piece:?}");
    assert!(applied < Duration::from_millis(100), "{applies:?}");
    assert!(change < Duration::from_millis(50), "{told:?}");
    assert!(page < Duration::from_millis(20), "{pages:?}");
    assert!(piece < Duration::from_millis(5), "{pieces:?}");
}

/// How long `caller` is about each of `of` on `thread`, the least of a few
/// times: a page, a batch, an act and an item of the stream.
async fn all_that_read_it(home: &Home, thread: ThreadRef) -> [(&'static str, Duration); 4] {
    let caller = &home.alice;
    let mut least = [Duration::MAX; 4];
    let mut follows = home.changes(caller, thread, None).await.unwrap();
    for nth in 0..5 {
        let base = home.revision(caller, thread).await;
        let face = home.node(caller, thread, "b").await["face"].clone();
        let press =
            json!({ "thread": thread, "node": "b", "seen": face, "did": { "pressed": {} } });
        let mut took = Vec::new();
        let began = Instant::now();
        home.read(caller, json!({ "thread": thread }))
            .await
            .is("canvas");
        took.push(began.elapsed());
        let ops = json!([text("n", &nth.to_string())]);
        let began = Instant::now();
        home.apply(caller, batch(thread, base, ops))
            .await
            .is("applied");
        took.push(began.elapsed());
        let began = Instant::now();
        while follows.next().await.unwrap().seq.0 <= base {}
        took.push(began.elapsed());
        let began = Instant::now();
        home.acts(caller, raw(&press)).await.is("acted");
        took.push(began.elapsed());
        least = std::array::from_fn(|at| least[at].min(took[at]));
    }
    let [page, batch, item, act] = least;
    [
        ("a page", page),
        ("a batch", batch),
        ("its change", item),
        ("an act", act),
    ]
}

/// As the test above, and run as it is.
///
/// A canvas of as many models as one holds, each of as many parts as a file
/// has and as long names as they may have, is one of a few nodes to whoever
/// does not ask what a part is called.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "a speed is of an optimised build on a machine that is not busy"]
async fn what_models_call_their_parts_costs_nobody_who_does_not_ask() {
    let home = Home::new().await;
    let button = json!({ "add": { "node": "b", "is": { "button": { "label": "Go" } } } });
    home.draws(&home.alice, home.own, json!([button, note("n", "x")]))
        .await;
    let without = all_that_read_it(&home, home.own).await;
    for nth in 0..MODELS {
        let path = format!("data/{nth}.glb");
        let glb = parts_named((0..4_096).map(|part| format!("{nth:02}{part:-<LONG$}")));
        let seen = home.writes(&home.alice, &path, glb).await;
        let ops = json!([{ "bring": { "asset": format!("a{nth}"), "file": path, "seen": seen } }]);
        home.draws(&home.alice, home.own, ops).await;
    }
    let with = all_that_read_it(&home, home.own).await;
    for ((what, without), (_, with)) in without.into_iter().zip(with) {
        println!("took {without:?} without models, {with:?} with: {what}");
        assert!(
            with < without + Duration::from_millis(20),
            "{what}: {with:?}"
        );
    }
}

/// How long each of three times took that `ops` was done to `thread` and then
/// undone, by turns.
async fn done_and_undone(home: &Home, thread: ThreadRef, ops: Json) -> Vec<Duration> {
    let caller = &home.alice;
    let mut took = Vec::new();
    for _ in 0..3 {
        for is_undo in [false, true] {
            let base = home.revision(caller, thread).await;
            let undoes = json!([{ "undo": base }]);
            let ops = if is_undo { undoes } else { ops.clone() };
            let began = Instant::now();
            let came = home.apply(caller, batch(thread, base, ops)).await;
            took.push(began.elapsed());
            came.is("applied");
        }
    }
    took
}

/// As the test above, and run as it is.
///
/// Whatever fills a canvas goes at once and comes back at once: everything
/// else that writes in the home waits for either, and one write has a quarter
/// of a second.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "a speed is of an optimised build on a machine that is not busy"]
async fn all_of_a_canvas_is_removed_and_comes_back_in_time() {
    let home = Home::new().await;
    let (caller, group) = (
        &home.alice,
        |node: &str| json!({ "add": { "node": node, "is": { "group": {} } } }),
    );
    let within = |at: &str, mut op: Json| {
        op["add"]["at"] = json!({ "inside": at });
        op
    };
    // As many nodes as there are.
    home.draws(caller, home.own, json!([group("all")])).await;
    let groups = (0..9).map(|nth| within("all", group(&format!("g{nth}"))));
    home.draws(caller, home.own, groups.collect()).await;
    for nth in 0..9 {
        let note = |at: usize| within(&format!("g{nth}"), note(&format!("n{nth}_{at}"), "x"));
        let ops: Vec<Json> = (0..500).map(note).collect();
        for ops in ops.chunks(250) {
            home.draws(caller, home.own, json!(ops)).await;
        }
    }
    let nodes = done_and_undone(&home, home.own, json!([{ "remove": "all" }])).await;
    // As much of each as there is: shapes of 300 fills, to the last byte.
    let far = json!({ "x": 63, "y": 255, "z": 255 });
    let fill = json!({ "from": { "x": 0, "y": 0, "z": 0 }, "to": far });
    let is = json!({ "edge": 1_000, "blocks": [{ "key": "a" }], "fills": vec![fill; 300] });
    let yard = json!({ "add": { "node": "yard", "is": { "scene": {} } } });
    home.draws(caller, home.other, json!([yard])).await;
    let shapes = 205;
    let shape = |nth: usize| {
        let shape = json!({ "add": { "node": format!("v{nth}"), "is": { "voxels": is } } });
        within("yard", shape)
    };
    // Each is as much as one batch fills, and one person draws so often a
    // minute.
    for nth in 0..shapes {
        if nth % 50 == 0 {
            home.clock.advance_ms(60_000);
        }
        home.draws(caller, home.other, json!([shape(nth)])).await;
    }
    let bytes = done_and_undone(&home, home.other, json!([{ "remove": "yard" }])).await;
    let clears = |nth: usize| json!({ "set": { "node": format!("v{nth}"), "without": ["fills"] } });
    let cleared = (0..shapes).map(clears).collect();
    let cleared = done_and_undone(&home, home.other, cleared).await;
    println!("took 4,510 nodes removed and undone, by turns: {nodes:?}");
    println!("took {shapes} shapes removed and undone, by turns: {bytes:?}");
    println!("took {shapes} shapes cleared and undone, by turns: {cleared:?}");
    let all = [nodes, bytes, cleared].concat();
    assert!(all.iter().all(|it| *it < Duration::from_millis(250)));
}

/// A canvas that is drawn anew over and over, as much of it as one batch may,
/// is drawn on in time however often that was, and so is one from before that
/// remembers far more than it may, which its next batches bring down.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "a speed is of an optimised build on a machine that is not busy"]
async fn a_canvas_that_was_drawn_anew_any_number_of_times_is_drawn_on_in_time() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    let (alice, own) = (&home.alice, home.own);
    home.draws(alice, own, json!([note("n", "x")])).await;
    let mut took: Vec<(&str, Duration)> = Vec::new();
    let mut base = went_by_hand(&folder, &person_of(alice).to_string(), 255_000);
    let mut follows = home.changes(alice, own, Some(base)).await.unwrap();
    for round in 0..90 {
        let was = |nth: usize| format!("r{}_{nth}", round - 1);
        let mut ops: Vec<Json> = Vec::new();
        if round > 0 {
            ops.push(json!({ "remove": was(0) }));
        }
        let group = format!("r{round}_0");
        ops.push(json!({ "add": { "node": group, "is": { "group": {} } } }));
        ops.extend((1..255).map(|nth| {
            let mut op = note(&format!("r{round}_{nth}"), "x");
            op["add"]["at"] = json!({ "inside": group });
            op
        }));
        // As much, and as little, and that undone and done again.
        for (what, ops) in [
            ("drawn anew", json!(ops)),
            ("a word", json!([text("n", &round.to_string())])),
            ("undone", json!([{ "undo": base + 2 }])),
        ] {
            let began = Instant::now();
            home.apply(alice, batch(own, base, ops)).await.is("applied");
            took.push((what, began.elapsed()));
            base += 1;
            let began = Instant::now();
            while follows.next().await.unwrap().seq.0 < base {}
            took.push(("told", began.elapsed()));
        }
        if round % 20 == 19 {
            home.clock.advance_ms(60_000);
        }
    }
    let all: Vec<Duration> = ["drawn anew", "a word", "undone", "told"]
        .map(|what| {
            let took = took.iter().filter(|(it, _)| *it == what);
            let mut took: Vec<Duration> = took.map(|(_, took)| *took).collect();
            took.sort_unstable();
            println!(
                "took {what}: {:?} median, {:?} most",
                took[took.len() / 2],
                took[took.len() - 1]
            );
            took[took.len() - 1]
        })
        .to_vec();
    println!("{:?} remembered", gone_in(&folder));
    assert!(gone_in(&folder).0 <= REMEMBERED);
    assert!(all.iter().all(|it| *it < Duration::from_millis(250)));
}
