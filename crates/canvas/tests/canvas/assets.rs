// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//! What a canvas holds a copy of, and who may read a piece of it.

use std::collections::VecDeque;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use arca::DomainSpec;
use arca::testkit::{by_hand, opening_in, read_by_hand};
use canvas::ops::canvas::ModelFacts;
use prima::task::{BoxFuture, Computing, Tasks, Work};
use prima::{Class, ThreadRef};
use sanctum::Caller;
use sanctum::testing::Inline;
use serde_json::{Value as Json, json};
use tokio::time::timeout;

use super::support::*;

const PIECE: usize = 131_072;

/// A picture that is `size` bytes long.
fn long_png(size: usize) -> Vec<u8> {
    let mut bytes = png(64, 64);
    bytes.resize(size, 7);
    bytes
}

fn bring(asset: &str, file: &str, seen: u64) -> Json {
    json!({ "bring": { "asset": asset, "file": file, "seen": seen } })
}

fn image(node: &str, asset: &str) -> Json {
    json!({ "add": { "node": node, "is": { "image": { "asset": asset, "says": "It" } } } })
}

/// Has `caller` bring `bytes` into `thread` as the image `node`, and answers
/// its hash.
async fn brings(
    home: &Home,
    caller: &Caller,
    thread: ThreadRef,
    node: &str,
    bytes: Vec<u8>,
) -> Json {
    let path = format!("data/{node}.png");
    let seen = home.writes(caller, &path, bytes).await;
    home.draws(
        caller,
        thread,
        json!([bring(node, &path, seen.0), image(node, node)]),
    )
    .await;
    let read = home
        .read(
            caller,
            json!({ "thread": thread, "of": { "nodes": [node] } }),
        )
        .await;
    read.is("canvas")["assets"][0]["blob"].clone()
}

async fn piece(
    home: &Home,
    caller: &Caller,
    thread: ThreadRef,
    blob: &Json,
    from: Option<u64>,
) -> Came {
    let mut args = json!({ "thread": thread, "blob": blob });
    if let Some(from) = from {
        args["from"] = json!(from);
    }
    home.asset(caller, args).await
}

#[tokio::test]
async fn the_largest_asset_is_read_a_piece_at_a_time_and_is_what_was_brought() {
    let home = Home::new().await;
    let bytes = long_png(20_000_000);
    let blob = brings(&home, &home.alice, home.shared, "p", bytes.clone()).await;
    let (mut whole, mut from) = (Vec::new(), None);
    loop {
        let piece = piece(&home, &home.bob, home.shared, &blob, from)
            .await
            .is("piece");
        assert_eq!(
            (&piece["media"], &piece["size"]),
            (&json!("png"), &json!(bytes.len()))
        );
        let text = piece["base64"].as_str().unwrap();
        assert!(text.len() <= 174_764);
        whole.extend(prima::b64::decode(text).unwrap());
        from = piece.get("next").map(|it| it.as_u64().unwrap());
        if from.is_none() {
            break;
        }
    }
    assert!(whole == bytes);
    let past = bytes.len().next_multiple_of(PIECE);
    for from in [1, PIECE - 1, bytes.len(), past] {
        assert_eq!(
            piece(&home, &home.bob, home.shared, &blob, Some(from as u64))
                .await
                .refused(),
            "asset_piece_unknown"
        );
    }
}

/// A hash is a name and not a right.
#[tokio::test]
async fn a_blob_is_read_where_a_canvas_holds_it_and_by_who_sits_there() {
    let home = Home::new().await;
    let blob = brings(&home, &home.alice, home.pair, "p", png(8, 8)).await;
    piece(&home, &home.bob, home.pair, &blob, None)
        .await
        .is("piece");
    // Not by its hash in a thread that does not hold it, nor by a stranger.
    assert_eq!(
        piece(&home, &home.bob, home.shared, &blob, None)
            .await
            .refused(),
        "not_found"
    );
    assert_eq!(
        piece(&home, &home.alice, home.own, &blob, None)
            .await
            .refused(),
        "not_found"
    );
    assert_eq!(
        piece(&home, &home.carol, home.pair, &blob, None)
            .await
            .refused(),
        "not_found"
    );
    let turn = home.turn(&home.alice, 1, home.own, Some(home.pair));
    assert_eq!(
        piece(&home, &turn, home.pair, &blob, None).await.refused(),
        "not_offered_here"
    );
    home.unseats(home.pair, &home.bob).await;
    assert_eq!(
        piece(&home, &home.bob, home.pair, &blob, None)
            .await
            .refused(),
        "not_found"
    );
    piece(&home, &home.alice, home.pair, &blob, None)
        .await
        .is("piece");
}

/// It is let go of once no node names it and no undo that is kept could
/// bring it back.
#[tokio::test]
async fn an_asset_is_held_for_as_long_as_it_can_be_shown() {
    let home = Home::new().await;
    let blob = brings(&home, &home.alice, home.own, "p", png(8, 8)).await;
    // Neither a change of the file nor its going is one of the canvas.
    home.writes(&home.alice, "data/p.png", png(9, 9)).await;
    home.draws(&home.alice, home.own, json!([{ "remove": "p" }]))
        .await;
    piece(&home, &home.alice, home.own, &blob, None)
        .await
        .is("piece");
    home.draws(&home.alice, home.own, json!([{ "undo": 2 }]))
        .await;
    assert_eq!(
        home.node(&home.alice, home.own, "p").await["is"]["image"]["asset"],
        "p"
    );
    home.draws(
        &home.alice,
        home.own,
        json!([{ "remove": "p" }, note("n", "x")]),
    )
    .await;
    home.forgets(&home.alice, home.own).await;
    home.draws(&home.alice, home.own, json!([text("n", "y")]))
        .await;
    assert_eq!(
        piece(&home, &home.alice, home.own, &blob, None)
            .await
            .refused(),
        "not_found"
    );
    // Its name is free again, for other bytes.
    let other = brings(&home, &home.alice, home.own, "p", png(7, 7)).await;
    assert_ne!(other, blob);
}

/// What a home finds in a file is what every client is told of it, and what
/// `index.json` says beside the file.
#[tokio::test]
async fn a_model_is_told_by_its_facts_its_parts_and_its_movements() {
    let home = Home::new().await;
    let index: Json = serde_json::from_slice(&fixture("index.json")).unwrap();
    let files = index["files"].as_array().unwrap();
    for file in ["parts.glb", "moving.glb"] {
        let expected = files.iter().find(|it| it["file"] == file).unwrap();
        let name = expected["asset"]["asset"].as_str().unwrap();
        let path = format!("data/{file}");
        let seen = home.writes(&home.alice, &path, fixture(file)).await;
        let (scene, model) = (
            format!("{name}_yard"),
            json!({ "model": { "asset": name } }),
        );
        let ops = json!([
            { "add": { "node": scene, "is": { "scene": {} } } }, bring(name, &path, seen.0),
            { "add": { "node": name, "at": { "inside": scene }, "is": model } },
        ]);
        home.draws(&home.alice, home.own, ops).await;
        let of = json!({ "thread": home.own, "of": { "nodes": [name] } });
        let read = home.read(&home.alice, of).await.is("canvas");
        assert_eq!(read["assets"], json!([expected["asset"]]));
        let parts = json!({ "thread": home.own, "of": { "parts": expected["asset"]["blob"] } });
        let read = home.read(&home.alice, parts).await.is("parts");
        let told = (&read["parts"], &read["plays"]);
        assert_eq!(told, (&expected["parts"], &expected["plays"]));
    }
}

#[tokio::test]
async fn an_existing_models_facts_are_read_after_opening() {
    let folder = Folder::new();
    let clock = arca::testkit::clock();
    // What is asked of the tables now is asked of them as they are now.
    let old_canvas = DomainSpec {
        migrations: &canvas::DOMAIN.migrations[..1],
        statements: &[],
        ..canvas::DOMAIN
    };
    opening_in(&folder.0, None, &[sanctum::DOMAIN, old_canvas], &clock)
        .unwrap()
        .lease
        .release()
        .await
        .unwrap();

    by_hand(
        &folder.0,
        r#"INSERT INTO canvas_assets (scope_id, thread_id, asset, digest, holder, media, size,
                texture_bytes, model, person_id, source_scopes, at, names)
            VALUES ('owner', 'thread', 'plate', 'digest', 'holder', 'glb', 688, 0,
                '{"facts":{"triangles":2,"vertices":4,"geometry_bytes":108,"max_texture_edge":0,
                    "nodes":1,"parts":1,"plays":0,"joints":0,"morphs":0,"surfaces":false,
                    "low":{"x":0,"y":0,"z":0},"high":{"x":1000000,"y":1000000,"z":0}},"parts":[1]}',
                'person', '[]', 0, '{}');"#,
    );

    let opened = opening_in(&folder.0, None, &[sanctum::DOMAIN, canvas::DOMAIN], &clock).unwrap();
    let rows = read_by_hand(
        &folder.0,
        "SELECT model FROM canvas_assets WHERE asset = 'plate'",
    );
    let model: Json = serde_json::from_str(&rows[0][0].1).unwrap();
    let facts: ModelFacts = serde_json::from_value(model["facts"].clone()).unwrap();
    assert_eq!(
        (facts.drawn, facts.vertices, facts.geometry_bytes),
        (4, 4, 108)
    );
    assert_eq!(model["parts"], json!([1]));
    assert_eq!(facts.high.x, 1_000_000);
    opened.lease.release().await.unwrap();
}

/// The model `glb` with a movement of each of these names, which all move as
/// its first does.
fn moving_as(glb: &[u8], names: &[String]) -> Vec<u8> {
    described(glb, |file| {
        let first = file["animations"][0].clone();
        let moves = names.iter().map(|name| {
            let mut moves = first.clone();
            moves["name"] = json!(name);
            moves
        });
        file["animations"] = moves.collect();
    })
}

/// Every page of what the model `blob` is made of: how many there are, its
/// movements and its parts.
async fn made_of(home: &Home, caller: &Caller, blob: &Json, most: usize) -> (usize, Json, Json) {
    let (mut pages, mut plays, mut parts) = (0, Vec::new(), Vec::new());
    let mut args = json!({ "thread": home.own, "of": { "parts": blob } });
    loop {
        let page = home.read(caller, args.clone()).await;
        let bytes = page.0.as_ref().unwrap().to_string().len();
        assert!(bytes <= most, "{bytes}");
        let page = page.is("parts");
        pages += 1;
        plays.extend(page["plays"].as_array().unwrap().iter().cloned());
        parts.extend(page["parts"].as_array().unwrap().iter().cloned());
        let Some(next) = page.get("next") else {
            return (pages, json!(plays), json!(parts));
        };
        args["after"] = next.clone();
    }
}

/// Whoever reads what a model is made of is told every movement it has, in
/// whatever writing its names are, as well as every part.
#[tokio::test]
async fn no_movement_of_a_model_is_left_untold() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    // What fits an answer to a turn comes in one, and what does not in two.
    for (nth, (letter, times, pages)) in [("動", 94, 1), ("𝒳", 125, 2)].into_iter().enumerate()
    {
        let names = (0..64).map(|nth| format!("{nth:02} {}", letter.repeat(times)));
        let names: Vec<String> = names.collect();
        let (asset, scene) = (format!("moves{nth}"), format!("yard{nth}"));
        let path = format!("data/{asset}.glb");
        let glb = moving_as(&fixture("moving.glb"), &names);
        let seen = home.writes(&home.alice, &path, glb).await;
        let model = json!({ "model": { "asset": asset } });
        let ops = json!([
            { "add": { "node": scene, "is": { "scene": {} } } }, bring(&asset, &path, seen.0),
            { "add": { "node": asset, "at": { "inside": scene }, "is": model } },
        ]);
        home.draws(&home.alice, home.own, ops).await;
        let of = json!({ "thread": home.own, "of": { "nodes": [asset] } });
        let blob = home.read(&home.alice, of).await.is("canvas")["assets"][0]["blob"].clone();
        let parts = json!([{ "node_index": 0, "part_name": "plate" }]);
        let told = made_of(&home, &turn, &blob, 31 * 1024).await;
        assert_eq!(told, (pages, json!(names), parts.clone()));
        let told = made_of(&home, &home.alice, &blob, 240 * 1024).await;
        assert_eq!(told, (1, json!(names), parts));
    }
}

/// What a file calls its parts may be longer than all the rest of a canvas,
/// so nothing reads it that does not ask for it. Here nobody could: what is
/// kept of the names is no text.
#[tokio::test]
async fn a_canvas_is_read_drawn_on_and_followed_without_the_names_of_its_models() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    for (path, count) in [("data/one.glb", 3), ("data/two.glb", 2)] {
        let glb = parts_named((0..count).map(|nth| format!("part {nth}")));
        home.writes(&home.alice, path, glb).await;
    }
    let ops = json!([
        { "add": { "node": "yard", "is": { "scene": {} } } },
        { "add": { "node": "b", "is": { "button": { "label": "Go" } } } },
        bring("one", "data/one.glb", 1),
        bring("two", "data/two.glb", 1),
        { "add": { "node": "m", "at": { "inside": "yard" },
            "is": { "model": { "asset": "one", "parts": [{ "node_index": 1, "hidden": true }] } } } },
    ]);
    home.draws(&home.alice, home.own, ops).await;
    let node = home.node(&home.alice, home.own, "b").await;
    let read = home.read(&home.alice, json!({ "thread": home.own })).await;
    let blob = read.is("canvas")["assets"][0]["blob"].clone();
    let parts = json!({ "thread": home.own, "of": { "parts": blob } });
    let told = home.read(&home.alice, parts.clone()).await.is("parts");
    assert_eq!(
        told["parts"][1],
        json!({ "node_index": 1, "part_name": "part 1" })
    );

    let broken = "UPDATE canvas_assets SET names = CAST(x'ff' AS TEXT) WHERE names IS NOT NULL";
    arca::testkit::by_hand(&folder.0, broken);
    let mut follows = home.changes(&home.alice, home.own, None).await.unwrap();
    let away = json!({ "node_index": 2, "hidden": true });
    let more = json!([
        note("n", "x"),
        { "set": { "node": "m", "to": { "model": { "parts": [away] } } } },
        { "add": { "node": "p", "at": { "inside": "yard" },
            "is": { "annotation": { "about": { "node": "m", "node_index": 0 }, "text": "This" } } } },
    ]);
    let at = home.draws(&home.alice, home.own, more).await;
    assert_eq!(follows.next().await.unwrap().seq.0, at);
    let press =
        json!({ "thread": home.own, "node": "b", "seen": node["face"], "did": { "pressed": {} } });
    home.acts(&home.alice, raw(&press)).await.is("acted");
    home.draws(&home.alice, home.own, json!([{ "undo": at }]))
        .await;
    for of in [json!({ "outline": {} }), json!({ "nodes": ["m"] })] {
        let read = home
            .read(&home.alice, json!({ "thread": home.own, "of": of }))
            .await;
        assert!(read.0.is_ok(), "{read:?}");
    }
    // Whoever goes by a name is not told that there is none.
    let is_told = |came: Came| assert_eq!(came.0.unwrap_err().class, Class::Internal);
    is_told(home.read(&home.alice, parts).await);
    let base = home.revision(&home.alice, home.own).await;
    let swap = json!([{ "set": { "node": "m", "to": { "model": { "asset": "two" } } } }]);
    is_told(home.apply(&home.alice, batch(home.own, base, swap)).await);
    assert_eq!(home.revision(&home.alice, home.own).await, base);
}

/// One file that a batch brings in twice is brought in once, and is there to
/// be read and to be let go of as any is.
#[tokio::test]
async fn a_file_that_is_brought_twice_at_once_is_one() {
    let home = Home::new().await;
    for path in ["data/p.png", "data/copy.png"] {
        home.writes(&home.alice, path, png(8, 8)).await;
    }
    let ops = json!([
        bring("p", "data/p.png", 1),
        bring("p", "data/p.png", 1),
        bring("p", "data/copy.png", 1),
        image("i", "p"),
        bring("other", "data/p.png", 1),
        image("j", "other"),
    ]);
    home.draws(&home.alice, home.own, ops).await;
    let read = home.read(&home.alice, json!({ "thread": home.own })).await;
    let assets = read.is("canvas")["assets"].clone();
    assert_eq!(
        (&assets[0]["asset"], &assets[1]["asset"]),
        (&json!("p"), &json!("other"))
    );
    assert_eq!(assets.as_array().unwrap().len(), 2);
    let blob = &assets[0]["blob"];
    let whole = piece(&home, &home.alice, home.own, blob, None)
        .await
        .is("piece");
    let bytes = prima::b64::decode(whole["base64"].as_str().unwrap()).unwrap();
    assert_eq!(bytes, png(8, 8));
    // Brought once more, it is there already.
    let again = json!([bring("p", "data/p.png", 1), bring("p", "data/copy.png", 1)]);
    home.draws(&home.alice, home.own, again).await;
    let gone = json!([{ "remove": "i" }, { "remove": "j" }]);
    home.draws(&home.alice, home.own, gone).await;
    home.forgets(&home.alice, home.own).await;
    home.draws(&home.alice, home.own, json!([note("n", "x")]))
        .await;
    let gone = piece(&home, &home.alice, home.own, blob, None).await;
    assert_eq!(gone.refused(), "not_found");
}

#[tokio::test]
async fn what_is_no_asset_and_what_changed_meanwhile_is_not_brought() {
    let home = Home::new().await;
    let seen = home
        .writes(&home.alice, "data/x.glb", b"<html>".to_vec())
        .await;
    let ops =
        |file: &str, seen: u64| batch(home.own, 0, json!([bring("x", file, seen), note("n", "x")]));
    assert_eq!(
        home.apply(&home.alice, ops("data/x.glb", seen.0))
            .await
            .refused(),
        "asset_unknown"
    );
    assert_eq!(
        home.apply(&home.alice, ops("data/x.glb", 9))
            .await
            .refused(),
        "file_changed"
    );
    assert_eq!(
        home.apply(&home.alice, ops("data/none.png", 1))
            .await
            .refused(),
        "not_found"
    );
    // Another person's file is not there for her.
    home.writes(&home.bob, "data/his.png", png(8, 8)).await;
    assert_eq!(
        home.apply(&home.alice, ops("data/his.png", 1))
            .await
            .refused(),
        "not_found"
    );
    // It is written again between its copy and the commit.
    let seen = home.writes(&home.alice, "data/p.png", png(8, 8)).await;
    let anew = home.writes(&home.alice, "data/anew.png", png(9, 9)).await;
    let own = home.athanor(&home.alice);
    home.files
        .is_written_anew(own, "data/p.png", "data/anew.png");
    assert_eq!(anew, seen);
    assert_eq!(
        home.apply(&home.alice, ops("data/p.png", seen.0))
            .await
            .refused(),
        "file_changed"
    );
    assert_eq!(home.revision(&home.alice, home.own).await, 0);
    let large = vec![0; 20_000_001];
    let over = home.writes(&home.alice, "data/large.png", large).await;
    assert_eq!(
        home.apply(&home.alice, ops("data/large.png", over.0))
            .await
            .refused(),
        "asset_too_large"
    );
    home.apply(&home.alice, ops("data/p.png", seen.0))
        .await
        .is("applied");
    assert_eq!(home.revision(&home.alice, home.own).await, 1);
}

/// Whatever is to be computed, held until a test does it.
#[derive(Default)]
struct Held(Inline, Mutex<VecDeque<Computing>>);

impl Tasks for Held {
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>) {
        self.0.effect(name, work);
    }

    fn computes(&self, name: &'static str, work: Computing) {
        assert!(["canvas.inspects", "canvas.fills"].contains(&name));
        self.1.lock().unwrap().push_back(work);
    }

    fn run(&self, name: &'static str, work: Work) {
        self.0.run(name, work);
    }
}

impl Held {
    fn count(&self) -> usize {
        self.1.lock().unwrap().len()
    }

    /// Does the one that has waited longest.
    fn next(&self) {
        let work = self.1.lock().unwrap().pop_front();
        work.unwrap()();
    }
}

/// What a call comes to, once somebody waits for it.
type Asked<'h> = Pin<Box<dyn Future<Output = Came> + 'h>>;

fn asks<'h>(home: &'h Home, caller: &'h Caller, args: Json) -> Asked<'h> {
    Box::pin(home.apply(caller, args))
}

/// Has `one` go on until `count` are held, which it does not end before.
async fn comes_to(held: &Held, count: usize, one: &mut Asked<'_>) {
    let comes = async {
        while held.count() != count {
            assert!(timeout(Duration::from_millis(5), &mut *one).await.is_err());
        }
    };
    let came = timeout(Duration::from_secs(10), comes).await;
    came.unwrap_or_else(|_| panic!("{} are held, and not {count}", held.count()));
}

/// Has `one` go on for a moment, which holds no more than there are.
async fn waits(held: &Held, one: &mut Asked<'_>) {
    let count = held.count();
    assert!(timeout(Duration::from_millis(50), one).await.is_err());
    assert_eq!(held.count(), count);
}

/// Looking into a file takes a processor for long, so it is done where nobody
/// else waits. Two are done at once and one of them for one person, and one
/// whose asker is gone is one of them until it is done.
#[tokio::test]
async fn a_file_is_looked_into_beside_everything_else() {
    let held = Arc::new(Held::default());
    let home = Home::started_by(held.clone()).await;
    for caller in [&home.alice, &home.bob, &home.carol] {
        home.writes(caller, "data/p.png", png(8, 8)).await;
    }
    let ops = |thread, node: &str| {
        let ops = json!([bring(node, "data/p.png", 1), image(node, node)]);
        batch(thread, 0, ops)
    };
    let mut gone = asks(&home, &home.alice, ops(home.own, "a"));
    let mut hers = asks(&home, &home.alice, ops(home.own, "b"));
    comes_to(&held, 1, &mut gone).await;
    // Whatever else is hers waits for that, and nobody else does.
    waits(&held, &mut hers).await;
    let mut his = asks(&home, &home.bob, ops(home.shared, "c"));
    comes_to(&held, 2, &mut his).await;
    let mut third = asks(&home, &home.carol, ops(home.shared, "d"));
    waits(&held, &mut third).await;
    assert_eq!(home.revision(&home.alice, home.own).await, 0);
    drop(gone);
    waits(&held, &mut hers).await;
    // The place that is given back is for who has waited longest for it.
    held.next();
    waits(&held, &mut hers).await;
    comes_to(&held, 2, &mut third).await;
    held.next();
    his.await.is("applied");
    comes_to(&held, 2, &mut hers).await;
    held.next();
    third.await.is("applied");
    held.next();
    hers.await.is("applied");
    assert_eq!(home.revision(&home.alice, home.own).await, 1);
}

/// A file that a batch says over and over is read and looked into once, and
/// each name it comes in under is an asset of its own.
#[tokio::test]
async fn a_file_of_many_names_is_looked_into_once() {
    let held = Arc::new(Held::default());
    let home = Home::started_by(held.clone()).await;
    for path in ["data/p.png", "data/copy.png"] {
        home.writes(&home.alice, path, png(8, 8)).await;
    }
    let ops = json!([
        bring("a", "data/p.png", 1),
        bring("a", "data/p.png", 1),
        bring("b", "data/p.png", 1),
        bring("c", "data/copy.png", 1),
        image("a", "a"),
        image("b", "b"),
        image("c", "c"),
    ]);
    let mut asked = asks(&home, &home.alice, batch(home.own, 0, ops));
    comes_to(&held, 1, &mut asked).await;
    held.next();
    let came = timeout(Duration::from_secs(10), asked).await;
    came.expect("nothing else is looked into").is("applied");
    // What one of them is let go of is there for the others.
    let gone = json!([{ "remove": "a" }, { "remove": "b" }]);
    home.draws(&home.alice, home.own, gone).await;
    home.forgets(&home.alice, home.own).await;
    home.draws(&home.alice, home.own, json!([note("n", "x")]))
        .await;
    let read = home.read(&home.alice, json!({ "thread": home.own })).await;
    let assets = read.is("canvas")["assets"].clone();
    assert_eq!(assets.as_array().unwrap().len(), 1);
    piece(&home, &home.alice, home.own, &assets[0]["blob"], None)
        .await
        .is("piece");
}

/// How large they are is known before any is read, so whatever is more than a
/// canvas holds costs nobody the reading of it.
#[tokio::test]
async fn files_that_are_too_much_together_are_refused_before_one_is_read() {
    let held = Arc::new(Held::default());
    let home = Home::started_by(held.clone()).await;
    home.writes(&home.alice, "data/p.png", long_png(20_000_000))
        .await;
    let brings = |count: usize| {
        let bring = |nth: usize| bring(&format!("p{nth}"), "data/p.png", 1);
        let ops = (0..count).map(bring).collect();
        asks(&home, &home.alice, batch(home.own, 0, ops))
    };
    let came = timeout(Duration::from_secs(10), brings(11)).await;
    let came = came.expect("nothing is looked into");
    assert_eq!(came.refused(), "assets_too_large");
    assert_eq!(held.count(), 0);
    comes_to(&held, 1, &mut brings(10)).await;
}

/// What the fills of a batch leave standing is worked out there too, and a
/// batch of none has nothing worked out.
#[tokio::test]
async fn blocks_are_worked_out_beside_everything_else() {
    let held = Arc::new(Held::default());
    let home = Home::started_by(held.clone()).await;
    let yard = json!({ "add": { "node": "yard", "is": { "scene": {} } } });
    home.draws(&home.alice, home.own, json!([yard])).await;
    let at = |at: u64| json!({ "x": at, "y": at, "z": at });
    let fill = json!({ "from": at(0), "to": at(1), "block": "a" });
    let is = json!({ "edge": 1_000, "blocks": [{ "key": "a" }], "fills": [fill] });
    let shape =
        json!({ "add": { "node": "v", "at": { "inside": "yard" }, "is": { "voxels": is } } });
    let args = batch(home.own, 1, json!([shape]));
    let mut asked = asks(&home, &home.alice, args);
    comes_to(&held, 1, &mut asked).await;
    held.next();
    asked.await.is("applied");
}
