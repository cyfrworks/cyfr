// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an undo puts back, and what it leaves.

use serde_json::json;

use super::*;

fn undo(revision: u64) -> Json {
    json!([{ "undo": revision }])
}

fn group(node: &str) -> Json {
    json!({ "add": { "node": node, "is": { "group": {} } } })
}

#[test]
fn a_batch_undone_gives_back_what_was_there_and_undone_again_what_it_did() {
    let mut board = Board::default();
    let table = json!({ "add": { "node": "t", "is": { "table": { "columns": [{ "key": "c" }],
        "rows": [{ "key": "r1", "about": { "node": "n" } }, { "key": "r2" }, { "key": "r3" }] } } } });
    board
        .hand(json!([
            group("g"),
            inside("g", note("n")),
            note("a"),
            note("b"),
            connector("k", "a", "n"),
            table
        ]))
        .applied();
    for ops in [
        json!([text("n", "one"), text("n", "two")]),
        json!([{ "remove": "g" }]),
        json!([{ "remove": "a" }, note("a")]),
        json!([{ "place": { "node": "a", "at": { "inside": "g" } } }]),
        json!([group("h"), { "place": { "node": "n", "at": { "inside": "h" } } }, { "remove": "g" }]),
        json!([{ "set": { "node": "t", "without": ["rows.r2"], "name": "Rows" } }]),
        json!([{ "set": { "node": "a", "rect": { "x": 5 }, "align_to": { "node": "b", "side": "above" }, "hidden": true } }]),
        json!([{ "set": { "node": "a", "locked": true } }]),
    ] {
        let before = board.timeless();
        board.hand(ops.clone()).applied();
        let (after, at) = (board.timeless(), board.revision());
        assert_ne!(before, after, "{ops}");
        assert_eq!(board.hand(undo(at)).applied(), [], "{ops}");
        assert_eq!(board.timeless(), before, "{ops}");
        // What it did, undone, is done again.
        assert_eq!(board.hand(undo(at + 1)).applied(), [], "{ops}");
        assert_eq!(board.timeless(), after, "{ops}");
        board.hand(undo(at + 2)).applied();
        assert_eq!(board.timeless(), before, "{ops}");
    }
}

#[test]
fn what_somebody_did_since_stays_and_the_rest_goes_back() {
    let mut board = Board::default();
    board.hand(json!([note("a"), note("b")])).applied();
    board
        .hand(json!([text("a", "x"), text("b", "x")]))
        .applied();
    board
        .does(By::hand(person(2)), 2, json!([text("a", "theirs")]))
        .applied();
    assert_eq!(board.hand(undo(2)).applied(), told(&[("a", "text")]));
    let text = |node: &str| {
        board
            .doc
            .get(&id(node))
            .unwrap()
            .text("text")
            .unwrap()
            .to_owned()
    };
    assert_eq!(
        (text("a"), text("b")),
        ("theirs".to_owned(), "b".to_owned())
    );
    // Nothing of it is left to go back.
    assert_eq!(
        board.hand(undo(2)).changed(),
        told(&[("b", "text"), ("a", "text")])
    );
}

/// A node that somebody tied something to since stays, with that.
#[test]
fn an_added_node_with_something_tied_to_it_since_stays_whole() {
    let mut board = Board::default();
    board.hand(json!([note("z")])).applied();
    board
        .hand(json!([
            group("g"),
            inside("g", note("n")),
            inside("g", note("m")),
            note("alone")
        ]))
        .applied();
    board
        .does(By::hand(person(2)), 2, json!([connector("k", "n", "z")]))
        .applied();
    assert_eq!(board.hand(undo(2)).applied(), told(&[("k", "place")]));
    // All that is inside it is one piece with it.
    for stays in ["g", "n", "m", "k", "z"] {
        assert!(board.has(stays), "{stays}");
    }
    assert!(!board.has("alone"));
}

#[test]
fn a_removed_node_comes_back_unless_its_name_its_place_or_its_target_is_gone() {
    let drawn = || {
        let mut board = Board::default();
        board
            .hand(json!([
                group("g"),
                inside("g", note("n")),
                note("a"),
                connector("k", "n", "a")
            ]))
            .applied();
        board.hand(json!([{ "remove": "n" }])).applied();
        board
    };
    let mut board = drawn();
    assert_eq!(board.hand(undo(2)).applied(), []);
    // It is the same node, with what held on to it.
    assert_eq!((board.view("n").made, board.view("k").made), (1, 1));
    assert_eq!(board.view("n").inside.as_deref(), Some("g"));
    for (since, news) in [
        (json!([note("n")]), ("n", "there")),
        (json!([{ "remove": "g" }]), ("g", "gone")),
        (json!([{ "remove": "a" }]), ("a", "gone")),
        (json!([{ "remove": "a" }, note("a")]), ("a", "there")),
    ] {
        let mut board = drawn();
        board.hand(since.clone()).applied();
        assert_eq!(board.hand(undo(2)).changed(), told(&[news]), "{since}");
    }
}

#[test]
fn what_is_locked_or_was_used_since_is_left() {
    let mut board = Board::default();
    let button = json!({ "add": { "node": "b", "is": { "button": { "label": "Go" } } } });
    board.hand(json!([button, note("a")])).applied();
    let mut node = board.doc.get(&id("b")).unwrap().clone();
    node.used = Some(crate::scene::doc::Used {
        people: 1,
        last: 2,
        by: person(2),
    });
    board.doc.put(node);
    board.doc.revision = 2;
    assert_eq!(board.hand(undo(1)).applied(), told(&[("b", "acted")]));
    assert!(board.has("b") && !board.has("a"));
    let mut board = Board::default();
    board.hand(json!([note("a")])).applied();
    board.hand(json!([text("a", "x")])).applied();
    board
        .hand(json!([{ "set": { "node": "a", "locked": true } }]))
        .applied();
    assert_eq!(board.hand(undo(2)).changed(), told(&[("a", "locked")]));
    // A lock itself is a hand's to undo, and no turn's.
    board.hand(undo(3)).applied();
    assert_eq!(board.view("a").locked, None);
}

#[test]
fn an_undo_is_of_ones_own_and_reaches_as_far_as_is_kept() {
    let mut board = Board::default();
    board.hand(json!([note("a")])).applied();
    board.aqua(1, json!([note("b")])).applied();
    let (other, own) = (By::hand(person(2)), By::hand(person(1)));
    for (by, at, why) in [
        (other, 1, "undo_not_yours"),
        (By::aqua(person(2)), 2, "undo_not_yours"),
        // An Aqua undoes nothing its person did by hand.
        (By::aqua(person(1)), 1, "undo_not_yours"),
        (own, 3, "revision_unknown"),
        (own, 0, "history_gone"),
    ] {
        assert_eq!(board.does(by, 2, undo(at)).refused(), why, "{at}");
    }
    assert_eq!(board.aqua(2, undo(2)).applied(), []);
    board.kept.remove(&1);
    assert_eq!(board.hand(undo(1)).refused(), "history_gone");
    // A person undoes what their Aqua did.
    board.aqua(3, json!([note("c")])).applied();
    assert_eq!(board.hand(undo(4)).applied(), []);
    assert!(!board.has("c"));
}

/// No edit and no undo takes a scope off a value that is there.
#[test]
fn what_a_node_was_written_from_only_grows() {
    let mut board = Board::default();
    let sources = |board: &Board, node: &str| board.doc.get(&id(node)).unwrap().sources.clone();
    board.sources = ScopeSet::from_iter([scope(1)]);
    board.aqua(0, json!([note("a"), note("b")])).applied();
    board.sources = ScopeSet::from_iter([scope(2)]);
    board.aqua(1, json!([text("a", "x")])).applied();
    board.sources = ScopeSet::new();
    board
        .hand(json!([text("a", "nothing of theirs")]))
        .applied();
    let both = ScopeSet::from_iter([scope(1), scope(2)]);
    assert_eq!(sources(&board, "a"), both);
    assert_eq!(sources(&board, "b"), ScopeSet::from_iter([scope(1)]));
    board.hand(json!([{ "remove": "a" }])).applied();
    board.hand(undo(4)).applied();
    assert_eq!(sources(&board, "a"), both);
}

/// Two things one operation wrote are two pieces: what somebody changed since
/// of the one keeps nothing of the other.
#[test]
fn each_property_goes_back_by_itself() {
    let mut board = Board::default();
    let sized = |node: &str| {
        json!({ "add": { "node": node, "name": "Old", "rect": { "x": 1, "w": 50 },
        "is": { "note": { "text": "old", "fill": "yellow" } } } })
    };
    board.hand(json!([sized("n")])).applied();
    let all = json!([{ "set": { "node": "n", "name": "New", "rect": { "x": 2 }, "hidden": true,
        "to": { "note": { "text": "new" } }, "without": ["fill"] } }]);
    board.hand(all).applied();
    board
        .does(By::hand(person(2)), 2, json!([text("n", "newer")]))
        .applied();
    assert_eq!(board.hand(undo(2)).applied(), told(&[("n", "text")]));
    let view = json!(board.view("n"));
    assert_eq!(
        (&view["name"], view.get("hidden"), &view["rect"]["x"]),
        (&json!("Old"), None, &json!(1))
    );
    let is = json!({ "note": { "text": "newer", "fill": "yellow" } });
    assert_eq!(view["is"], is);
    // An entry of a list is as much by itself.
    let mut board = Board::default();
    let rows =
        |a: &str, b: &str| json!([{ "key": "a", "cells": [a] }, { "key": "b", "cells": [b] }]);
    let table = json!({ "columns": [{ "key": "c" }], "rows": rows("1", "1") });
    board
        .hand(json!([{ "add": { "node": "t", "is": { "table": table } } }]))
        .applied();
    let writes =
        |rows: Json| json!([{ "set": { "node": "t", "to": { "table": { "rows": rows } } } }]);
    board.hand(writes(rows("2", "2"))).applied();
    board
        .hand(writes(json!([{ "key": "a", "cells": ["3"] }])))
        .applied();
    assert_eq!(board.hand(undo(2)).applied(), told(&[("t", "rows.a")]));
    let is = json!(board.view("t"))["is"]["table"]["rows"].clone();
    assert_eq!(is, rows("3", "1"));
}

/// What only goes together goes back together or stays, and all else of the
/// batch goes back.
#[test]
fn what_needs_a_piece_that_is_left_is_left_too() {
    // A slider that had a range of its own moves a parameter instead.
    let mut board = Board::default();
    let slider = json!({ "label": "Own", "least": 0, "most": 10, "value": 4 });
    let gap = json!({ "key": "gap", "value": 5, "least": 0, "most": 10 });
    let recipe = json!({ "made_with": "g", "source": "" });
    let model =
        json!({ "add": { "node": "m", "is": { "model": { "recipe": recipe, "params": [gap] } } } });
    board
        .hand(json!([
            scene("yard"),
            inside("yard", model),
            json!({ "add": { "node": "s", "is": { "slider": slider } } })
        ]))
        .applied();
    let moves = json!({ "label": "Gap", "moves": { "node": "m", "param": "gap" } });
    let without = ["least", "most", "value"];
    board
        .hand(json!([{ "set": { "node": "s", "name": "Moves", "to": { "slider": moves }, "without": without } }]))
        .applied();
    let elsewhere = json!({ "set": { "node": "s", "to": { "slider": { "moves": { "node": "m", "param": "gap" } } } } });
    board
        .does(By::hand(person(2)), 2, json!([elsewhere]))
        .applied();
    let left = board.hand(undo(2)).applied();
    let expected = told(&[
        ("s", "value"),
        ("s", "most"),
        ("s", "least"),
        ("s", "moves"),
    ]);
    assert_eq!(left, expected);
    let view = json!(board.view("s"));
    assert_eq!(view.get("name"), None);
    let is = json!({ "label": "Own", "moves": { "node": "m", "param": "gap" } });
    assert_eq!(view["is"]["slider"], is);

    // A parameter that somebody tied a control to since stays, with that.
    let mut board = Board::default();
    let model = json!({ "add": { "node": "m", "is": { "model": { "recipe": recipe } } } });
    board
        .hand(json!([scene("yard"), inside("yard", model), note("n")]))
        .applied();
    let adds = json!({ "set": { "node": "m", "to": { "model": { "params": [gap] } } } });
    board.hand(json!([adds, text("n", "x")])).applied();
    let slider = json!({ "label": "Gap", "moves": { "node": "m", "param": "gap" } });
    board
        .hand(json!([{ "add": { "node": "s", "is": { "slider": slider } } }]))
        .applied();
    assert_eq!(board.hand(undo(2)).applied(), told(&[("s", "place")]));
    assert!(board.has("s") && board.view("n").changed == 4);
}

/// A result, what it says it was made from, and what is said of its parts go
/// back as one. Whatever was said of a part since is of the file there is now.
#[test]
fn a_file_goes_back_with_what_is_said_of_it() {
    let shown = |board: &Board| {
        let is = json!(board.view("m"))["is"]["model"].clone();
        (
            is["asset"].clone(),
            is["parts"].clone(),
            is["plays"].clone(),
        )
    };
    let drawn = || {
        let mut board = Board::default();
        board.has_model("data/1.glb", &[(0, Some("lid")), (1, Some("foot"))]);
        board.has_model("data/2.glb", &[(5, Some("lid")), (6, Some("arm"))]);
        let bring = |asset: &str, file: &str| json!({ "bring": { "asset": asset, "file": file, "seen": 1 } });
        let parts =
            json!([{ "node_index": 0, "hidden": true }, { "node_index": 1, "hidden": true }]);
        let model = json!({ "add": { "node": "m", "is": { "model": { "asset": "one", "parts": parts } } } });
        let first = json!([
            bring("one", "data/1.glb"),
            scene("yard"),
            inside("yard", model)
        ]);
        board.hand(first).applied();
        let swap = json!({ "set": { "node": "m", "name": "Two", "to": { "model": { "asset": "two", "plays": "walk" } } } });
        let fell = board
            .hand(json!([bring("two", "data/2.glb"), swap]))
            .applied();
        assert_eq!(fell, told(&[("m", "parts.1")]));
        board
    };
    let mut board = drawn();
    let before = json!([{ "node_index": 0, "hidden": true }, { "node_index": 1, "hidden": true }]);
    assert_eq!(board.hand(undo(2)).applied(), []);
    assert_eq!(shown(&board), (json!("one"), before, Json::Null));
    let mut board = drawn();
    let arm = json!([{ "node_index": 6, "part_name": "arm", "hidden": true }]);
    board
        .hand(json!([{ "set": { "node": "m", "to": { "model": { "parts": arm } } } }]))
        .applied();
    assert_eq!(board.hand(undo(2)).applied(), told(&[("m", "parts.6")]));
    let parts = json!([{ "node_index": 5, "part_name": "lid", "hidden": true }, arm[0]]);
    assert_eq!(shown(&board), (json!("two"), parts, Json::Null));
    assert_eq!(json!(board.view("m")).get("name"), None);
}
