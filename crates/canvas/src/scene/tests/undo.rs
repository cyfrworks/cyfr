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
