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

fn align(node: &str, to: &str) -> Json {
    json!({ "set": { "node": node, "align_to": { "node": to, "side": "below" } } })
}

fn into(node: &str, container: &str) -> Json {
    json!({ "place": { "node": node, "at": { "inside": container } } })
}

fn named_as(node: &str, name: &str) -> Json {
    json!({ "set": { "node": node, "name": name } })
}

/// What `node` holds as `what`.
fn value(board: &Board, node: &str, what: &str) -> Json {
    let node = board.doc.get(&id(node)).unwrap();
    node.value(what).cloned().unwrap_or(Json::Null)
}

/// A scene with a model of a recipe, which shows `one` or nothing yet.
fn plate(is: Json) -> Board {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid")), (1, Some("foot"))]);
    board.has_model("data/2.glb", &[(0, Some("lid"))]);
    let model = json!({ "add": { "node": "m", "is": { "model": is } } });
    let first = json!([
        json!({ "bring": { "asset": "one", "file": "data/1.glb", "seen": 1 } }),
        scene("yard"),
        inside("yard", model),
        note("n")
    ]);
    board.hand(first).applied();
    board
}

fn recipe() -> Json {
    let gap = json!({ "key": "gap", "value": 5, "least": 0, "most": 10 });
    json!({ "recipe": { "made_with": "g", "source": "" }, "params": [gap] })
}

fn of_model(is: Json) -> Json {
    json!({ "set": { "node": "m", "to": { "model": is } } })
}

/// A result and what it says it was made from are one claim, in however many
/// operations a batch makes it: neither goes back without the other, and what
/// the batch said between the two is never there.
#[test]
fn a_result_and_what_it_was_made_from_go_back_as_one() {
    let mut board = plate(recipe());
    let source = board.view("m").source.unwrap();
    let wrong = format!("sha256:{}", "0".repeat(64));
    let hides = json!([of_model(
        json!({ "parts": [{ "node_index": 0, "hidden": true }] })
    )]);
    for ops in [
        json!([
            of_model(json!({ "asset": "one" })),
            of_model(json!({ "made_from": source }))
        ]),
        json!([
            of_model(json!({ "made_from": source })),
            of_model(json!({ "asset": "one" }))
        ]),
        json!([
            of_model(json!({ "asset": "one", "made_from": wrong })),
            named_as("n", "New"),
            of_model(json!({ "made_from": source }))
        ]),
    ] {
        let mut board = board.clone();
        board.hand(ops.clone()).applied();
        let mut edited = board.clone();
        edited.does(By::hand(person(2)), 2, hides.clone()).applied();
        let left = edited.hand(undo(2)).changed_or_applied();
        assert!(left.contains(&("m".to_owned(), "parts.0".to_owned())));
        assert_eq!(value(&edited, "m", "made_from"), json!(source), "{ops}");
        assert_eq!(edited.view("m").stale, Some(false));
        assert_eq!(value(&edited, "n", "name"), Json::Null);
        // With nothing said since, all of it goes.
        assert_eq!(board.hand(undo(2)).applied(), []);
        for what in ["asset", "made_from"] {
            assert_eq!(value(&board, "m", what), Json::Null, "{ops}");
        }
    }
    // It is as much one where another took the place of the first.
    board
        .hand(json!([of_model(
            json!({ "asset": "one", "made_from": source })
        )]))
        .applied();
}

/// A control moves the very parameter it was put on, and not another that
/// somebody gave its key since.
#[test]
fn a_control_does_not_come_back_to_another_parameter_of_its_key() {
    let drawn = || {
        let mut board = plate(recipe());
        let slider = json!({ "label": "Gap", "moves": { "node": "m", "param": "gap" } });
        let slider = json!({ "add": { "node": "s", "is": { "slider": slider } } });
        board.hand(json!([slider])).applied();
        let without = json!({ "set": { "node": "m", "without": ["params.gap"] } });
        board.hand(json!([without, named_as("n", "New")])).applied();
        assert!(!board.has("s"));
        board
    };
    let mut board = drawn();
    let another = json!({ "params": [{ "key": "gap", "value": 70, "least": 0, "most": 99 }] });
    board
        .does(By::hand(person(2)), 3, json!([of_model(another.clone())]))
        .applied();
    assert_eq!(board.hand(undo(3)).applied(), told(&[("m", "params.gap")]));
    assert!(!board.has("s"));
    assert_eq!(value(&board, "m", "params.gap"), another["params"][0]);
    assert_eq!(value(&board, "n", "name"), Json::Null);
    // With the parameter it was put on, it comes back.
    let mut board = drawn();
    assert_eq!(board.hand(undo(3)).applied(), []);
    assert_eq!(value(&board, "s", "moves")["param"], "gap");
    assert_eq!(value(&board, "m", "params.gap")["value"], 5);
}

/// What was said of a part is of that part of that file, whoever says it: it
/// does not come back to whatever has its place in another.
#[test]
fn what_was_said_of_a_part_does_not_come_back_to_another_file() {
    let drawn = |ops: Json| {
        let mut board =
            plate(json!({ "asset": "one", "parts": [{ "node_index": 0, "hidden": true }] }));
        let about = json!({ "node": "m", "node_index": 0 });
        let points = json!({ "add": { "node": "p", "is": { "annotation": { "about": about, "text": "This" } } } });
        board.hand(json!([inside("yard", points)])).applied();
        board.hand(json!([ops, named_as("n", "New")])).applied();
        let swap = of_model(json!({ "asset": "two" }));
        let bring = json!({ "bring": { "asset": "two", "file": "data/2.glb", "seen": 1 } });
        let mut other = board.clone();
        other
            .does(By::hand(person(2)), 3, json!([bring, swap]))
            .applied();
        (board, other)
    };
    for (ops, what) in [
        (json!({ "remove": "p" }), None),
        (
            json!({ "set": { "node": "p", "to": { "annotation": { "about": { "node": "m" } } } } }),
            Some(("p", "about")),
        ),
        (
            json!({ "set": { "node": "m", "without": ["parts.0"] } }),
            Some(("m", "parts.0")),
        ),
    ] {
        let (mut board, mut other) = drawn(ops.clone());
        assert_eq!(
            other.hand(undo(3)).applied(),
            told(&[("m", "asset")]),
            "{ops}"
        );
        assert_eq!(value(&other, "n", "name"), Json::Null);
        assert_eq!(board.hand(undo(3)).applied(), []);
        match what {
            None => assert!(board.has("p") && !other.has("p")),
            Some((node, what)) => assert_ne!(value(&board, node, what), value(&other, node, what)),
        }
    }
}

/// Nodes go back to where they were as far as each is somewhere then: two that
/// would be placed by each other are not.
#[test]
fn nodes_go_back_as_far_as_none_is_placed_by_itself() {
    let mut board = Board::default();
    board
        .hand(json!([
            note("a"),
            note("b"),
            note("c"),
            note("d"),
            group("g"),
            align("a", "b"),
            align("b", "c")
        ]))
        .applied();
    board
        .hand(json!([
            into("a", "g"),
            into("c", "g"),
            named_as("d", "New")
        ]))
        .applied();
    board
        .does(By::hand(person(2)), 2, json!([align("c", "a")]))
        .applied();
    let is_in = |board: &Board, node: &str| board.view(node).inside;
    // The one that would close the ring is left, and the other is not.
    assert_eq!(board.hand(undo(2)).applied(), told(&[("a", "place")]));
    assert_eq!(value(&board, "d", "name"), Json::Null);
    assert_eq!(
        (is_in(&board, "a").as_deref(), is_in(&board, "c")),
        (Some("g"), None)
    );
    // Connectors are the same, and so is a ring that only properties close.
    let mut board = Board::default();
    board
        .hand(json!([
            note("a"),
            note("b"),
            note("d"),
            align("a", "b"),
            connector("k", "a", "b"),
            connector("l", "k", "b")
        ]))
        .applied();
    let ends = |node: &str, from: &str| json!({ "set": { "node": node, "to": { "connector": { "from": { "node": from } } } } });
    let clears = json!({ "set": { "node": "a", "without": ["align_to"] } });
    board
        .hand(json!([clears, ends("l", "a"), named_as("d", "New")]))
        .applied();
    board
        .hand(json!([align("b", "a"), ends("k", "l")]))
        .applied();
    assert_eq!(
        board.hand(undo(2)).applied(),
        told(&[("l", "from"), ("a", "align_to")])
    );
    assert_eq!(value(&board, "d", "name"), Json::Null);
}

/// That two are no longer side by side keeps neither from going back to where
/// it was.
#[test]
fn a_node_goes_back_whatever_was_aligned_to_it() {
    let mut board = Board::default();
    board
        .hand(json!([
            note("a"),
            note("b"),
            group("g"),
            group("h"),
            align("a", "b")
        ]))
        .applied();
    let clears = json!({ "set": { "node": "a", "without": ["align_to"] } });
    board.hand(json!([clears, into("b", "g")])).applied();
    board
        .does(By::hand(person(2)), 2, json!([into("a", "h")]))
        .applied();
    assert_eq!(board.hand(undo(2)).applied(), told(&[("a", "align_to")]));
    assert_eq!(
        (board.view("a").inside.as_deref(), board.view("b").inside),
        (Some("h"), None)
    );
    assert_eq!(value(&board, "a", "align_to"), Json::Null);
}

/// A length is measured in one scene. Whatever it is of goes back as far as
/// that stays so, whichever of them somebody moved since.
#[test]
fn a_measure_and_its_ends_go_back_together_or_stay() {
    let at = |node: &str| json!({ "node": node, "point": { "x": 0, "y": 0, "z": 0 } });
    let measure = json!({ "add": { "node": "len", "is": { "measure": { "from": at("p"), "to": at("q") } } } });
    let in_yard = |node: &str| json!({ "add": { "node": node, "at": { "inside": "yard" }, "is": { "group": {} } } });
    let mut board = Board::default();
    board
        .hand(json!([
            scene("yard"),
            scene("other"),
            scene("third"),
            in_yard("g"),
            cube("p", "g"),
            cube("q", "yard"),
            cube("alone", "yard"),
            inside("yard", measure)
        ]))
        .applied();
    let away = json!([
        into("g", "other"),
        into("q", "other"),
        into("len", "other"),
        into("alone", "other")
    ]);
    board.hand(away).applied();
    let mut moved = board.clone();
    assert_eq!(board.hand(undo(2)).applied(), []);
    assert_eq!(board.view("p").inside.as_deref(), Some("g"));
    // Somebody moved an end of it since: it stays by that, and its other end
    // with it.
    let order = json!([{ "place": { "node": "q", "at": { "inside": "other", "after": "len" } } }]);
    moved.does(By::hand(person(2)), 2, order).applied();
    assert_eq!(
        moved.hand(undo(2)).applied(),
        told(&[("len", "place"), ("q", "place"), ("g", "place")])
    );
    assert_eq!(moved.view("alone").inside.as_deref(), Some("yard"));
}

/// What a batch wrote twice goes back to what was there before it, or stays:
/// nobody ever saw what was between.
#[test]
fn what_was_only_there_within_a_batch_never_comes_back() {
    let mut board = Board::default();
    let links = |about: &str| json!({ "set": { "node": "t", "to": { "table": { "rows": [{ "key": "r", "about": { "node": about } }] } } } });
    let table = json!({ "add": { "node": "t", "is": { "table": {
        "columns": [{ "key": "c" }], "rows": [{ "key": "r", "about": { "node": "a" } }] } } } });
    board
        .hand(json!([note("a"), note("b"), note("c"), table]))
        .applied();
    board
        .hand(json!([links("b"), links("c"), named_as("c", "New")]))
        .applied();
    board.hand(json!([{ "remove": "a" }])).applied();
    assert_eq!(
        board.hand(undo(2)).applied(),
        told(&[("t", "rows.r"), ("a", "gone")])
    );
    assert_eq!(value(&board, "t", "rows.r")["about"]["node"], "c");
    // The same for what was done to a node before it was removed.
    let mut board = Board::default();
    board
        .hand(json!([
            note("a"),
            note("b"),
            note("z"),
            connector("k", "a", "z")
        ]))
        .applied();
    let ends =
        json!({ "set": { "node": "k", "to": { "connector": { "from": { "node": "b" } } } } });
    board.hand(json!([ends, { "remove": "k" }])).applied();
    board.hand(json!([{ "remove": "a" }])).applied();
    assert_eq!(
        board.hand(undo(2)).changed(),
        told(&[("k", "gone"), ("a", "gone")])
    );
}

/// What came back since is tied since then to whatever it names, and keeps
/// that where it is.
#[test]
fn what_came_back_since_keeps_what_it_is_tied_to() {
    let mut board = Board::default();
    let table = json!({ "add": { "node": "t", "is": { "table": {
        "columns": [{ "key": "c" }], "rows": [{ "key": "r", "about": { "node": "a" } }] } } } });
    board.hand(json!([note("a"), table])).applied();
    board.hand(json!([{ "remove": "t" }])).applied();
    board.hand(json!([{ "remove": "a" }])).applied();
    board.hand(undo(3)).applied();
    board.hand(undo(2)).applied();
    // The undo that brought `a` back is older than the row that names it.
    assert_eq!(board.hand(undo(4)).changed(), told(&[("t", "rows.r")]));
    let turn = board.aqua(4, json!([{ "remove": "a" }]));
    assert_eq!(turn.changed(), told(&[("t", "rows.r")]));
    // One that was moved away from what it is beside comes back as it was.
    let mut board = Board::default();
    board
        .hand(json!([note("a"), note("b"), group("g"), align("a", "b")]))
        .applied();
    board.hand(json!([into("a", "g")])).applied();
    board.hand(json!([{ "remove": "a" }])).applied();
    assert_eq!(board.hand(undo(3)).applied(), []);
    assert_eq!(value(&board, "a", "align_to")["node"], "b");
}

/// What an undo puts back is what was there before the batch, also where the
/// undo itself is undone: nothing that only the batch ever saw.
#[test]
fn an_undo_that_is_undone_leaves_nothing_of_what_was_between() {
    let mut board = Board::default();
    board
        .hand(json!([group("g"), inside("g", note("n"))]))
        .applied();
    board
        .hand(json!([text("n", "between"), named_as("n", "Between"), { "remove": "g" }]))
        .applied();
    board.hand(undo(2)).applied();
    assert_eq!(value(&board, "n", "text"), "n");
    board
        .does(
            By::hand(person(2)),
            3,
            json!([{ "set": { "node": "g", "name": "Theirs" } }]),
        )
        .applied();
    assert_eq!(board.hand(undo(3)).changed(), told(&[("g", "name")]));
    assert_eq!(value(&board, "n", "text"), "n");
    assert_eq!(value(&board, "n", "name"), Json::Null);
}

/// A node that stays keeps whatever it is tied to, whichever of the two the
/// batch added first.
#[test]
fn what_stays_keeps_what_the_same_batch_tied_it_to() {
    for ops in [
        json!([note("to"), note("n"), align("n", "to"), note("alone")]),
        json!([note("n"), note("to"), align("n", "to"), note("alone")]),
    ] {
        let mut board = Board::default();
        board.hand(ops.clone()).applied();
        board
            .does(By::hand(person(2)), 1, json!([text("n", "theirs")]))
            .applied();
        let left = board.hand(undo(1)).applied();
        assert!(left.contains(&("n".to_owned(), "text".to_owned())), "{ops}");
        assert!(
            left.contains(&("to".to_owned(), "place".to_owned())),
            "{ops}"
        );
        assert!(!board.has("alone"));
        assert_eq!(value(&board, "n", "align_to")["node"], "to", "{ops}");
    }
}

/// Of two nodes that were moved, one inside the other, only one is left where
/// that is enough for what holds on to them.
#[test]
fn no_more_is_left_than_what_is_wrong_goes_away_without() {
    let at = |node: &str| json!({ "node": node, "point": { "x": 0, "y": 0, "z": 0 } });
    let measure = json!({ "add": { "node": "len", "is": { "measure": { "from": at("p"), "to": at("q") } } } });
    let mut board = Board::default();
    board
        .hand(json!([
            scene("yard"),
            scene("other"),
            inside("yard", group("g")),
            inside("other", group("k")),
            cube("p", "g"),
            cube("q", "yard"),
            inside("yard", measure)
        ]))
        .applied();
    let away = json!([
        into("p", "k"),
        into("g", "other"),
        into("q", "other"),
        into("len", "other")
    ]);
    board.hand(away).applied();
    let order = json!([{ "place": { "node": "len", "at": { "inside": "other", "after": "q" } } }]);
    board.does(By::hand(person(2)), 2, order).applied();
    assert_eq!(
        board.hand(undo(2)).applied(),
        told(&[("len", "place"), ("q", "place"), ("p", "place")])
    );
    let is_in = |node: &str| board.view(node).inside.unwrap();
    assert_eq!((is_in("p").as_str(), is_in("g").as_str()), ("k", "yard"));
}
