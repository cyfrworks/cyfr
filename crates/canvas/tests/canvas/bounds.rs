// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A canvas with everything it may hold: that it is drawn on and read whole,
//! and how soon.

use std::time::{Duration, Instant};

use prima::ThreadRef;
use sanctum::Caller;
use serde_json::{Value as Json, json};

use super::support::*;

const NODES: usize = 5_000;
const INSIDE: usize = 499;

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
