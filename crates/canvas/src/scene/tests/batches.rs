// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who wins, and what a batch is told where something is newer.

use serde_json::json;

use super::*;

fn drawn() -> Board {
    let mut board = Board::default();
    let added = board.hand(json!([note("a"), note("b"), note("c")]));
    assert!(added.applied().is_empty());
    board
}

#[test]
fn a_canvas_nobody_drew_on_is_at_nothing_and_each_batch_makes_one_revision() {
    let mut board = Board::default();
    assert_eq!((board.revision(), board.doc.len()), (0, 0));
    board.hand(json!([note("a"), note("b")])).applied();
    assert_eq!((board.revision(), board.doc.len()), (1, 2));
    let a = board.view("a");
    assert_eq!(
        (a.made, a.changed, a.by),
        (1, 1, By::hand(person(1)).wire())
    );
    board.hand(json!([text("a", "Hello")])).applied();
    assert_eq!((board.view("a").made, board.view("a").changed), (1, 2));
    // What it did not touch is as it was.
    assert_eq!(board.view("b").changed, 1);
    let later = board.does(By::hand(person(1)), 3, json!([text("a", "x")]));
    assert_eq!(later.refused(), "revision_unknown");
}

#[test]
fn a_hand_writes_over_what_is_newer_and_is_told_and_a_turn_does_not() {
    let mut board = drawn();
    board.hand(json!([text("a", "two")])).applied();
    let turn = board.aqua(1, json!([text("a", "mine"), text("b", "mine")]));
    assert_eq!(turn.changed(), told(&[("a", "text")]));
    // Nothing of it was done.
    assert_eq!(
        (
            board.revision(),
            board.doc.get(&id("b")).unwrap().text("text")
        ),
        (2, Some("b"))
    );
    let hand = board.does(
        By::hand(person(2)),
        1,
        json!([text("a", "mine"), text("b", "mine")]),
    );
    assert_eq!(hand.applied(), told(&[("a", "text")]));
    assert_eq!(board.doc.get(&id("a")).unwrap().text("text"), Some("mine"));
    // Having read that, the turn draws.
    assert!(
        board
            .aqua(3, json!([text("a", "last")]))
            .applied()
            .is_empty()
    );
}

#[test]
fn two_people_who_write_two_properties_both_keep_theirs() {
    let mut board = Board::default();
    let table = json!({ "add": { "node": "t", "is": { "table": {
        "columns": [{ "key": "name" }],
        "rows": [{ "key": "r1", "cells": ["one"] }, { "key": "r2", "cells": ["two"] }] } } } });
    board.hand(json!([table])).applied();
    let row = |key: &str, cell: &str| json!([{ "set": { "node": "t", "to": { "table": { "rows": [{ "key": key, "cells": [cell] }] } } } }]);
    assert!(board.aqua(1, row("r1", "uno")).applied().is_empty());
    assert!(board.aqua(1, row("r2", "dos")).applied().is_empty());
    assert_eq!(
        board.aqua(1, row("r2", "tres")).changed(),
        told(&[("t", "rows.r2")])
    );
    let t = board.doc.get(&id("t")).unwrap();
    assert_eq!(t.value("rows.r1").unwrap()["cells"], json!(["uno"]));
    assert_eq!(t.value("rows.r2").unwrap()["cells"], json!(["dos"]));
    // A row that is new comes last, and one that is taken out is told so.
    board.hand(row("r3", "tres")).applied();
    board
        .hand(json!([{ "set": { "node": "t", "without": ["rows.r1"] } }]))
        .applied();
    let keys = |board: &Board| {
        let rows = board.doc.get(&id("t")).unwrap().props()["rows"].clone();
        let keys = rows.as_array().unwrap().iter().map(|it| it["key"].clone());
        Json::from_iter(keys)
    };
    assert_eq!(keys(&board), json!(["r2", "r3"]));
    assert_eq!(
        board.aqua(3, row("r1", "x")).changed(),
        told(&[("t", "rows.r1")])
    );
    // One that is put there again is another.
    board.hand(row("r1", "again")).applied();
    let mark = |board: &Board, what: &str| *board.doc.get(&id("t")).unwrap().mark(what).unwrap();
    assert_eq!(
        (mark(&board, "rows.r1").made, mark(&board, "rows.r2").made),
        (6, 1)
    );
}

#[test]
fn what_is_gone_there_already_or_another_is_told_to_anyone() {
    let mut board = drawn();
    board.hand(json!([{ "remove": "a" }])).applied();
    for by in [By::hand(person(1)), By::aqua(person(1))] {
        let mut does = |ops: Json| board.does(by, 1, ops).changed();
        assert_eq!(does(json!([text("a", "x")])), told(&[("a", "gone")]));
        assert_eq!(does(json!([note("b")])), told(&[("b", "there")]));
        assert_eq!(
            does(json!([{ "remove": "never" }])),
            told(&[("never", "gone")])
        );
        assert_eq!(
            does(json!([{ "set": { "node": "b", "to": { "shape": { "form": "ellipse" } } } }])),
            told(&[("b", "kind")])
        );
        // Nothing goes inside a note.
        assert_eq!(
            does(json!([inside("b", note("d"))])),
            told(&[("b", "kind")])
        );
        assert_eq!(
            does(json!([connector("k", "b", "a")])),
            told(&[("a", "gone")])
        );
    }
    // When it went is said, and by whom.
    let Ok(Outcome::Changed { newer, .. }) =
        board.tries(By::aqua(person(2)), 2, &json!([{ "remove": "a" }]))
    else {
        panic!("it is gone")
    };
    assert_eq!((newer[0].at, newer[0].by), (2, By::hand(person(1))));
    // Another of its name is not the one that was read.
    board.hand(json!([note("a")])).applied();
    for by in [By::hand(person(1)), By::aqua(person(1))] {
        assert_eq!(
            board.does(by, 1, json!([text("a", "x")])).changed(),
            told(&[("a", "there")])
        );
        assert_eq!(
            board
                .does(by, 1, json!([connector("k", "a", "b")]))
                .changed(),
            told(&[("a", "there")])
        );
    }
    assert!(
        board
            .does(By::hand(person(1)), 3, json!([text("a", "x")]))
            .applied()
            .is_empty()
    );
}

#[test]
fn an_operation_that_follows_one_that_was_not_done_is_told_once() {
    let mut board = drawn();
    board.hand(json!([{ "remove": "a" }])).applied();
    let group = json!({ "add": { "node": "g", "at": { "inside": "a" }, "is": { "group": {} } } });
    let came = board.aqua(
        1,
        json!([group, inside("g", note("n")), connector("k", "n", "g")]),
    );
    assert_eq!(came.changed(), told(&[("a", "gone")]));
}

#[test]
fn a_locked_node_is_unlocked_by_a_hand_first_and_by_no_turn() {
    let mut board = drawn();
    let lock = |locked: bool| json!({ "set": { "node": "a", "locked": locked } });
    board.hand(json!([lock(true)])).applied();
    let locked = || told(&[("a", "locked")]);
    let mut both = |ops: Json| {
        assert_eq!(board.aqua(2, ops.clone()).changed(), locked(), "{ops}");
        assert_eq!(board.hand(ops.clone()).changed(), locked(), "{ops}");
    };
    both(json!([text("a", "x")]));
    both(json!([{ "remove": "a" }]));
    both(json!([{ "place": { "node": "a", "at": { "after": "b" } } }]));
    both(json!([text("a", "x"), lock(false)]));
    assert_eq!(board.aqua(2, json!([lock(false)])).changed(), locked());
    assert_eq!(
        board
            .aqua(2, json!([lock(false), text("a", "x")]))
            .changed(),
        locked()
    );
    // It is held on to all the same: nothing of it is written.
    board.aqua(2, json!([connector("k", "a", "b")])).applied();
    let both =
        json!({ "set": { "node": "a", "locked": false, "to": { "note": { "text": "x" } } } });
    board.hand(json!([both])).applied();
    assert_eq!(board.view("a").locked, None);
}

#[test]
fn a_batch_that_contradicts_itself_is_refused_with_its_place() {
    let mut board = drawn();
    for (ops, why) in [
        (
            json!([{ "remove": "a" }, text("a", "x")]),
            "names_what_it_removed",
        ),
        (
            json!([{ "remove": "a" }, connector("k", "a", "b")]),
            "names_what_it_removed",
        ),
        (
            json!([note("d"), inside("d", note("e"))]),
            "container_does_not_hold",
        ),
        (json!([connector("k", "k", "a")]), "holds_itself"),
        (
            json!([{ "place": { "node": "a", "at": { "after": "a" } } }]),
            "holds_itself",
        ),
        (
            json!([{ "set": { "node": "a", "without": ["nothing"] } }]),
            "property_unknown",
        ),
        (
            json!([{ "set": { "node": "a", "to": { "note": {} }, "without": ["title"] } }]),
            "property_unknown",
        ),
        (
            json!([note("d"), { "set": { "node": "d", "without": ["title"] } }]),
            "property_unknown",
        ),
        (
            json!([note("d"), { "set": { "node": "d", "without": ["text"] } }]),
            "node_incomplete",
        ),
        (
            json!([{ "set": { "node": "a", "to": { "slider": { "least": 5, "most": 1 } } } }]),
            "node_inconsistent",
        ),
        (
            json!([{ "set": { "node": "a", "rect": { "x": 1 }, "to": { "light": {} } } }]),
            "node_has_no_rectangle",
        ),
        (
            json!([{ "add": { "node": "t", "is": { "table": {} } } }]),
            "node_incomplete",
        ),
        (
            json!([scene("s"), cube("q", "s"), { "place": { "node": "q", "at": {} } }]),
            "container_does_not_hold",
        ),
        (
            json!([scene("s"), inside("s", note("n"))]),
            "container_does_not_hold",
        ),
        (
            json!([{ "add": { "node": "q", "is": { "light": { "form": "sun" } } } }]),
            "container_does_not_hold",
        ),
    ] {
        assert_eq!(board.hand(ops.clone()).refused(), why, "{ops}");
    }
    let why = board.tries(
        By::hand(person(1)),
        1,
        &json!([text("a", "x"), connector("k", "k", "a")]),
    );
    assert!(why.unwrap_err().message.starts_with("Operation 2: "));
    assert_eq!(board.revision(), 1);
}

/// Whatever depends on what somebody drew is told, with the node it depends
/// on, and never refused: a refusal says nothing of a node.
#[test]
fn what_does_not_go_with_what_is_there_is_told_and_not_refused() {
    let group = |node: &str| json!({ "add": { "node": node, "is": { "group": {} } } });
    let set = |node: &str, is: Json| json!({ "set": { "node": node, "to": is } });
    let into = |node: &str, at: Json| json!({ "place": { "node": node, "at": at } });
    let mut board = Board::default();
    let slider = json!({ "label": "x", "least": 0, "most": 10, "value": 8 });
    let table = json!({ "columns": [{ "key": "c" }, { "key": "d" }], "sort_by": "d" });
    board
        .hand(json!([
            scene("yard"),
            inside("yard", group("g")),
            cube("q", "yard"),
            group("board"),
            inside("board", note("n")),
            note("a"),
            connector("k", "a", "n"),
            json!({ "add": { "node": "s", "is": { "slider": slider } } }),
            json!({ "add": { "node": "t", "is": { "table": table } } })
        ]))
        .applied();
    let without = |node: &str, what: &str| json!({ "set": { "node": node, "without": [what] } });
    let rect = json!({ "set": { "node": "g", "rect": { "x": 1 } } });
    for (ops, news) in [
        // It has nothing of that name, or cannot be without it.
        (json!([without("a", "title")]), vec![("a", "kind")]),
        (json!([without("a", "text")]), vec![("a", "text")]),
        (json!([without("t", "columns.d")]), vec![("t", "columns.d")]),
        // What is there says otherwise.
        (
            json!([set("s", json!({ "slider": { "most": 5, "label": "y" } }))]),
            vec![("s", "most")],
        ),
        (
            json!([set(
                "g",
                json!({ "group": { "layout": { "flow": "row" } } })
            )]),
            vec![("g", "layout")],
        ),
        (json!([rect]), vec![("g", "rect")]),
        // It is of a kind that is not held there, or in what does not hold it.
        (json!([into("q", json!({}))]), vec![("q", "kind")]),
        (
            json!([into("board", json!({ "inside": "g" }))]),
            vec![("g", "kind")],
        ),
        (json!([into("g", json!({}))]), vec![("g", "kind")]),
        (
            json!([into("a", json!({ "inside": "g" }))]),
            vec![("g", "kind")],
        ),
        (
            json!([inside("g", group("h")), inside("h", note("m"))]),
            vec![("g", "kind")],
        ),
        (
            json!([group("h"), into("q", json!({ "inside": "h" }))]),
            vec![("q", "kind")],
        ),
        (
            json!([inside(
                "g",
                json!({ "add": { "node": "h", "is": { "group": {} }, "rect": { "x": 1 } } })
            )]),
            vec![("g", "kind")],
        ),
        // It went with what the batch removes, which the batch does not say.
        (
            json!([{ "remove": "board" }, connector("l", "n", "a")]),
            vec![("n", "gone")],
        ),
        (
            json!([{ "remove": "a" }, set("k", json!({ "connector": { "label": "x" } }))]),
            vec![("k", "gone")],
        ),
    ] {
        for by in [By::hand(person(1)), By::aqua(person(1))] {
            assert_eq!(
                board.does(by, 1, ops.clone()).changed(),
                told(&news),
                "{ops}"
            );
        }
    }
    assert_eq!(board.revision(), 1);
}

#[test]
fn a_container_is_never_inside_itself_nor_a_chain_of_places_without_an_end() {
    let mut board = Board::default();
    let group = |node: &str| json!({ "add": { "node": node, "is": { "group": {} } } });
    board
        .hand(json!([
            group("g"),
            inside("g", group("h")),
            note("a"),
            note("b"),
            note("c")
        ]))
        .applied();
    let into = |node: &str, at: &str| json!({ "place": { "node": node, "at": { "inside": at } } });
    assert_eq!(
        board.hand(json!([into("g", "g")])).refused(),
        "inside_itself"
    );
    // That one is in the other is what somebody drew, unless the batch did.
    assert_eq!(
        board.hand(json!([into("g", "h")])).changed(),
        told(&[("h", "place")])
    );
    let own = json!([group("i"), inside("i", group("j")), into("i", "j")]);
    assert_eq!(board.hand(own).refused(), "inside_itself");
    let align = |node: &str, to: &str| json!({ "set": { "node": node, "align_to": { "node": to, "side": "below" } } });
    board
        .hand(json!([align("a", "b"), align("b", "c")]))
        .applied();
    assert_eq!(
        board.hand(json!([align("c", "a")])).changed(),
        told(&[("a", "align_to"), ("b", "align_to"), ("c", "align_to")])
    );
    let own = json!([note("d"), note("e"), align("d", "e"), align("e", "d")]);
    assert_eq!(board.hand(own).refused(), "chain_comes_back");
    let elsewhere = json!([inside("g", note("d")), align("d", "a")]);
    assert_eq!(
        board.hand(elsewhere).changed(),
        told(&[("g", "place"), ("a", "place")])
    );
    let own = json!([
        group("i"),
        inside("i", note("d")),
        note("e"),
        align("d", "e")
    ]);
    assert_eq!(board.hand(own).refused(), "not_side_by_side");
}

#[test]
fn a_node_goes_where_it_is_put_and_nobody_else_is_written_for_it() {
    let mut board = drawn();
    let order = |board: &Board| -> Vec<String> {
        board.doc.within(None).map(|it| it.id.to_string()).collect()
    };
    let place = |node: &str, at: Json| json!([{ "place": { "node": node, "at": at } }]);
    assert_eq!(order(&board), ["a", "b", "c"]);
    board.hand(place("c", json!({}))).applied();
    assert_eq!(order(&board), ["c", "a", "b"]);
    board.hand(place("c", json!({ "after": "a" }))).applied();
    assert_eq!(order(&board), ["a", "c", "b"]);
    assert_eq!((board.view("a").changed, board.view("b").changed), (1, 1));
    // Between two the same way over and over, until no number is left there.
    for nth in 0..80 {
        let mut op = note(&format!("n{nth}"));
        op["add"]["at"] = json!({ "after": "a" });
        board.hand(json!([op])).applied();
        assert_eq!(order(&board)[1], format!("n{nth}"));
    }
    assert_eq!(order(&board).len(), 83);
    // They were spread out by then, and that is nothing anyone wrote: a turn
    // that read before it writes still.
    assert!(board.aqua(3, json!([text("b", "x")])).applied().is_empty());
    let beside = place("a", json!({ "after": "gone" }));
    assert_eq!(board.hand(beside).changed(), told(&[("gone", "gone")]));
}

#[test]
fn a_node_that_is_after_one_somewhere_else_is_told_where_that_went() {
    let mut board = Board::default();
    let group = json!({ "add": { "node": "g", "is": { "group": {} } } });
    board.hand(json!([group, note("a"), note("b")])).applied();
    board
        .hand(json!([{ "place": { "node": "a", "at": { "inside": "g" } } }]))
        .applied();
    let after = json!([{ "place": { "node": "b", "at": { "after": "a" } } }]);
    assert_eq!(board.aqua(2, after).changed(), told(&[("a", "place")]));
}

/// Whoever adds something and says no place for it has it go last, whatever
/// others have put there since they read.
#[test]
fn a_node_with_no_place_said_goes_last_beside_what_others_added_since() {
    let mut board = Board::default();
    board.hand(json!([note("a")])).applied();
    board
        .does(By::hand(person(2)), 1, json!([note("theirs")]))
        .applied();
    board.aqua(1, json!([note("mine")])).applied();
    let order: Vec<_> = board.doc.within(None).map(|it| it.id.to_string()).collect();
    assert_eq!(order, ["a", "theirs", "mine"]);
    // After one that was put there since is another matter: it was not read.
    let mut after = note("last");
    after["add"]["at"] = json!({ "after": "theirs" });
    assert_eq!(
        board.aqua(1, json!([after])).changed(),
        told(&[("theirs", "there")])
    );
}

/// A row that says none of its cells is drawn empty, and whoever wrote it
/// believes that it is filled: OpenCode drops a name that it does not know from
/// what its model writes, and says nothing of it.
#[test]
fn a_row_without_cells_is_refused_and_says_what_is_missing() {
    let columns = json!([{ "key": "who" }, { "key": "why" }]);
    let table = |rows: Json| json!({ "add": { "node": "t", "is": { "table": { "columns": columns, "rows": rows } } } });
    let sets = |rows: Json| json!({ "set": { "node": "t", "to": { "table": { "rows": rows } } } });
    let mara = json!({ "key": "r1", "cells": ["Mara", "debts"] });
    let about = json!({ "key": "r2", "about": { "node": "n" } });
    let mut board = Board::default();
    board.hand(json!([note("n")])).applied();
    for ops in [
        json!([table(json!([mara, { "key": "r2" }]))]),
        json!([table(json!([mara, about]))]),
        // Of a table of its own, it is the same batch that says what is there.
        json!([table(json!([mara])), sets(json!([about]))]),
    ] {
        assert_eq!(board.hand(ops).refused(), "row_without_cells");
    }
    board.hand(json!([table(json!([mara]))])).applied();
    assert_eq!(
        board
            .hand(json!([sets(json!([{ "key": "r1" }]))]))
            .refused(),
        "row_without_cells"
    );
    // So is a new row of a table that is there, which whoever wrote it can mend.
    assert_eq!(
        board.hand(json!([sets(json!([about]))])).refused(),
        "row_without_cells"
    );
    // What it is about can be said of a row by itself, where that is there.
    let r1 = json!({ "key": "r1", "about": { "node": "n" } });
    board.hand(json!([sets(json!([r1]))])).applied();
    let t = board.doc.get(&id("t")).unwrap();
    assert_eq!(
        t.value("rows.r1").unwrap()["cells"],
        json!(["Mara", "debts"])
    );
    // A row may be empty for whoever says so.
    let empty = json!({ "key": "r2", "cells": [] });
    board.hand(json!([sets(json!([empty]))])).applied();
    // One that somebody took out is told as that, and not as one to fill.
    let gone = json!({ "set": { "node": "t", "without": ["rows.r2"] } });
    board.hand(json!([gone])).applied();
    let newer = board.hand(json!([sets(json!([about]))])).changed();
    assert_eq!(newer, told(&[("t", "rows.r2")]));
}

/// A table of a canvas from before that rule is changed like any other, with a
/// row of it that has none.
#[test]
fn a_table_with_a_row_from_before_is_still_changed() {
    let mut board = Board::default();
    board
        .hand(json!([note("n"), { "add": { "node": "t", "is": { "table": {
            "columns": [{ "key": "c" }], "rows": [{ "key": "r", "cells": ["1"] }] } } } }]))
        .applied();
    board.stored(|_, props| props.replace(r#""cells":["1"],"#, ""));
    assert_eq!(
        board.doc.get(&id("t")).unwrap().value("rows.r").unwrap(),
        &json!({ "key": "r" })
    );
    for to in [
        json!({ "name": "Costs" }),
        json!({ "to": { "table": { "rows": [{ "key": "r", "about": { "node": "n" } }] } } }),
        json!({ "to": { "table": { "rows": [{ "key": "r", "cells": ["2"] }] } } }),
    ] {
        let mut set = to;
        set["node"] = json!("t");
        board.hand(json!([{ "set": set }])).applied();
    }
}

/// A change that says nothing is refused, and is never called done: OpenCode
/// drops a name that it does not know from what its model writes, and what is
/// left may be the node alone.
#[test]
fn a_set_that_sets_nothing_is_refused_and_says_what_it_takes() {
    let mut board = Board::default();
    board
        .hand(json!([note("n"), { "add": { "node": "t", "is": { "table": {
            "columns": [{ "key": "c", "label": "Cost" }], "rows": [{ "key": "r", "cells": ["1"] }] } } } }]))
        .applied();
    let (at, before) = (board.revision(), board.timeless());
    let sets = |node: &str, says: Json| {
        let mut set = says;
        set["node"] = json!(node);
        json!({ "set": set })
    };
    let nothing = [
        sets("n", json!({})),
        sets("n", json!({ "to": { "note": {} } })),
        sets("n", json!({ "rect": {} })),
        sets("t", json!({ "to": { "table": { "rows": [] } } })),
        sets(
            "t",
            json!({ "to": { "table": { "rows": [], "columns": [] } } }),
        ),
        // What is there has that key, and nothing is said of it.
        sets(
            "t",
            json!({ "to": { "table": { "columns": [{ "key": "c" }] } } }),
        ),
    ];
    for set in &nothing {
        assert_eq!(
            board.hand(json!([set])).refused(),
            "set_changes_nothing",
            "{set}"
        );
        // Beside others it is refused too, and none of them is done.
        let beside = json!([note("m"), set]);
        assert_eq!(board.hand(beside).refused(), "set_changes_nothing", "{set}");
    }
    assert_eq!((board.revision(), board.timeless()), (at, before));
    let args = json!({ "thread": THREAD, "base": at, "ops": [note("m"), nothing[0]] });
    let batch = check::check(&prima::op::read(&args.to_string()).unwrap()).unwrap();
    let why = board
        .tries(By::hand(person(1)), at, &args["ops"])
        .unwrap_err();
    assert!(
        !batch.has_fills() && why.message.starts_with("Operation 2: "),
        "{why:?}"
    );
    for member in [
        "to", "name", "rect", "align_to", "locked", "hidden", "without",
    ] {
        assert!(why.message.contains(member), "{member}: {why:?}");
    }
    // A part is there by its file, and its name only says which it is.
    board.has_model("data/1.glb", &[(0, Some("base")), (1, Some("lid"))]);
    board
        .hand(json!([
            { "bring": { "asset": "one", "file": "data/1.glb", "seen": 1 } }, scene("yard"),
            inside("yard", json!({ "add": { "node": "m", "is": { "model": { "asset": "one" } } } })),
        ]))
        .applied();
    let parts = |part: Json| sets("m", json!({ "to": { "model": { "parts": [part] } } }));
    for part in [
        json!({ "node_index": 1 }),
        json!({ "node_index": 1, "part_name": "lid" }),
    ] {
        let why = board.hand(json!([parts(part.clone())])).refused();
        assert_eq!(why, "set_changes_nothing", "{part}");
    }
    for part in [
        json!({ "node_index": 1, "hidden": true }),
        json!({ "node_index": 0, "material": { "color": "#ffffff" } }),
        // What was hidden is shown again by saying so.
        json!({ "node_index": 1, "hidden": false }),
    ] {
        board.hand(json!([parts(part)])).applied();
    }
    // What says something is done, also where it is so already.
    for says in [
        json!({ "locked": false }),
        json!({ "without": ["name"] }),
        json!({ "name": "Costs" }),
        json!({ "rect": { "x": 1 } }),
        json!({ "to": { "table": { "columns": [{ "key": "new" }] } } }),
        json!({ "to": { "table": { "falling": false } } }),
        json!({ "to": { "table": { "columns": [{ "key": "c" }, { "key": "c2", "label": "D" }] } } }),
    ] {
        board.hand(json!([sets("t", says)])).applied();
    }
}
