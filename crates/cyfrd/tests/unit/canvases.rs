// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Canvases of a whole home, as a person's page reaches them: over HTTP and
//! a socket, through the Gate and into rows, beside an Aqua whose program
//! draws as a test has it do.

use prima::b64;
use sanctum::testing::purging;
use serde_json::{Value, json};
use tokio::time::timeout;

use super::world::{Page, WITHIN, World};
use super::*;
use crate::opening::tests::Folder;

impl Page<'_> {
    async fn draws(&self, thread: &Value, base: u64, ops: Value) {
        let args = json!({ "thread": thread, "base": base, "ops": ops });
        let drawn = self.does("canvas.apply", args).await;
        assert_eq!(drawn["applied"]["revision"], base + 1, "{drawn}");
    }

    async fn reads(&self, thread: &Value) -> Value {
        let read = self.does("canvas.read", json!({ "thread": thread })).await;
        read["canvas"].clone()
    }

    /// Presses the button `node` as it stands.
    async fn presses(&self, thread: &Value, node: &str) -> Value {
        let read = self.reads(thread).await;
        let nodes = read["nodes"].as_array().unwrap();
        let seen = &nodes.iter().find(|it| it["node"] == node).unwrap()["face"];
        let args =
            json!({ "thread": thread, "node": node, "seen": seen, "did": { "pressed": {} } });
        self.does("canvas.act", args).await["acted"].clone()
    }
}

fn button(node: &str) -> Value {
    json!({ "add": { "node": node, "is": { "button": { "label": "Go" } } } })
}

fn note(node: &str, text: &str) -> Value {
    json!({ "add": { "node": node, "is": { "note": { "text": text } } } })
}

fn is_ended(said: &Value) -> bool {
    said["data"]["turn"]["state"] == "answered"
}

#[tokio::test]
async fn an_aqua_draws_and_is_told_what_its_person_presses_there() {
    let world = World::new().await;
    let [alice, bob] = world.people().await;
    alice.thinks().await;
    let made = alice
        .does("thread.create", json!({ "title": "Work" }))
        .await;
    let thread = &made["created"]["thread"];
    let mut page = alice.socket().await;
    page.follows(1, "canvas.changes", json!({ "thread": thread }))
        .await;
    page.follows(2, "thread.events", json!({ "thread": thread }))
        .await;

    // Its program names no thread: the turn's own is the one it draws on.
    let ops = json!([button("go"), note("n", "Ready")]);
    world.draws([
        ("canvas-read", json!({})),
        ("canvas-apply", json!({ "base": 0, "ops": ops })),
    ]);
    world.draws([]);
    let says = json!({ "thread": thread, "body": "Draw me a button" });
    alice.does("message.send", says).await;
    let drawn = page.until(1, |_| true).await["data"]["batch"].clone();
    assert_eq!(
        (&drawn["revision"], &drawn["nodes"][0]["node"]),
        (&json!(1), &json!("go"))
    );
    let by = json!({ "person": alice.person, "through": "aqua" });
    assert_eq!((&drawn["by"], &drawn["nodes"][0]["by"]), (&by, &by));
    page.until(2, is_ended).await;

    assert_eq!(
        alice.presses(thread, "go").await,
        json!({ "revision": 2, "told": true })
    );
    page.until(2, is_ended).await;
    let told = world.script.lock().unwrap().told.clone();
    assert_eq!(told.len(), 2, "{told:?}");
    assert!(
        told[1].contains("Your person pressed the button") && told[1].contains("You drew it"),
        "{told:?}"
    );

    // To everybody else there is no such thread.
    let ops = json!([note("b", "x")]);
    for (name, args) in [
        ("canvas.read", json!({ "thread": thread })),
        (
            "canvas.apply",
            json!({ "thread": thread, "base": 2, "ops": ops }),
        ),
    ] {
        assert_eq!(bob.refused(name, args).await, "not_found", "{name}");
    }
    drop((alice, bob, page));
    world.closes().await;
}

#[tokio::test]
async fn an_aqua_draws_where_others_read_once_its_person_said_yes() {
    let world = World::new().await;
    let [alice, bob] = world.people().await;
    alice.thinks().await;
    let made = alice
        .does("shared_thread.create", json!({ "title": "Plans" }))
        .await;
    let thread = &made["created"]["thread"];
    let sits = json!({ "thread": thread, "person": bob.person });
    alice.does("shared_thread.add", sits.clone()).await;
    let mut page = alice.socket().await;
    page.follows(1, "system.cards", json!({})).await;
    let mut follows = bob.socket().await;
    follows
        .follows(1, "canvas.changes", json!({ "thread": thread }))
        .await;

    let ops = json!([button("go"), note("n", "The plan is this")]);
    world.draws([(
        "canvas-apply",
        json!({ "beside": true, "base": 0, "ops": ops }),
    )]);
    let says = json!({ "thread": thread, "aside": true, "body": "Show Bob the plan" });
    alice.does("message.send", says).await;
    let card = page.until(1, |it| it["data"]["card"].is_string()).await["data"].clone();
    // She is shown all of it, and nobody else anything.
    assert!(card.to_string().contains("The plan is this"), "{card}");
    let by = json!({ "label": "Asked by", "value": "“Thinker”, your Aqua", "untrusted": false });
    assert!(card["facts"].as_array().unwrap().contains(&by), "{card}");
    assert_eq!(bob.reads(thread).await["revision"], 0);
    let settle =
        json!({ "card": card["card"], "revision": card["revision"], "verdict": "allow_once" });
    alice.does("system.settle", settle).await;
    let drawn = follows.until(1, |_| true).await["data"]["batch"].clone();
    let by = json!({ "person": alice.person, "through": "aqua" });
    assert_eq!((&drawn["revision"], &drawn["by"]), (&json!(1), &by));

    // What is pressed there stands, and nobody's Aqua is told of it.
    assert_eq!(
        bob.presses(thread, "go").await,
        json!({ "revision": 2, "told": false })
    );
    let acts = json!({ "thread": thread, "of": { "acts": "go" } });
    let acts = alice.does("canvas.read", acts).await["acts"].clone();
    assert_eq!(acts["acts"][0]["person"], json!(bob.person));
    follows.until(1, |it| it["seq"] == 2).await;

    // A seat that is given up takes the canvas with it, at once.
    bob.does("shared_thread.remove", sits).await;
    assert_eq!(follows.until(1, |_| true).await["t"], "end");
    let read = json!({ "thread": thread });
    assert_eq!(bob.refused("canvas.read", read).await, "not_found");
    assert_eq!(world.script.lock().unwrap().told.len(), 1);
    drop((alice, bob, page, follows));
    world.closes().await;
}

#[tokio::test]
async fn a_file_is_brought_in_and_its_pieces_come_by_http_alone() {
    let world = World::new().await;
    let [alice, bob] = world.people().await;
    let paired = alice
        .does("shared_thread.pair", json!({ "person": bob.person }))
        .await;
    let thread = &paired["paired"]["thread"];
    let mut picture = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    picture.extend([0, 0, 0, 8, 0, 0, 0, 8, 8, 6, 0, 0, 0, 1, 2, 3, 4]);
    let content = json!({ "base64": b64::encode(&picture) });
    let write = json!({ "path": "data/p.png", "content": content });
    let written = alice.does("file.write", write).await;
    let seen = &written["written"]["revision"];
    let bring = json!({ "bring": { "asset": "p", "file": "data/p.png", "seen": seen } });
    let image =
        json!({ "add": { "node": "i", "is": { "image": { "asset": "p", "says": "It" } } } });
    alice.draws(thread, 0, json!([bring, image])).await;

    let blob = bob.reads(thread).await["assets"][0]["blob"].clone();
    let asset = json!({ "thread": thread, "blob": blob });
    let piece = bob.does("canvas.asset", asset.clone()).await["piece"].clone();
    assert_eq!(
        b64::decode(piece["base64"].as_str().unwrap()).unwrap(),
        picture
    );
    let made = bob.does("thread.create", json!({ "title": "Mine" })).await;
    let elsewhere = json!({ "thread": made["created"]["thread"], "blob": blob });
    assert_eq!(bob.refused("canvas.asset", elsewhere).await, "not_found");
    let mut page = bob.socket().await;
    page.says(&json!({ "t": "call", "id": 1, "op": "canvas.asset", "args": asset, "idem": "k1" }))
        .await;
    let ret = page.until(1, |_| true).await;
    assert_eq!(ret["refusal"]["reason"], "not_offered_here", "{ret}");

    // Whoever is there is seen for as long as their page is open.
    page.follows(2, "canvas.presence", json!({ "thread": thread }))
        .await;
    let you = page.until(2, |_| true).await["data"]["you"].clone();
    let mut hers = alice.socket().await;
    hers.follows(1, "canvas.presence", json!({ "thread": thread }))
        .await;
    let here = hers.until(1, |_| true).await["data"]["here"].clone();
    assert_eq!(
        here,
        json!([{ "person": bob.person, "screen": you, "now": {} }])
    );
    let tell = json!({ "thread": thread, "screen": you, "now": { "picked": ["i", "none"] } });
    assert_eq!(
        alice.refused("canvas.tell", tell.clone()).await,
        "not_found"
    );
    bob.does("canvas.tell", tell).await;
    let moved = hers.until(1, |_| true).await["data"]["here"][0]["now"].clone();
    assert_eq!(moved, json!({ "picked": ["i"] }));
    drop(page);
    assert_eq!(hers.until(1, |_| true).await["data"]["left"], json!([you]));
    drop((alice, bob, hers));
    world.closes().await;
}

/// A revision that touches as much as an item tells comes in one frame that a
/// page takes, and one that touches more has the page read again.
#[tokio::test]
async fn the_longest_change_there_is_comes_in_one_frame() {
    let world = World::new().await;
    let [alice, _] = world.people().await;
    let made = alice
        .does("thread.create", json!({ "title": "Work" }))
        .await;
    let thread = &made["created"]["thread"];
    let mut page = alice.socket().await;
    page.follows(1, "canvas.changes", json!({ "thread": thread }))
        .await;
    // Each letter is two in JSON. The first two calls draw, and the third
    // moves all that is there at once.
    let text = "\"".repeat(4_096);
    let node = |nth: usize| format!("{nth:-<64}");
    let draws = |range: std::ops::Range<usize>| -> Value {
        range.map(|nth| note(&node(nth), &text)).collect()
    };
    let moves = |count: usize| -> Value {
        let rect = json!({ "x": 1, "y": 1, "w": 100, "h": 100 });
        let set = |nth| json!({ "set": { "node": node(nth), "rect": rect } });
        (0..count).map(set).collect()
    };
    let mut told = async |revision: u64| {
        let said = page.until(1, |it| it["seq"] == revision).await;
        (said["data"].clone(), said.to_string().len())
    };
    alice.draws(thread, 0, draws(0..14)).await;
    alice.draws(thread, 1, draws(14..28)).await;
    alice.draws(thread, 2, moves(28)).await;
    let (change, long) = told(3).await;
    assert_eq!(change["batch"]["nodes"].as_array().unwrap().len(), 28);
    assert!(long > 230 * 1024, "{long}");
    alice.draws(thread, 3, draws(28..32)).await;
    alice.draws(thread, 4, moves(32)).await;
    assert_eq!(told(5).await.0, json!({ "reread": true }));
    drop((alice, page));
    world.closes().await;
}

/// What an erased person had goes from every part of the home, and what they
/// put on a canvas of others stays there.
#[tokio::test]
async fn an_athanor_that_is_erased_takes_its_canvases() {
    let name = format!("cyfrd-erased-{}", std::process::id());
    let folder = Folder(std::env::temp_dir().join(name));
    let clock = arca::testkit::clock();
    let domains = crate::opening::DOMAINS;
    let opening = arca::testkit::opening_in(&folder.0, None, domains, &clock).unwrap();
    let world = World::of(opening, Vec::new()).await;
    let [alice, bob] = world.people().await;
    let made = alice
        .does("thread.create", json!({ "title": "Work" }))
        .await;
    let own = &made["created"]["thread"];
    let paired = alice
        .does("shared_thread.pair", json!({ "person": bob.person }))
        .await;
    let shared = &paired["paired"]["thread"];
    for thread in [own, shared] {
        alice.draws(thread, 0, json!([note("n", "x")])).await;
    }
    alice.draws(own, 1, json!([button("go")])).await;
    alice.presses(own, "go").await;
    // Whoever reads the file finds as much of the thread as anybody does.
    let of = own.as_str().unwrap().to_owned();
    let held = async || {
        let count =
            |table: &str| format!("(SELECT count(*) FROM canvas_{table} WHERE thread_id = '{of}')");
        let tables = ["scenes", "nodes", "log", "history", "acts", "answers"].map(count);
        let sql = format!("SELECT {} AS n", tables.join(" + "));
        let rows = arca::testkit::read_by_hand(&folder.0, &sql);
        rows[0][0].1.parse::<usize>().unwrap()
    };
    assert!(held().await > 6);
    purging(&world.home.sanctum, alice.person).await;
    let goes = async {
        while held().await > 0 {
            sleep(Duration::from_millis(5)).await;
        }
    };
    timeout(WITHIN, goes).await.expect("it is erased");
    let read = bob.reads(shared).await;
    assert_eq!(read["nodes"][0]["by"]["person"], json!(alice.person));
    drop((alice, bob));
    world.closes().await;
}
