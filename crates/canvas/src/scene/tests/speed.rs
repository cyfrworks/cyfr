// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the longest batches there are take. Everything else that writes in the
//! home waits for them, so none goes over what is there again for each thing
//! it does, and what takes long to work out is worked out before.

use std::time::{Duration, Instant};

use serde_json::json;

use super::*;
use crate::scene::doc::{GONE_OVER, Node, Weight};
use crate::scene::voxels::WORKED_OUT;

const GROUPS: usize = 10;
const INSIDE: usize = 498;

/// A canvas as full as it gets, all of it inside `all`: in each of its groups
/// as many as `node` makes, by the group and by which it is there.
fn full(node: impl Fn(usize, usize) -> Json) -> Board {
    let group = |node: &str| json!({ "add": { "node": node, "is": { "group": { "layout": { "flow": "row" } } } } });
    let mut board = Board::default();
    board.hand(json!([group("all"), note("z")])).applied();
    for nth in 0..GROUPS {
        let within = format!("g{nth}");
        board.hand(json!([inside("all", group(&within))])).applied();
        let ops: Vec<Json> = (0..INSIDE)
            .map(|at| inside(&within, node(nth, at)))
            .collect();
        for ops in ops.chunks(200) {
            board.hand(json!(ops)).applied();
        }
    }
    board
}

fn name(group: usize, nth: usize) -> String {
    format!("n{group}_{nth:03}")
}

/// The same, each held by the one after it.
fn chained(node: impl Fn(&str, &str) -> Json) -> Board {
    full(|group, nth| {
        let before = if nth == 0 {
            "z".to_owned()
        } else {
            name(group, nth - 1)
        };
        node(&name(group, nth), &before)
    })
}

/// How long `ops` take on `board`, the least of a few times.
fn takes(board: &Board, ops: &Json) -> Duration {
    let tries = (0..3).map(|_| {
        let began = Instant::now();
        let came = board.tries(By::hand(person(1)), board.revision(), ops);
        let took = began.elapsed();
        drop(came.unwrap());
        took
    });
    tries.min().unwrap()
}

fn undo(revision: u64) -> Json {
    json!([{ "undo": revision }])
}

/// `ops`, and what undoes them.
fn both(what: &str, board: &mut Board, ops: Json) -> Vec<(String, Duration)> {
    let does = takes(board, &ops);
    board.hand(ops).applied();
    let undoes = takes(board, &undo(board.revision()));
    vec![(what.to_owned(), does), (format!("{what}, undone"), undoes)]
}

/// A thing of as many blocks as one says, which all but the last leave whole
/// and the last takes away: it is as long to work out as one gets, and adds
/// nothing to what its scene may hold.
fn dense(node: &str) -> Json {
    let far = json!({ "x": 63, "y": 255, "z": 255 });
    let fill = |nth: usize| {
        let mut fill = json!({ "from": { "x": 0, "y": 0, "z": 0 }, "to": far });
        if nth < 299 {
            fill["block"] = json!("a");
        }
        fill
    };
    let fills: Vec<Json> = (0..300).map(fill).collect();
    json!({ "add": { "node": node, "is": { "voxels": {
        "edge": 1_000, "blocks": [{ "key": "a" }], "fills": fills } } } })
}

fn voxels(count: usize) -> Board {
    let mut board = Board::default();
    board.hand(json!([scene("yard")])).applied();
    for nth in 0..count {
        board
            .hand(json!([inside("yard", dense(&format!("v{nth}")))]))
            .applied();
    }
    board
}

fn tables(count: usize) -> Board {
    let mut board = Board::default();
    board.hand(json!([scene("z")])).applied();
    let rows: Vec<Json> = (0..200)
        .map(|nth| json!({ "key": format!("r{nth}") }))
        .collect();
    let table = |nth: usize| json!({ "add": { "node": format!("t{nth}"), "is": { "table": { "columns": [{ "key": "c" }], "rows": rows } } } });
    for from in (0..count).step_by(16) {
        let ops: Vec<Json> = (from..count.min(from + 16)).map(table).collect();
        board.hand(json!(ops)).applied();
    }
    board
}

/// As many annotations as a canvas has room for, each of a part of one model
/// that has two files to show.
fn annotated() -> Board {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid"))]);
    board.has_model("data/2.glb", &[(1, Some("lid"))]);
    let model = json!({ "add": { "node": "m", "is": { "model": { "asset": "one" } } } });
    let bring =
        |asset: &str, file: &str| json!({ "bring": { "asset": asset, "file": file, "seen": 1 } });
    let first = json!([
        bring("one", "data/1.glb"),
        bring("two", "data/2.glb"),
        scene("yard"),
        inside("yard", model)
    ]);
    board.hand(first).applied();
    for group in 0..GROUPS {
        let within = format!("g{group}");
        board
            .hand(json!([{ "add": { "node": within, "is": { "group": {} } } }]))
            .applied();
        let about = json!({ "node": "m", "node_index": 0 });
        let points = |nth: usize| {
            inside(
                &within,
                json!({ "add": { "node": name(group, nth), "is": { "annotation": {
            "about": about, "text": "x" } } } }),
            )
        };
        let ops: Vec<Json> = (0..INSIDE).map(points).collect();
        for ops in ops.chunks(200) {
            board.hand(json!(ops)).applied();
        }
    }
    board
}

/// What a shape leaves standing is worked out from what a batch gives before
/// it is done, and kept with whatever undoes it: no transaction waits for it.
#[test]
fn a_shape_is_worked_out_once_and_never_to_undo_anything() {
    let mut board = voxels(2);
    // What is remembered of what was undone is no part of any shape.
    let shape = |node: &Node| Weight {
        bytes: 0,
        ..node.weight
    };
    let weighs = |board: &Board| {
        let weights = ["v0", "v1"].map(|it| shape(board.doc.get(&id(it)).unwrap()));
        assert!(weights.iter().all(|it| it.memory > 0));
        weights
    };
    let fill = json!({ "from": { "x": 0, "y": 0, "z": 0 }, "to": { "x": 1, "y": 0, "z": 0 }, "block": "a" });
    let fills =
        |node: &str| json!({ "set": { "node": node, "to": { "voxels": { "fills": [fill] } } } });
    let without = |node: &str| json!({ "set": { "node": node, "without": ["fills"] } });
    let name = |node: &str| json!({ "set": { "node": node, "name": "Block" } });
    for (ops, once) in [
        (json!([{ "remove": "yard" }]), 0),
        (json!([without("v0"), without("v1")]), 0),
        (json!([fills("v0"), name("v1")]), 1),
        (json!([fills("v0"), without("v0"), { "remove": "v0" }]), 1),
        (json!([fills("v0"), { "remove": "yard" }]), 1),
        (json!([name("v0"), { "remove": "v1" }]), 0),
    ] {
        let (before, at) = (weighs(&board), board.revision());
        WORKED_OUT.set(0);
        board.hand(ops.clone()).applied();
        assert_eq!(WORKED_OUT.get(), once, "{ops}");
        let after = board.doc.clone();
        WORKED_OUT.set(0);
        board.hand(undo(at + 1)).applied();
        assert_eq!(weighs(&board), before, "{ops}");
        // And so is what undoes that, and what undoes it once more.
        board.hand(undo(at + 2)).applied();
        assert!(board.doc.nodes().map(shape).eq(after.nodes().map(shape)));
        board.hand(undo(at + 3)).applied();
        assert_eq!(WORKED_OUT.get(), 0, "{ops}");
        assert_eq!(weighs(&board), before, "{ops}");
    }
}

/// How much there is to work out is told before any of it is: as much as the
/// largest shape of one takes, however many shapes it is of.
#[test]
fn a_batch_fills_no_more_than_one_shape_ever_does() {
    let mut board = Board::default();
    board.hand(json!([scene("yard")])).applied();
    let two = ["a", "b"].map(|node| inside("yard", dense(node)));
    WORKED_OUT.set(0);
    assert_eq!(board.hand(json!(two)).refused(), "fills_too_much");
    assert_eq!(WORKED_OUT.get(), 0);
    for shape in two {
        board.hand(json!([shape])).applied();
    }
    assert_eq!(WORKED_OUT.get(), 2);
    let far = json!({ "x": 15, "y": 15, "z": 15 });
    let fill = json!({ "from": { "x": 0, "y": 0, "z": 0 }, "to": far, "block": "a" });
    let small = |nth: usize| {
        let shape = json!({ "edge": 1_000, "blocks": [{ "key": "a" }], "fills": [fill] });
        let add = json!({ "add": { "node": format!("s{nth}"), "is": { "voxels": shape } } });
        inside("yard", add)
    };
    board.hand((0..200).map(small).collect()).applied();
}

/// However many nodes and however many properties a batch is of, or an undo,
/// all of it is gone over a few times, and each node is copied once.
#[test]
fn a_batch_is_gone_over_as_often_however_much_it_does() {
    let does = |board: &Board, ops: &Json| {
        GONE_OVER.set(0);
        let Ok(Outcome::Done(mut done)) = board.tries(By::hand(person(1)), board.revision(), ops)
        else {
            panic!("{ops}")
        };
        let gone_over = GONE_OVER.get();
        // Each change it could take back, of which there is one a node.
        assert_eq!(done.doc.mark(), done.touched.len(), "{ops}");
        gone_over
    };
    let both = |mut board: Board, ops: Json| {
        let first = does(&board, &ops);
        board.hand(ops).applied();
        [first, does(&board, &undo(board.revision()))]
    };
    let grouped = |count: usize| {
        let mut board = Board::default();
        board
            .hand(json!([{ "add": { "node": "all", "is": { "group": {} } } }]))
            .applied();
        let ops: Vec<Json> = (0..count)
            .map(|nth| inside("all", note(&format!("n{nth}"))))
            .collect();
        board.hand(json!(ops)).applied();
        both(board, json!([{ "remove": "all" }]))
    };
    assert_eq!(grouped(2), grouped(200));
    let taken_out = |count: usize| {
        let ops = (0..count)
            .map(|nth| json!({ "set": { "node": format!("t{nth}"), "without": ["rows"] } }));
        both(tables(count), ops.collect())
    };
    assert_eq!(taken_out(1), taken_out(4));
}

/// Two models of as many parts as a file has, whose names come to as much as
/// they may, and one thing that is tied to a part of the one that is shown.
fn named_at_length() -> Board {
    let names: Vec<String> = (0..4_096).map(|nth| format!("{nth:-<64}")).collect();
    let parts = names
        .iter()
        .zip(0..)
        .map(|(name, nth)| (nth, Some(name.as_str())));
    let parts: Vec<(u64, Option<&str>)> = parts.collect();
    let mut board = Board::default();
    board.has_model("data/1.glb", &parts);
    board.has_model("data/2.glb", &parts);
    let bring =
        |asset: &str, file: &str| json!({ "bring": { "asset": asset, "file": file, "seen": 1 } });
    let model = json!({ "add": { "node": "m", "is": { "model": { "asset": "one" } } } });
    let about = json!({ "about": { "node": "m", "node_index": 0 }, "text": "x" });
    let first = json!([
        bring("one", "data/1.glb"),
        bring("two", "data/2.glb"),
        scene("yard"),
        inside("yard", model),
        inside(
            "yard",
            json!({ "add": { "node": "x", "is": { "annotation": about } } })
        )
    ]);
    board.hand(first).applied();
    board
}

/// Tables whose every row is about one note, and a batch that writes each of
/// those rows, the last first, and then removes the note, which clears them
/// all: what undoes it finds each row twice, in the other order.
fn cleared_backwards() -> (Board, Json) {
    let key = |nth: usize| format!("r{nth:03}");
    let mut board = Board::default();
    board.hand(json!([note("about")])).applied();
    let rows: Vec<Json> = (0..200)
        .map(|nth| json!({ "key": key(nth), "about": { "node": "about" } }))
        .collect();
    let tables: Vec<String> = (0..36).map(|nth| format!("t{nth:02}")).collect();
    for table in &tables {
        let is = json!({ "table": { "columns": [{ "key": "c" }], "rows": rows } });
        board
            .hand(json!([{ "add": { "node": table, "is": is } }]))
            .applied();
    }
    let rows: Vec<Json> = (0..200)
        .rev()
        .map(|nth| json!({ "key": key(nth) }))
        .collect();
    let writes = tables.iter().rev();
    let writes = writes
        .map(|table| json!({ "set": { "node": table, "to": { "table": { "rows": rows } } } }));
    let ops = writes.chain([json!({ "remove": "about" })]).collect();
    (board, ops)
}

/// It says nothing of a build that is not optimised, or of a machine that is
/// busy, so it runs when asked: `CARGO_PROFILE_TEST_OPT_LEVEL=3 cargo test -p
/// canvas --lib speed -- --ignored --nocapture`.
#[test]
#[ignore = "a speed is of an optimised build on a machine that is not busy"]
fn the_longest_batches_are_done_in_time() {
    let mut took = Vec::new();
    let away = || json!([{ "remove": "all" }]);
    let mut notes = full(|group, nth| note(&name(group, nth)));
    let mut taken = notes.clone();
    took.extend(both("5,000 notes removed", &mut notes, away()));
    taken.hand(away()).applied();
    let at = taken.revision();
    taken.hand(json!([note("all"), note("b")])).applied();
    let left = takes(&taken, &undo(at));
    took.push(("5,000 notes whose name is taken, undone".to_owned(), left));
    let beside = |node: &str, before: &str| {
        let mut one = note(node);
        if before != "z" {
            one["add"]["align_to"] = json!({ "node": before, "side": "below" });
        }
        one
    };
    let mut aligned = chained(beside);
    took.extend(both("5,000 aligned notes removed", &mut aligned, away()));
    let mut connectors = chained(|node, before| connector(node, before, "z"));
    took.extend(both("5,000 connectors removed", &mut connectors, away()));

    let of_each = |kind: &str, count: usize, what: &str| -> Json {
        let each = (0..count).map(|nth| format!("{kind}{nth}"));
        each.map(|node| json!({ "set": { "node": node, "without": [what] } }))
            .collect()
    };
    let mut blocks = voxels(190);
    let mut cleared = blocks.clone();
    let yard = json!([{ "remove": "yard" }]);
    took.extend(both("190 dense voxels removed", &mut blocks, yard));
    let fills = of_each("v", 190, "fills");
    took.extend(both("190 dense voxels cleared", &mut cleared, fills));
    let rows = of_each("t", 100, "rows");
    took.extend(both("20,000 rows taken out", &mut tables(100), rows));

    let shows =
        |asset: &str| json!({ "set": { "node": "m", "to": { "model": { "asset": asset } } } });
    let mut board = annotated();
    let two = json!([shows("two")]);
    took.extend(both("5,000 annotations carried over", &mut board, two));
    // Over and over, that is more than one batch does.
    let ops = (0..256).map(|nth| shows(["one", "two"][nth % 2]));
    let ops = ops.collect();
    let began = Instant::now();
    let refused = board.hand(ops).refused();
    took.push((format!("the same 256 times, {refused}"), began.elapsed()));

    let mut board = named_at_length();
    let ops = (0..256).map(|nth| shows(["two", "one"][nth % 2])).collect();
    took.extend(both("4,096 names carried over 256 times", &mut board, ops));
    let (mut board, ops) = cleared_backwards();
    took.extend(both("7,200 rows written and cleared", &mut board, ops));

    for (what, took) in &took {
        println!("took {:>8.1} ms: {what}", took.as_secs_f64() * 1e3);
    }
    // What one write of the home's rows has, whatever else it does.
    let most = Duration::from_millis(250);
    assert!(took.iter().all(|(_, it)| *it < most));
}
