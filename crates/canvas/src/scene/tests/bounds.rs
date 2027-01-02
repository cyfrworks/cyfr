// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every bound, at it and one past it.

use serde_json::json;

use super::*;
use crate::changes::change;
use crate::ops::canvas::Change;
use crate::scene::doc::{Bag, Mark};
use crate::scene::undo;
use crate::tables::LogRow;

fn group(node: &str) -> Json {
    json!({ "add": { "node": node, "is": { "group": {} } } })
}

/// Batches of as many operations as one holds.
fn draws(board: &mut Board, ops: Vec<Json>) {
    for ops in ops.chunks(256) {
        assert_eq!(board.hand(json!(ops)).applied(), []);
    }
}

fn solid(node: &str, scene: &str, form: &str, again: Option<[u64; 3]>) -> Json {
    let mut op = cube(node, scene);
    op["add"]["is"]["solid"]["form"] = json!(form);
    if let Some([x, y, z]) = again {
        op["add"]["is"]["solid"]["again"] =
            json!({ "x": x, "y": y, "z": z, "step": { "x": 1, "y": 1, "z": 1 } });
    }
    op
}

#[test]
fn a_container_and_the_board_hold_so_many_and_so_deep() {
    let mut board = Board::default();
    draws(
        &mut board,
        (0..500).map(|nth| note(&format!("n{nth}"))).collect(),
    );
    assert_eq!(
        board.hand(json!([note("more")])).refused(),
        "too_many_inside"
    );
    let mut board = Board::default();
    let deep: Vec<Json> = (0..9)
        .map(|nth| {
            if nth == 0 {
                group("g0")
            } else {
                inside(&format!("g{}", nth - 1), group(&format!("g{nth}")))
            }
        })
        .collect();
    draws(&mut board, deep);
    assert_eq!(
        board.hand(json!([inside("g8", note("n"))])).refused(),
        "too_deep"
    );
    // Nor is anything put there from elsewhere.
    board
        .hand(json!([group("h"), inside("h", note("n"))]))
        .applied();
    let into = json!([{ "place": { "node": "h", "at": { "inside": "g7" } } }]);
    assert_eq!(board.hand(into).refused(), "too_deep");
}

#[test]
fn a_canvas_holds_so_many_nodes_and_so_many_bytes() {
    let mut board = Board::default();
    draws(
        &mut board,
        (0..10).map(|nth| group(&format!("g{nth}"))).collect(),
    );
    let notes = (0..4_990).map(|nth| inside(&format!("g{}", nth % 10), note(&format!("n{nth}"))));
    draws(&mut board, notes.collect());
    assert_eq!(board.doc.len(), 5_000);
    assert_eq!(
        board.hand(json!([inside("g0", note("more"))])).refused(),
        "too_many_nodes"
    );
    let mut board = Board::default();
    let text = "a".repeat(16_000);
    let page = |nth: usize| json!({ "add": { "node": format!("m{nth}"), "is": { "markdown": { "text": text } } } });
    for from in (0..256).step_by(8) {
        board
            .hand(Json::from_iter((from..from + 8).map(page)))
            .applied();
    }
    let more = Json::from_iter((256..264).map(page));
    assert_eq!(board.hand(more).refused(), "canvas_too_large");
}

#[test]
fn a_scene_holds_what_a_desk_draws() {
    let mut board = Board::default();
    board
        .hand(Json::from_iter((0..8).map(|nth| scene(&format!("s{nth}")))))
        .applied();
    assert_eq!(
        board.hand(json!([scene("s8")])).refused(),
        "too_many_scenes"
    );
    let light = |nth: usize| {
        inside(
            "s0",
            json!({ "add": { "node": format!("l{nth}"), "is": { "light": { "form": "sun" } } } }),
        )
    };
    board.hand(Json::from_iter((0..8).map(light))).applied();
    assert_eq!(
        board.hand(json!([light(8)])).refused(),
        "scene_too_many_lights"
    );
    let many = |node: &str, by: [u64; 3]| solid(node, "s1", "cuboid", Some(by));
    assert_eq!(
        board.hand(json!([many("c", [10_000, 2, 1])])).refused(),
        "too_many_copies"
    );
    for nth in 0..5 {
        board
            .hand(json!([many(&format!("c{nth}"), [100, 100, 1])]))
            .applied();
    }
    assert_eq!(
        board.hand(json!([many("c5", [1, 1, 1])])).refused(),
        "scene_too_many_copies"
    );
    board
        .hand(json!([solid("t0", "s2", "torus", Some([976, 1, 1]))]))
        .applied();
    assert_eq!(
        board
            .hand(json!([solid("t1", "s2", "torus", None)]))
            .refused(),
        "scene_too_much_geometry"
    );
    let blocks = |to: u64| {
        inside(
            "s3",
            json!({ "add": { "node": "v", "is": { "voxels": { "edge": 1, "blocks": [{ "key": "a" }],
        "fills": [{ "from": { "x": 0, "y": 0, "z": 0 }, "to": { "x": 255, "y": to, "z": 7 }, "block": "a" }] } } } }),
        )
    };
    assert_eq!(
        board.hand(json!([blocks(128)])).refused(),
        "voxels_too_many_blocks"
    );
    board.hand(json!([blocks(127)])).applied();
    assert_eq!(
        board.doc.get(&id("v")).unwrap().weight.memory,
        1_152 + 262_144 * 64
    );
}

#[test]
fn a_canvas_holds_so_many_assets_and_each_picture_of_a_scene_once() {
    let mut board = Board::default();
    let bring = |nth: usize| json!({ "bring": { "asset": format!("a{nth}"), "file": format!("data/{nth}.png"), "seen": 1 } });
    for nth in 0..70 {
        board.has_picture(&format!("data/{nth}.png"), 4_096, 4_095);
    }
    let shown = |node: &str, asset: usize| {
        let mut op = cube(node, "s");
        op["add"]["is"]["solid"]["material"] = json!({ "texture": format!("a{asset}") });
        op
    };
    // 4,096 by 4,095 is 85.3 MiB once decoded, so three of them just fit a
    // scene.
    board
        .hand(json!([
            scene("s"),
            bring(0),
            bring(1),
            bring(2),
            shown("q0", 0),
            shown("q1", 1),
            shown("q2", 2),
            shown("q3", 2)
        ]))
        .applied();
    assert_eq!(
        board.hand(json!([bring(3), shown("q4", 3)])).refused(),
        "scene_textures_too_large"
    );
    let image = |nth: usize| json!({ "add": { "node": format!("i{nth}"), "is": { "image": { "asset": format!("a{nth}"), "says": "It" } } } });
    draws(
        &mut board,
        (3..64).flat_map(|nth| [bring(nth), image(nth)]).collect(),
    );
    assert_eq!(board.hand(json!([bring(64)])).refused(), "too_many_assets");
    for file in board.files.values_mut() {
        file.size = 20_000_000;
    }
    let mut board = Board {
        files: board.files,
        ..Board::default()
    };
    draws(
        &mut board,
        (0..10).flat_map(|nth| [bring(nth), image(nth)]).collect(),
    );
    assert_eq!(board.hand(json!([bring(10)])).refused(), "assets_too_large");
}

/// A scene of two large pictures, one of them on two solids, beside a note.
fn pictured() -> Board {
    let mut board = Board::default();
    for name in ["brick", "oak"] {
        board.has_picture(&format!("data/{name}.png"), 4_096, 4_096);
    }
    let bring = |name: &str| json!({ "bring": { "asset": name, "file": format!("data/{name}.png"), "seen": 1 } });
    let first = json!([
        scene("yard"),
        bring("brick"),
        bring("oak"),
        shown("one", "brick"),
        shown("two", "oak"),
        shown("three", "oak"),
        shown("four", "brick"),
        note("n")
    ]);
    board.hand(first).applied();
    board
}

fn shown(node: &str, asset: &str) -> Json {
    let mut op = cube(node, "yard");
    op["add"]["is"]["solid"]["material"] = json!({ "texture": asset });
    op
}

/// How a scene's pictures are read takes asking every node of it, and nobody
/// waits for that who writes beside it.
#[test]
fn a_scene_is_asked_nothing_by_what_is_written_beside_it() {
    let mut board = pictured();
    let asked = |board: &Board, ops: Json| {
        let Ok(Outcome::Done(done)) = board.tries(By::hand(person(1)), board.revision(), &ops)
        else {
            panic!("{ops}")
        };
        let solids = ["one", "two", "three", "four"];
        let read = solids.map(|node| done.doc.get(&id(node)).unwrap().bag.is_read());
        read.into_iter().filter(|it| *it).count()
    };
    board.stored(|_, props| props);
    assert_eq!(asked(&board, json!([text("n", "word")])), 0);
    assert_eq!(asked(&board, json!([note("m"), { "remove": "n" }])), 0);
    // One more in it, and all of them are.
    assert_eq!(asked(&board, json!([shown("five", "oak")])), 4);
}

/// A scene that holds more than one may, since a home once counted less, keeps
/// nobody from the rest of the canvas. Nothing is done to what stays in it, and
/// it may be emptied bit by bit.
#[test]
fn a_scene_past_its_bound_holds_up_nothing_but_itself() {
    let mut board = pictured();
    board.stored(|node, props| {
        if ["three", "four"].contains(&node.as_str()) {
            return props.replace(r#"{"texture":"#, r#"{"blocky":true,"texture":"#);
        }
        props
    });
    for ops in [
        json!([text("n", "word")]),
        json!([note("m")]),
        json!([{ "remove": "m" }]),
        json!([{ "set": { "node": "yard", "name": "Yard", "rect": { "x": 9, "y": 9, "w": 640, "h": 400 } } }]),
        json!([
            scene("hall"),
            inside(
                "hall",
                json!({ "add": { "node": "g", "is": { "group": {} } } })
            )
        ]),
    ] {
        board.hand(ops).applied();
    }
    let named = json!([{ "set": { "node": "one", "name": "One" } }]);
    for ops in [named.clone(), json!([shown("five", "oak")])] {
        assert_eq!(board.hand(ops).refused(), "scene_textures_too_large");
    }
    // Three times a picture is a little too much still.
    board.hand(json!([{ "remove": "three" }])).applied();
    assert_eq!(
        board.hand(named.clone()).refused(),
        "scene_textures_too_large"
    );
    board.hand(json!([{ "remove": "four" }])).applied();
    board.hand(named).applied();
    // What was taken out does not come back to where it is too much.
    let at = board.revision() - 1;
    assert_eq!(
        board.hand(json!([{ "undo": at }])).refused(),
        "scene_textures_too_large"
    );
}

#[test]
fn a_node_is_never_more_than_one_answer_holds() {
    let mut board = Board::default();
    let rows = |count: usize, long: usize| {
        let rows =
            (0..count).map(|nth| json!({ "key": format!("r{nth}"), "cells": ["a".repeat(long)] }));
        json!({ "add": { "node": "t", "is": { "table": { "columns": [{ "key": "c" }], "rows": rows.collect::<Vec<_>>() } } } })
    };
    board.hand(json!([rows(100, 200)])).applied();
    let more = |from: usize| {
        let rows = (from..from + 10)
            .map(|nth| json!({ "key": format!("m{nth}"), "cells": ["a".repeat(200)] }));
        json!([{ "set": { "node": "t", "to": { "table": { "rows": rows.collect::<Vec<_>>() } } } }])
    };
    assert_eq!(board.hand(more(0)).refused(), "node_too_large");
    let told = serde_json::to_string(&board.view("t")).unwrap().len();
    assert!(told < 24 * 1024 && told > 20 * 1024, "{told}");
    // So many entries, however short each is.
    let mut board = Board::default();
    board.hand(json!([rows(195, 1)])).applied();
    assert_eq!(board.hand(more(0)).refused(), "too_many_entries");
}

/// A canvas of `count` notes of `text`, and what `extra` draws besides.
fn full(count: usize, text: &str, extra: Vec<Json>) -> Board {
    let mut board = Board::default();
    for (nth, path) in (0..64).map(|nth| (nth, format!("data/{nth}.png"))) {
        board.has_picture(&path, 4_096 - nth, 4_096);
    }
    let long = |nth: usize| format!("{nth:-<64}");
    for nth in 0..count {
        let note = json!({ "add": { "node": long(nth), "is": { "note": { "text": text } } } });
        board.hand(json!([note])).applied();
    }
    if !extra.is_empty() {
        board.hand(json!(extra)).applied();
    }
    board
}

/// The item that says how all of `board` stands, and how long that is.
fn item(board: &Board, gone: usize) -> (Change, usize) {
    let mut doc = board.doc.clone();
    // As many are gone as there may be, by names as long as names are.
    let went = (0..gone).map(|nth| id(&format!("{nth:_<64}")));
    let went: Vec<_> = went.collect();
    let by = By::aqua(person(1));
    doc.gone = went
        .iter()
        .map(|it| (it.clone(), Gone { at: 1, by }))
        .collect();
    let there = doc.nodes().map(|node| node.id.clone());
    let row = LogRow {
        revision: (1 << 53) - 1,
        by,
        nodes: Some(there.chain(went).collect()),
        at: (1 << 53) - 1,
    };
    let item = change(&doc, &row, &mut BTreeMap::new()).unwrap();
    let long = view::bytes(&item);
    (item, long)
}

/// Whatever a canvas holds, and in whatever letters, an item of its changes is
/// at most 240 KiB as it is written, and what would be more has its reader
/// read again. Each letter is one that JSON writes in more bytes than it is,
/// or that is several, and each canvas is filled to the last byte an item
/// holds, and then by one letter more.
#[test]
fn no_change_is_longer_than_a_frame_holds() {
    const ITEM: usize = 240 * 1024;
    let frame = prima::testkit::contracts_json("vectors/sync_wire.json");
    let frame = frame["limits"]["frame_bytes"].as_u64().unwrap() as usize;
    // What a frame says around an item, with every number at its longest.
    let most = u64::MAX;
    let around = json!({ "t": "ev", "id": most, "seq": most, "data": {} });
    assert!(ITEM + around.to_string().len() <= frame);

    let picture = |nth: usize| {
        let (asset, file) = (
            format!("{nth:.<64}").replace('.', "p"),
            format!("data/{nth}.png"),
        );
        let image = json!({ "image": { "asset": asset, "says": "\"".repeat(200) } });
        [
            json!({ "bring": { "asset": asset, "file": file, "seen": 1 } }),
            json!({ "add": { "node": format!("i{nth}"), "is": image } }),
        ]
    };
    let pictures: Vec<Json> = (0..64).flat_map(picture).collect();
    for (letter, gone, extra) in [
        ("\"", 0, Vec::new()),
        ("\\", 100, Vec::new()),
        ("\n", 0, pictures),
        ("動", 430, Vec::new()),
        ("𝒳", 0, Vec::new()),
    ] {
        let text = letter.repeat(4_096);
        let one = item(&full(1, &text, Vec::new()), 0).1;
        let rest = item(&full(0, &text, extra.clone()), gone).1;
        // As many as there is room for, and then what is left letter by
        // letter.
        let count = (ITEM - rest) / one;
        let board = full(count, &text, extra);
        let (_, long) = item(&board, gone);
        assert!(long < ITEM, "{letter:?}: {long}");
        let note = full(1, &text, Vec::new());
        let note = note.doc.nodes().next().unwrap().clone();
        let filled = |more: usize| {
            let (mut filled, mut one) = (board.clone(), note.clone());
            one.id = id("filler");
            let mark = *one.mark("text").unwrap();
            one.writes("text", Some("x".repeat(more).into()), mark, None);
            filled.doc.put(one);
            item(&filled, gone)
        };
        // The most that is still told as it is, and a letter more.
        let (mut within, mut past) = (0, ITEM - long);
        while past - within > 1 {
            let more = usize::midpoint(within, past);
            match filled(more).0 {
                Change::Batch(_) => within = more,
                Change::Reread(_) => past = more,
            }
        }
        let (most, over) = (filled(within), filled(past));
        assert!(matches!(over.0, Change::Reread(true)), "{letter:?}");
        // It is as long as it may be, but for what is counted around it.
        assert!(
            (ITEM - 512..=ITEM).contains(&most.1),
            "{letter:?}: {}",
            most.1
        );
    }
}

/// Whatever follows from an operation counts with it, so that no batch keeps
/// whoever else writes waiting for longer than a full canvas takes.
#[test]
fn a_batch_changes_no_more_than_the_home_waits_for() {
    let mut board = Board::default();
    let rows: Vec<Json> = (0..200)
        .map(|nth| json!({ "key": format!("r{nth}"), "cells": [] }))
        .collect();
    for nth in 0..101 {
        let table = json!({ "columns": [{ "key": "c" }], "rows": rows });
        board
            .hand(json!([{ "add": { "node": format!("t{nth}"), "is": { "table": table } } }]))
            .applied();
    }
    let without = |count: usize| -> Json {
        let each = (0..count).map(|nth| format!("t{nth}"));
        each.map(|node| json!({ "set": { "node": node, "without": ["rows"] } }))
            .collect()
    };
    assert_eq!(board.hand(without(101)).refused(), "batch_does_too_much");
    // Whatever it adds is one more.
    let mut adds = without(100);
    adds.as_array_mut().unwrap().push(note("one_more"));
    assert_eq!(board.hand(adds).refused(), "batch_does_too_much");
    board.hand(without(100)).applied();
    // Whatever was done is undone.
    assert_eq!(board.hand(json!([{ "undo": 102 }])).applied(), []);
}

/// How many marks `node` has of what is not there.
fn remembers(board: &Board, node: &str) -> usize {
    let held = board.doc.get(&id(node)).unwrap().bag.held();
    held.gone().count()
}

fn table(node: &str, keys: &str, count: usize) -> Json {
    let rows: Vec<Json> = (0..count)
        .map(|nth| json!({ "key": format!("{keys}{nth}"), "cells": [] }))
        .collect();
    json!({ "add": { "node": node, "is": { "table": { "columns": [{ "key": "c" }], "rows": rows } } } })
}

#[test]
fn what_was_never_there_leaves_no_mark_when_it_is_taken_out() {
    let mut board = Board::default();
    board.hand(json!([table("t", "r", 2)])).applied();
    let before = board.doc.get(&id("t")).unwrap().weight;
    let keys: Vec<String> = (0..32).map(|nth| format!("rows.none{nth}")).collect();
    let without = |what: Json| json!([{ "set": { "node": "t", "without": what } }]);
    board.hand(without(json!(keys))).applied();
    board
        .hand(without(json!(["sort_by", "name", "rect"])))
        .applied();
    assert_eq!(remembers(&board, "t"), 0);
    assert_eq!(board.doc.get(&id("t")).unwrap().weight, before);
    // What was there does, and goes on doing so when it is taken out again.
    board.hand(without(json!(["rows.r0"]))).applied();
    let at = board.revision();
    board.hand(without(json!(["rows.r0"]))).applied();
    let mark = *board.doc.get(&id("t")).unwrap().mark("rows.r0").unwrap();
    assert_eq!((remembers(&board, "t"), mark.at), (1, at));
}

fn rows(node: &str, keys: &str, count: usize) -> Json {
    let is = table(node, keys, count)["add"]["is"].clone();
    json!({ "set": { "node": node, "to": is } })
}

fn cleared(node: &str) -> Json {
    json!({ "set": { "node": node, "without": ["rows"] } })
}

/// How long the marks of what is not there are, as they are stored.
fn remembered(board: &Board, node: &str) -> usize {
    let held = board.doc.get(&id(node)).unwrap().bag.held();
    let long = |text: String| text.len() + 1;
    held.gone()
        .map(|(what, mark)| {
            long(serde_json::to_string(what).unwrap()) + long(serde_json::to_string(mark).unwrap())
        })
        .sum()
}

/// A table that an Aqua fills with other rows every morning is one it still
/// fills after any number of them, and it is as large as what is in it.
#[test]
fn a_table_is_filled_anew_as_often_as_anyone_likes() {
    let mut board = Board::default();
    board.hand(json!([table("t", "day0_", 190)])).applied();
    let first = board.revision();
    for day in 1..=100 {
        let anew = json!([cleared("t"), rows("t", &format!("day{day}_"), 190)]);
        assert_eq!(board.aqua(board.revision(), anew).applied(), []);
        assert!(remembered(&board, "t") <= 2 * 1024);
        assert!(remembers(&board, "t") > 0);
    }
    let last = board.doc.get(&id("t")).unwrap();
    assert_eq!(last.value("rows").unwrap().as_array().unwrap().len(), 190);
    assert_eq!(last.weight.bytes, view::bytes(last.props()) as u64 + 1);
    // Whoever read it on the first of them is told of a row that is there no
    // more, though nobody knows since when, and does nothing to it.
    let late = json!([{ "set": { "node": "t", "to": { "table": {
        "rows": [{ "key": "day0_7", "cells": [] }] } } } }]);
    let Came::Changed(newer) = board.aqua(first, late.clone()) else {
        panic!("it was written");
    };
    assert_eq!((newer[0].what.as_str(), newer[0].at), ("rows.day0_7", 0));
    // A hand writes it all the same, and is told so.
    let hand = board.does(By::hand(person(1)), first, late.clone());
    assert_eq!(hand.applied(), told(&[("t", "rows.day0_7")]));
    let now = board.revision();
    board.aqua(now, json!([rows("t", "new", 1)])).applied();
}

#[test]
fn what_was_undone_across_a_fold_is_whole_or_told() {
    let mut board = Board::default();
    board
        .hand(json!([table("t", "a", 190), note("n"), note("o")]))
        .applied();
    // What the batch itself took out comes back, however little is known of
    // it, and goes again.
    let before = board.timeless();
    board
        .hand(json!([cleared("t"), rows("t", "b", 190)]))
        .applied();
    let (at, after) = (board.revision(), board.timeless());
    assert!(remembers(&board, "t") < 190);
    for (undone, stands) in [(at, &before), (at + 1, &after), (at + 2, &before)] {
        assert_eq!(board.hand(json!([{ "undo": undone }])).applied(), []);
        assert_eq!(&board.timeless(), stands);
    }
    // What somebody may have taken out since is told, and stays; the rest of
    // the batch is undone.
    let name = |node: &str| json!({ "set": { "node": node, "name": "Mine" } });
    board
        .hand(json!([rows("t", "mine", 1), name("n")]))
        .applied();
    let added = board.revision();
    let less = json!({ "set": { "node": "t", "without": ["rows.a0"] } });
    board.hand(json!([less, name("o")])).applied();
    let taken = board.revision();
    board
        .does(By::hand(person(2)), taken, json!([cleared("t")]))
        .applied();
    assert!(
        board
            .doc
            .get(&id("t"))
            .unwrap()
            .mark("rows.mine0")
            .is_none()
    );
    let undoes = |board: &mut Board, at: u64| board.hand(json!([{ "undo": at }])).applied();
    assert_eq!(undoes(&mut board, taken), told(&[("t", "rows.a0")]));
    assert_eq!(undoes(&mut board, added), told(&[("t", "rows.mine0")]));
    assert!(["n", "o"].iter().all(|it| board.view(it).name.is_none()));
    assert!(board.doc.get(&id("t")).unwrap().value("rows").is_none());
}

/// What is said of the parts of a file goes before another takes its place,
/// and so does what may have been.
#[test]
fn a_file_is_not_put_back_where_parts_may_have_been_taken_out_since() {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid"))]);
    board.has_model("data/2.glb", &[(0, Some("lid"))]);
    let bring =
        |asset: &str, file: &str| json!({ "bring": { "asset": asset, "file": file, "seen": 1 } });
    let model = json!({ "add": { "node": "m", "is": { "model": { "asset": "one" } } } });
    let first = json!([
        bring("one", "data/1.glb"),
        bring("two", "data/2.glb"),
        scene("yard"),
        inside("yard", model)
    ]);
    board.hand(first).applied();
    let two = json!({ "set": { "node": "m", "to": { "model": { "asset": "two" } } } });
    board.hand(json!([two])).applied();
    let at = board.revision();
    let hidden = json!({ "node_index": 0, "hidden": true });
    let part = json!({ "set": { "node": "m", "to": { "model": { "parts": [hidden] } } } });
    board.hand(json!([part])).applied();
    let away = json!({ "set": { "node": "m", "without": ["parts.0"] } });
    board.hand(json!([away])).applied();
    let undo = || json!([{ "undo": at }]);
    let mut folded = board.clone();
    assert_eq!(board.hand(undo()).changed(), told(&[("m", "parts.0")]));
    folded.doc.change(&id("m"), |node| node.folds(0));
    assert_eq!(folded.hand(undo()).changed(), told(&[("m", "parts")]));
}

/// The most that one batch takes out is taken out, is remembered no longer
/// than there is room for, and is put back.
#[test]
fn as_much_as_a_batch_takes_out_fills_nothing() {
    let mut board = Board::default();
    let names: Vec<String> = (0..100).map(|nth| format!("t{nth}")).collect();
    for names in names.chunks(16) {
        let tables = names.iter().map(|it| table(it, "r", 200));
        board.hand(tables.collect()).applied();
    }
    let before = board.timeless();
    let long = |board: &Board| -> u64 { board.doc.nodes().map(|it| it.weight.bytes).sum() };
    let full = long(&board);
    // 100 lists of 200 entries are 20,000 changes.
    let clear: Json = names.iter().map(|it| cleared(it)).collect();
    for _ in 0..3 {
        board.hand(clear.clone()).applied();
        let at = board.revision();
        assert!(names.iter().all(|it| remembered(&board, it) <= 2 * 1024));
        assert!(long(&board) < full / 10);
        board.hand(json!([note("more")])).applied();
        board.hand(json!([{ "remove": "more" }])).applied();
        assert_eq!(board.hand(json!([{ "undo": at }])).applied(), []);
        assert_eq!(board.timeless(), before);
        assert_eq!(long(&board), full);
    }
}

/// A table that was kept with any number of marks goes, and comes back, at
/// once, and is no longer in what is kept of that than any other is.
#[test]
fn a_node_with_any_number_of_marks_is_removed_and_put_back() {
    let mut board = Board::default();
    board.hand(json!([table("t", "r", 1)])).applied();
    let mut node = board.doc.get(&id("t")).unwrap().clone();
    let (props, _, _) = node.bag.written().unwrap();
    let mut marks = node.bag.held().marks.clone();
    let by = By::hand(person(1));
    for nth in 0..240_000 {
        let at = 2 + nth / 6_000;
        let mark = Mark {
            at,
            by,
            made: at,
            shaped: None,
            back: None,
        };
        marks.insert(format!("rows.none{nth}"), mark);
    }
    let marks = serde_json::to_string(&marks).unwrap();
    node.bag = Bag::stored(props, marks, 0);
    board.doc = Doc::new(41, [node], []);
    let before = board.timeless();
    board.hand(json!([{ "remove": "t" }])).applied();
    let kept = |board: &Board, at: u64| undo::written(&board.kept[&at].1).unwrap().len();
    assert!(kept(&board, 42) < 4 * 1024, "{}", kept(&board, 42));
    assert_eq!(board.hand(json!([{ "undo": 42 }])).applied(), []);
    assert_eq!(board.timeless(), before);
    // Whoever read it before any of that is told, though nobody knows when.
    let late = json!([{ "set": { "node": "t", "to": { "table": {
        "rows": [{ "key": "none7", "cells": [] }] } } } }]);
    let Came::Changed(newer) = board.aqua(1, late) else {
        panic!("it was written");
    };
    assert_eq!((newer[0].what.as_str(), newer[0].at), ("rows.none7", 0));
    // Nor is there more of what the batch that removes it took out before.
    board.hand(json!([rows("t", "s", 190)])).applied();
    let before = board.timeless();
    board
        .hand(json!([cleared("t"), { "remove": "t" }]))
        .applied();
    let at = board.revision();
    let pieces = &board.kept[&at].1;
    let is_folded = |put: &undo::Put| match put {
        undo::Put::Restore { nodes, .. } => nodes[0].held.gone().count() < 190,
        _ => true,
    };
    assert!(pieces.iter().flat_map(|it| &it.puts).all(is_folded));
    assert_eq!(board.hand(json!([{ "undo": at }])).applied(), []);
    assert_eq!(board.timeless(), before);
}
