// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where things are. `canvas_layout.json` has the numbers of each table; here
//! is what is worked out again, and that it comes out as if all were.

use std::collections::BTreeSet;

use serde_json::json;

use super::*;
use crate::scene::layout;

fn at(mut op: Json, x: i64, y: i64) -> Json {
    op["add"]["rect"] = json!({ "x": x, "y": y });
    op
}

fn group(node: &str, layout: Json) -> Json {
    json!({ "add": { "node": node, "is": { "group": { "layout": layout } } } })
}

/// Every rectangle, laid out from nothing.
fn anew(board: &Board) -> Vec<(String, Option<crate::ops::canvas::Placed>)> {
    let nodes = board.doc.nodes().cloned().map(|mut node| {
        node.placed = None;
        node
    });
    let mut doc = Doc::new(
        board.revision(),
        nodes.collect::<Vec<_>>(),
        board.doc.assets.values().cloned(),
    );
    let all = doc.nodes().map(|it| it.id.clone()).collect();
    layout::lay(&mut doc, &all);
    doc.nodes()
        .map(|it| (it.id.to_string(), it.placed.clone()))
        .collect()
}

fn as_it_is(board: &Board) -> Vec<(String, Option<crate::ops::canvas::Placed>)> {
    board
        .doc
        .nodes()
        .map(|it| (it.id.to_string(), it.placed.clone()))
        .collect()
}

#[test]
fn what_moves_is_what_follows_from_the_change_and_nothing_else() {
    let mut board = Board::default();
    let stack = group("g", json!({ "flow": "stack" }));
    let align = |node: &str, to: &str| json!({ "set": { "node": node, "align_to": { "node": to, "side": "right_of" } } });
    board
        .hand(json!([
            at(stack, 100, 100),
            inside("g", note("n")),
            inside("g", note("m")),
            note("a"),
            note("b"),
            at(note("far"), 5_000, 0),
            align("a", "g"),
            align("b", "a"),
            connector("k", "b", "far"),
            note("near")
        ]))
        .applied();
    assert_eq!(board.rect("g"), [100, 100, 232, 440]);
    assert_eq!(
        (board.rect("a"), board.rect("b")),
        ([340, 100, 200, 200], [548, 100, 200, 200])
    );
    assert_eq!(as_it_is(&board), anew(&board));
    let wide = json!([{ "set": { "node": "n", "rect": { "w": 400 } } }]);
    board.hand(wide).applied();
    assert_eq!(board.rect("g"), [100, 100, 432, 440]);
    assert_eq!(
        (board.rect("a"), board.rect("b")),
        ([540, 100, 200, 200], [748, 100, 200, 200])
    );
    assert_eq!(board.rect("k"), [848, 100, 4_252, 100]);
    assert_eq!(as_it_is(&board), anew(&board));
    // Whatever is somewhere else is told, and what is not is not.
    let changed: Vec<_> = board
        .doc
        .nodes()
        .filter(|it| it.changed == 2)
        .map(|it| it.id.to_string())
        .collect();
    assert_eq!(changed, ["a", "b", "g", "k", "n"]);
    // Nobody wrote those that only moved: a turn that read before still does.
    board
        .aqua(
            1,
            json!([text("a", "x"), { "set": { "node": "g", "name": "Group" } }]),
        )
        .applied();
}

#[test]
fn a_node_that_leaves_a_container_lets_it_close_up() {
    let mut board = Board::default();
    board
        .hand(json!([
            group("g", json!({ "flow": "row" })),
            inside("g", note("n")),
            inside("g", note("m"))
        ]))
        .applied();
    assert_eq!(board.rect("g")[2], 440);
    board
        .hand(json!([{ "place": { "node": "n", "at": {} } }]))
        .applied();
    assert_eq!((board.rect("g")[2], board.rect("m")[0]), (232, 16));
    board.hand(json!([{ "remove": "m" }])).applied();
    assert_eq!(board.rect("g"), [0, 0, 160, 96]);
    assert_eq!(as_it_is(&board), anew(&board));
}

#[test]
fn nothing_in_a_scene_has_a_rectangle_and_a_connector_ends_at_the_scene() {
    let mut board = Board::default();
    board
        .hand(json!([
            at(scene("yard"), 1_000, 0),
            cube("q", "yard"),
            at(note("n"), 0, 0),
            connector("k", "n", "q")
        ]))
        .applied();
    assert_eq!(board.view("q").rect, None);
    assert_eq!(board.rect("k"), [100, 100, 1_220, 100]);
    for node in ["q", "k"] {
        let rect = json!([{ "set": { "node": node, "rect": { "x": 1 } } }]);
        assert_eq!(board.hand(rect).changed(), told(&[(node, "rect")]));
    }
    let own = json!([at(connector("l", "n", "q"), 1, 1)]);
    assert_eq!(board.hand(own).refused(), "node_has_no_rectangle");
}

/// What held a scene goes, and something in that scene has its name after it.
#[test]
fn nothing_in_a_scene_has_the_rectangle_of_what_had_its_name() {
    let stack = |node: &str| group(node, json!({ "flow": "stack" }));
    let mut board = Board::default();
    let first = json!([stack("g"), inside("g", scene("yard"))]);
    board.hand(first).applied();
    let out = json!({ "place": { "node": "yard", "at": {} } });
    let ops = json!([out, { "remove": "g" }, cube("g", "yard")]);
    board.hand(ops).applied();
    assert_eq!(board.view("g").rect, None);
    assert_eq!(as_it_is(&board), anew(&board));
    // And the other way about.
    let back = json!([
        { "remove": "g" },
        stack("g"),
        { "place": { "node": "yard", "at": { "inside": "g" } } }
    ]);
    board.hand(back).applied();
    assert!(board.view("g").rect.is_some());
    assert_eq!(as_it_is(&board), anew(&board));
}

#[test]
fn a_connector_on_another_comes_after_it_and_none_comes_back() {
    let mut board = Board::default();
    board
        .hand(json!([
            at(note("a"), 0, 0),
            at(note("b"), 1_000, 0),
            connector("zz", "a", "b"),
            at(note("c"), 0, 1_000),
            connector("aa", "zz", "c")
        ]))
        .applied();
    assert_eq!(
        (board.rect("zz"), board.rect("aa")),
        ([100, 100, 1_000, 1], [100, 100, 500, 1_000])
    );
    let back =
        json!([{ "set": { "node": "zz", "to": { "connector": { "to": { "node": "aa" } } } } }]);
    let both = told(&[("aa", "from"), ("zz", "to")]);
    assert_eq!(board.hand(back).changed(), both);
}

#[test]
fn two_that_were_moved_apart_are_each_where_they_were_written_to_be() {
    let mut board = Board::default();
    let align = json!({ "set": { "node": "b", "rect": { "x": 7, "y": 9 }, "align_to": { "node": "a", "side": "below" } } });
    board
        .hand(json!([
            note("a"),
            note("b"),
            group("g", json!({ "flow": "free" })),
            align
        ]))
        .applied();
    assert_eq!(board.rect("b")[..2], [0, 208]);
    board
        .hand(json!([{ "place": { "node": "a", "at": { "inside": "g" } } }]))
        .applied();
    assert_eq!(board.rect("b")[..2], [7, 9]);
    assert_eq!(as_it_is(&board), anew(&board));
}

/// `[w, h]` as `node` is written to be, in the canvas `doc` as it is.
fn sized(doc: &mut Doc, node: &str, w: u64) {
    let id = id(node);
    let mark = *doc.get(&id).unwrap().mark("place").unwrap();
    doc.writes(&id, "rect", Some(json!({ "w": w })), mark, None);
}

/// A change goes up from one container to the next, and no further than the
/// first that comes out as large as it was.
#[test]
fn a_change_is_laid_out_as_far_up_as_it_makes_a_difference() {
    let put = |container: &str, op: Json| {
        let mut op = inside(container, op);
        op["add"]["at"] = json!({ "inside": container });
        op
    };
    let stack = |node: &str| group(node, json!({ "flow": "stack" }));
    let mut fixed = stack("fixed");
    fixed["add"]["rect"] = json!({ "w": 600, "h": 600 });
    let wide = group("wide", json!({ "flow": "stack", "line_up": "stretch" }));
    let mut board = Board::default();
    board
        .hand(json!([
            stack("out"),
            put("out", fixed),
            put("fixed", stack("in")),
            put("in", note("n")),
            put("in", note("m")),
            put("out", wide),
            put("wide", stack("held")),
            put("held", note("k"))
        ]))
        .applied();
    let climbs = |node: &str, w: u64| {
        let mut doc = board.doc.clone();
        sized(&mut doc, node, w);
        let none = BTreeSet::new();
        let laid = layout::climbs(&mut doc, &none, &mut BTreeSet::new());
        let laid = laid.into_iter().map(|it| it.map(|it| it.to_string()));
        laid.collect::<Vec<_>>()
    };
    let named = |all: &[&str]| -> Vec<Option<String>> {
        all.iter().map(|it| Some((*it).to_owned())).collect()
    };
    // As wide as `m` beside it still is, and then wider than that, which one
    // that is as large as it is written to be keeps to itself.
    assert_eq!(climbs("n", 150), named(&["in"]));
    assert_eq!(climbs("n", 300), named(&["in", "fixed"]));
    // `held` is as wide as `wide` has it, and that as `k` makes it, which is
    // as far as it goes while `fixed` is wider. The last is the board itself.
    assert_eq!(climbs("k", 150), named(&["wide", "out"]));
    let mut all = named(&["wide", "out"]);
    all.push(None);
    assert_eq!(climbs("k", 900), all);
    // And everything is where it is when all of it is laid out anew.
    for (node, w) in [
        ("n", 150),
        ("n", 300),
        ("k", 150),
        ("k", 900),
        ("fixed", 90),
        ("out", 80),
    ] {
        let ops = json!([{ "set": { "node": node, "rect": { "w": w } } }]);
        board.hand(ops).applied();
        assert_eq!(as_it_is(&board), anew(&board), "{node} {w}");
    }
}
