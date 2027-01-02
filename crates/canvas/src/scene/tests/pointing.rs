// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What of a pick still holds. `canvas_pointing.json` has each outcome; here
//! is what no such row says.

use serde_json::json;

use super::*;
use crate::ops::canvas::CanvasReadPointedFirst as First;
use crate::scene::pointing::resolve;

fn yard() -> Board {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid")), (3, Some("plate"))]);
    board.has_model("data/2.glb", &[(5, Some("plate"))]);
    let bring = json!({ "bring": { "asset": "one", "file": "data/1.glb", "seen": 1 } });
    let model = inside(
        "yard",
        json!({ "add": { "node": "m", "is": { "model": { "asset": "one" } } } }),
    );
    board
        .hand(json!([
            scene("yard"),
            bring,
            model,
            cube("q", "yard"),
            note("n")
        ]))
        .applied();
    board
}

fn pointed(board: &Board, pointing: Json) -> (First, Json, bool) {
    let pointing = prima::op::read(&pointing.to_string()).unwrap();
    let doc = board.read_for(&pointing);
    let it = resolve(&doc, &pointing).unwrap();
    assert!(!doc.is_corrupt());
    (
        it.first,
        serde_json::to_value(&it.still).unwrap(),
        it.node.is_some(),
    )
}

fn blob(board: &Board, asset: &str) -> String {
    board.doc.assets[asset].blob.to_string()
}

fn pick(asset: &str) -> Json {
    json!({ "asset": asset, "node_index": 3, "part_name": "whatever they say",
        "surface": { "index": 2, "form": "plane" },
        "world": { "x": 9, "y": 9, "z": 9 }, "point": { "x": 1, "y": 0, "z": 0 }, "normal": { "x": 0, "y": 1_000_000, "z": 0 } })
}

#[test]
fn a_part_is_called_what_its_file_calls_it_and_not_what_a_pick_says() {
    let board = yard();
    let asset = blob(&board, "one");
    let (first, still, there) = pointed(
        &board,
        json!({ "revision": 1, "nodes": ["m"], "pick": pick(&asset) }),
    );
    assert_eq!((first, there), (First::Same, true));
    assert_eq!(still["pick"]["part_name"], "plate");
    assert_eq!(still["pick"]["world"], json!({ "x": 9, "y": 9, "z": 9 }));
    // A part the file does not have is none, and has no face.
    let mut none = pick(&asset);
    none["node_index"] = json!(7);
    let (_, still, _) = pointed(
        &board,
        json!({ "revision": 1, "nodes": ["m"], "pick": none }),
    );
    assert_eq!(
        (
            still["pick"].get("node_index"),
            still["pick"].get("surface")
        ),
        (None, None)
    );
}

#[test]
fn a_place_is_worked_out_anew_from_a_point_and_from_nothing_else() {
    let mut board = yard();
    let asset = blob(&board, "one");
    let moves = json!([{ "set": { "node": "m", "to": { "model": { "pose": { "at": { "x": 100, "y": 0, "z": 0 }, "scale": 3_000 } } } } }]);
    board.hand(moves).applied();
    let (first, still, _) = pointed(
        &board,
        json!({ "revision": 1, "nodes": ["m"], "pick": pick(&asset) }),
    );
    assert_eq!(first, First::Changed);
    assert_eq!(still["pick"]["world"], json!({ "x": 103, "y": 0, "z": 0 }));
    assert_eq!(
        still["pick"]["surface"],
        json!({ "index": 2, "form": "plane" })
    );
    let mut without = pick(&asset);
    without.as_object_mut().unwrap().remove("point");
    let (_, still, _) = pointed(
        &board,
        json!({ "revision": 1, "nodes": ["m"], "pick": without }),
    );
    assert_eq!(still["pick"].get("world"), None);
}

#[test]
fn a_shape_that_is_another_gives_a_part_by_its_name_or_nothing() {
    let mut board = yard();
    let old = blob(&board, "one");
    let swap = json!([{ "bring": { "asset": "two", "file": "data/2.glb", "seen": 1 } },
        { "set": { "node": "m", "to": { "model": { "asset": "two" } } } }]);
    board.hand(swap).applied();
    let pointing = json!({ "revision": 1, "nodes": ["m"], "pick": pick(&old) });
    let (first, still, _) = pointed(&board, pointing.clone());
    let part = json!({ "asset": blob(&board, "two"), "node_index": 5, "part_name": "plate" });
    assert_eq!((first, &still["pick"]), (First::Remade, &part));
    // The old file is let go of: nothing says whether that was its only one.
    board.doc.assets.remove("one");
    let (first, still, _) = pointed(&board, pointing);
    assert_eq!((first, still.get("pick")), (First::Remade, None));
    // A pick that does not say which shape it was made on says too little.
    let silent = json!({ "revision": 1, "nodes": ["m"], "pick": { "node_index": 3 } });
    assert_eq!(pointed(&board, silent).0, First::Remade);
}

#[test]
fn what_was_picked_beside_the_first_stays_if_it_is_the_same_node() {
    let mut board = yard();
    board
        .hand(json!([{ "remove": "n" }, note("later")]))
        .applied();
    board.hand(json!([note("n")])).applied();
    let pointing =
        json!({ "revision": 1, "nodes": ["n", "m", "q", "later"], "spot": { "x": 4, "y": 5 } });
    let (first, still, there) = pointed(&board, pointing);
    assert_eq!((first, there), (First::Gone, false));
    assert_eq!(
        still,
        json!({ "nodes": ["m", "q"], "spot": { "x": 4, "y": 5 } })
    );
    // A container that changed is a change of what is in it.
    board
        .hand(json!([{ "set": { "node": "yard", "name": "Yard" } }]))
        .applied();
    let geometry = board.view("q").geometry.unwrap();
    let q = json!({ "revision": 3, "nodes": ["q"], "pick": { "geometry": geometry } });
    assert_eq!(pointed(&board, q).0, First::Changed);
    let ahead = prima::op::read(&json!({ "revision": 9, "nodes": ["q"] }).to_string()).unwrap();
    assert_eq!(
        resolve(&board.doc, &ahead).err().unwrap().reason.as_str(),
        "revision_unknown"
    );
}

#[test]
fn a_row_holds_for_as_long_as_it_is_that_row() {
    let mut board = Board::default();
    let table = json!({ "add": { "node": "t", "is": { "table": { "columns": [{ "key": "c" }], "rows": [{ "key": "r", "cells": ["1"] }, { "key": "q", "cells": ["2"] }] } } } });
    board.hand(json!([table])).applied();
    let row = |board: &Board, at: u64| {
        let pointing = json!({ "revision": at, "nodes": ["t"], "row": "r" });
        pointed(board, pointing).1.get("row").is_some()
    };
    assert!(row(&board, 1));
    let without = json!([{ "set": { "node": "t", "without": ["rows.r"] } }]);
    board.hand(without.clone()).applied();
    assert!(!row(&board, 1));
    board.hand(json!([{ "undo": 2 }])).applied();
    assert!(row(&board, 1));
    board.hand(without).applied();
    board
        .hand(json!([{ "set": { "node": "t", "to": { "table": { "rows": [{ "key": "r", "cells": ["3"] }] } } } }]))
        .applied();
    assert!(!row(&board, 1) && row(&board, 5));
}
