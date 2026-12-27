// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every bound, at it and one past it.

use serde_json::json;

use super::*;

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
        "scene_too_many_triangles"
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
