// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every bound, at it and one past it.

use serde_json::json;

use super::*;
use crate::changes::change;
use crate::ops::canvas::Change;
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
        board.has_picture(&format!("data/{nth}.png"), 4_096, 4_096);
    }
    let shown = |node: &str, asset: usize| {
        let mut op = cube(node, "s");
        op["add"]["is"]["solid"]["material"] = json!({ "texture": format!("a{asset}") });
        op
    };
    // 4,096 by 4,096 is 85 MiB once decoded, so three of them fit a scene.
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
        .map(|nth| json!({ "key": format!("r{nth}") }))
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
        .map(|nth| json!({ "key": format!("{keys}{nth}") }))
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

#[test]
fn a_node_is_as_long_as_it_is_with_what_is_remembered_of_it() {
    let mut board = Board::default();
    board
        .hand(json!([table("t", "a", 100), note("n")]))
        .applied();
    let clear = || json!([{ "set": { "node": "t", "without": ["rows"] } }]);
    let rows = |keys: &str| {
        let rows = table("t", keys, 100)["add"]["is"].clone();
        json!([{ "set": { "node": "t", "to": rows } }])
    };
    // Other rows in the place of those there were, until there is no room.
    let mut turns = ["b", "c", "d", "e", "f", "g", "h"].into_iter();
    let refused = turns.find_map(|keys| {
        board.hand(clear()).applied();
        match board.hand(rows(keys)) {
            Came::Refused(why) => Some(why),
            came => {
                came.applied();
                None
            }
        }
    });
    assert_eq!(refused.as_deref(), Some("node_too_large"));
    // Those that were taken out last may come back, which is less to remember.
    let (kept, at) = (remembers(&board, "t"), board.revision());
    board.hand(json!([{ "undo": at }])).applied();
    assert_eq!(remembers(&board, "t"), kept - 100);
    // It is forgotten in the end, and there is room again.
    for nth in 0..1_000 {
        let text = json!({ "note": { "text": nth.to_string() } });
        board
            .hand(json!([{ "set": { "node": "n", "to": text } }]))
            .applied();
    }
    board.hand(clear()).applied();
    board.hand(rows("i")).applied();
    assert_eq!(remembers(&board, "t"), 100);
}

/// A node that is past its size only for what is remembered of it is one that
/// more is taken out of, and that is put back as it was, and no more is put in.
#[test]
fn nobody_is_kept_from_taking_out_what_is_there() {
    let mut board = Board::default();
    let long = "k".repeat(60);
    let mut all = table("t", &long, 200);
    all["add"]["is"]["table"]["sort_by"] = json!("c");
    let rows = all["add"]["is"]["table"]
        .as_object_mut()
        .unwrap()
        .remove("rows");
    let rows = json!([{ "set": { "node": "t", "to": { "table": { "rows": rows } } } }]);
    board.hand(json!([all])).applied();
    board.hand(rows).applied();
    board.hand(json!([{ "undo": 2 }])).applied();
    assert_eq!(remembers(&board, "t"), 200);
    let named = json!([{ "set": { "node": "t", "name": "Rows" } }]);
    assert_eq!(board.hand(named).refused(), "node_too_large");
    let more = json!([{ "set": { "node": "t", "without": ["sort_by"] } }]);
    board.hand(more).applied();
    assert_eq!(remembers(&board, "t"), 201);
    board.hand(json!([{ "remove": "t" }])).applied();
    board.hand(json!([table("t", &long, 200)])).applied();
    assert_eq!(remembers(&board, "t"), 0);
}

#[test]
fn a_canvas_is_as_long_as_it_is_with_what_is_remembered_of_its_nodes() {
    let mut board = Board::default();
    let names: Vec<String> = (0..320).map(|nth| format!("t{nth}")).collect();
    for names in names.chunks(16) {
        let tables = names.iter().map(|it| table(it, "r", 200));
        board.hand(tables.collect()).applied();
    }
    for names in names.chunks(80) {
        let clear = |node| json!({ "set": { "node": node, "without": ["rows"] } });
        board.hand(names.iter().map(clear).collect()).applied();
    }
    let more = || json!([note("more")]);
    assert_eq!(board.hand(more()).refused(), "canvas_too_large");
    let away = names[..80].iter().map(|node| json!({ "remove": node }));
    board.hand(away.collect()).applied();
    board.hand(more()).applied();
}
