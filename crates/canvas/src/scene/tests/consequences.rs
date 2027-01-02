// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a batch touches beside what it names: each by a hand and by a turn.

use serde_json::json;

use super::*;

fn model(node: &str, scene: &str, is: Json) -> Json {
    inside(
        scene,
        json!({ "add": { "node": node, "is": { "model": is } } }),
    )
}

fn recipe() -> Json {
    json!({
        "recipe": { "made_with": "sculta", "source": "plate()" },
        "params": [
            { "key": "gap", "label": "Gap", "value": 5, "least": 0, "most": 10 },
            { "key": "deep", "value": 2 }
        ]
    })
}

fn slider(node: &str, model: &str, param: &str) -> Json {
    json!({ "add": { "node": node, "is": { "slider": {
        "label": node, "moves": { "node": model, "param": param } } } } })
}

/// A scene with a model that a slider moves, on a board.
fn plate() -> Board {
    let mut board = Board::default();
    board
        .hand(json!([
            scene("yard"),
            model("plate", "yard", recipe()),
            slider("s", "plate", "gap")
        ]))
        .applied();
    board
}

#[test]
fn what_holds_on_to_a_node_goes_with_it_and_what_names_it_besides_is_cleared() {
    let mut board = Board::default();
    let table = json!({ "add": { "node": "t", "is": { "table": {
        "columns": [{ "key": "c" }],
        "rows": [{ "key": "r", "cells": ["x"], "about": { "node": "a" } }, { "key": "q", "cells": [], "about": { "node": "b" } }] } } } });
    let annotation = json!({ "add": { "node": "n", "is": { "annotation": {
        "about": { "node": "k" }, "text": "This one" } } } });
    let inspector = json!({ "add": { "node": "i", "is": { "inspector": { "of": "a" } } } });
    let below = json!({ "set": { "node": "b", "align_to": { "node": "a", "side": "below" } } });
    board
        .hand(json!([
            note("a"),
            note("b"),
            connector("k", "a", "b"),
            annotation,
            table,
            inspector,
            below
        ]))
        .applied();
    board.hand(json!([{ "remove": "a" }])).applied();
    // The connector goes with its end, and the annotation with the connector.
    for gone in ["a", "k", "n", "i"] {
        assert!(!board.has(gone), "{gone}");
    }
    assert_eq!(board.view("b").align_to, None);
    let t = board.doc.get(&id("t")).unwrap();
    assert_eq!(
        t.value("rows.r"),
        Some(&json!({ "key": "r", "cells": ["x"] }))
    );
    assert_eq!(t.value("rows.q").unwrap()["about"], json!({ "node": "b" }));
}

#[test]
fn a_scene_opens_at_its_own_camera_and_nowhere_once_that_is_gone() {
    let mut board = Board::default();
    let camera = |scene: &str| {
        inside(
            scene,
            json!({ "add": { "node": "cam", "is": { "camera": {
            "eye": { "x": 0, "y": 0, "z": 9 }, "looks_at": { "x": 0, "y": 0, "z": 0 } } } } }),
        )
    };
    let opens = |scene: &str, at: &str| json!({ "set": { "node": scene, "to": { "scene": { "opens_at": at } } } });
    board
        .hand(json!([
            scene("yard"),
            scene("other"),
            camera("yard"),
            cube("q", "yard")
        ]))
        .applied();
    assert_eq!(
        board.hand(json!([opens("yard", "q")])).changed(),
        told(&[("q", "kind")])
    );
    assert_eq!(
        board.hand(json!([opens("other", "cam")])).changed(),
        told(&[("cam", "place")])
    );
    board.hand(json!([opens("yard", "cam")])).applied();
    let away = json!([{ "place": { "node": "cam", "at": { "inside": "other" } } }]);
    assert_eq!(board.hand(away).changed(), told(&[("yard", "opens_at")]));
    board.hand(json!([{ "remove": "cam" }])).applied();
    assert!(
        board
            .doc
            .get(&id("yard"))
            .unwrap()
            .value("opens_at")
            .is_none()
    );
}

#[test]
fn a_parameter_that_is_taken_out_takes_its_controls_with_it() {
    let without = json!([{ "set": { "node": "plate", "without": ["params.gap"] } }]);
    let mut board = plate();
    board.hand(without.clone()).applied();
    assert!(!board.has("s"));
    // One under a newer control stands for a turn, and goes for a hand.
    let mut board = plate();
    let label = json!([{ "set": { "node": "s", "to": { "slider": { "label": "Newer" } } } }]);
    board.hand(label).applied();
    assert_eq!(
        board.aqua(1, without.clone()).changed(),
        told(&[("s", "label")])
    );
    let hand = board.does(By::hand(person(2)), 1, without.clone());
    assert_eq!(hand.applied(), told(&[("s", "label")]));
    // And under a locked one for nobody.
    let mut board = plate();
    board
        .hand(json!([{ "set": { "node": "s", "locked": true } }]))
        .applied();
    assert_eq!(
        board.hand(without.clone()).changed(),
        told(&[("s", "locked")])
    );
    assert_eq!(board.aqua(2, without).changed(), told(&[("s", "locked")]));
}

#[test]
fn a_control_moves_a_parameter_there_is() {
    let mut board = plate();
    let missing = |board: &mut Board, op: Json| board.hand(json!([op])).changed();
    assert_eq!(
        missing(&mut board, slider("x", "plate", "none")),
        told(&[("plate", "params.none")])
    );
    assert_eq!(
        missing(&mut board, slider("x", "yard", "gap")),
        told(&[("yard", "kind")])
    );
    let both = json!({ "add": { "node": "x", "is": { "slider": {
        "label": "x", "moves": { "node": "plate", "param": "gap" }, "value": 3 } } } });
    assert_eq!(board.hand(json!([both])).refused(), "node_inconsistent");
}

#[test]
fn a_container_with_something_newer_or_locked_deep_inside_stands_for_a_turn() {
    let group = |node: &str| json!({ "add": { "node": node, "is": { "group": {} } } });
    let drawn = || {
        let mut board = Board::default();
        board
            .hand(json!([
                group("g"),
                inside("g", group("h")),
                inside("h", note("n"))
            ]))
            .applied();
        board
    };
    let remove = json!([{ "remove": "g" }]);
    let mut board = drawn();
    board.hand(json!([text("n", "newer")])).applied();
    assert_eq!(
        board.aqua(1, remove.clone()).changed(),
        told(&[("n", "text")])
    );
    let hand = board.does(By::hand(person(2)), 1, remove.clone());
    assert_eq!(hand.applied(), told(&[("n", "text")]));
    assert_eq!(board.doc.len(), 0);
    let mut board = drawn();
    board
        .hand(json!([{ "set": { "node": "n", "locked": true } }]))
        .applied();
    for by in [By::hand(person(1)), By::aqua(person(1))] {
        assert_eq!(
            board.does(by, 2, remove.clone()).changed(),
            told(&[("n", "locked")])
        );
    }
    // What only stood by was written by nobody.
    let mut board = drawn();
    board.hand(json!([inside("h", note("m"))])).applied();
    assert_eq!(board.aqua(1, json!([{ "remove": "n" }])).applied(), []);
}

/// Two files of the same model: `lid` is one part's name in both, `foot` two
/// parts' in the new one, and `gone` is in the old alone.
fn files(board: &mut Board) {
    board.has_model(
        "data/1.glb",
        &[
            (0, Some("lid")),
            (2, Some("foot")),
            (3, Some("gone")),
            (4, None),
        ],
    );
    board.has_model(
        "data/2.glb",
        &[(1, Some("foot")), (2, Some("foot")), (7, Some("lid"))],
    );
}

fn bring(asset: &str, file: &str) -> Json {
    json!({ "bring": { "asset": asset, "file": file, "seen": 1 } })
}

fn shows(node: &str, asset: &str) -> Json {
    json!({ "set": { "node": node, "to": { "model": { "asset": asset } } } })
}

fn held() -> Board {
    let mut board = Board::default();
    files(&mut board);
    let hold =
        |part: u64| json!({ "node": "m", "node_index": part, "point": { "x": 1, "y": 2, "z": 3 } });
    let points = |node: &str, part: u64| {
        inside(
            "yard",
            json!({ "add": { "node": node, "is": { "annotation": { "about": hold(part), "text": "x" } } } }),
        )
    };
    board
        .hand(json!([
            scene("yard"), bring("one", "data/1.glb"),
            model("m", "yard", json!({ "asset": "one", "parts": [
                { "node_index": 0, "hidden": true }, { "node_index": 2, "hidden": true }, { "node_index": 4, "hidden": true }] })),
            points("lid", 0), points("foot", 2), points("nameless", 4),
            inside("yard", json!({ "add": { "node": "all", "is": { "annotation": { "about": { "node": "m" }, "text": "x" } } } })),
        ]))
        .applied();
    board
}

#[test]
fn an_asset_that_is_replaced_carries_over_what_its_names_say() {
    let mut board = held();
    // What fell is told to whoever did it, though nobody wrote it since.
    let fell = [
        ("m", "parts.2"),
        ("m", "parts.4"),
        ("foot", "about"),
        ("nameless", "about"),
    ];
    let swap = json!([bring("two", "data/2.glb"), shows("m", "two")]);
    assert_eq!(held().aqua(1, swap.clone()).applied(), told(&fell));
    let Ok(Outcome::Done(done)) = board.tries(By::hand(person(1)), 1, &swap) else {
        panic!("it is done")
    };
    assert!(done.replaced.iter().all(|it| it.at == 1));
    assert_eq!(board.hand(swap).applied(), told(&fell));
    let m = board.doc.get(&id("m")).unwrap();
    assert_eq!(
        m.props()["parts"],
        json!([{ "node_index": 7, "part_name": "lid", "hidden": true }])
    );
    let about = |node: &str| {
        board
            .doc
            .get(&id(node))
            .unwrap()
            .value("about")
            .unwrap()
            .clone()
    };
    let point = json!({ "x": 1, "y": 2, "z": 3 });
    assert_eq!(
        about("lid"),
        json!({ "node": "m", "node_index": 7, "part_name": "lid", "point": point })
    );
    // It falls back to the node: a place of the node's own space stands.
    for dropped in ["foot", "nameless"] {
        assert_eq!(
            about(dropped),
            json!({ "node": "m", "point": point }),
            "{dropped}"
        );
    }
    assert_eq!(board.view("all").changed, 1);
    // The same bytes under another name are the same parts.
    let mut board = held();
    board
        .hand(json!([bring("again", "data/1.glb"), shows("m", "again")]))
        .applied();
    assert_eq!(board.view("lid").changed, 1);
}

#[test]
fn an_asset_is_not_replaced_by_a_turn_under_a_newer_override_or_hold() {
    let swap = json!([bring("two", "data/2.glb"), shows("m", "two")]);
    let mut board = held();
    let hides = json!([{ "set": { "node": "m", "to": { "model": { "parts": [{ "node_index": 4, "hidden": false }] } } } }]);
    board.hand(hides).applied();
    assert_eq!(
        board.aqua(1, swap.clone()).changed(),
        told(&[("m", "parts.4")])
    );
    // What a hand writes over is told, and what fell with the file besides.
    assert_eq!(
        board.does(By::hand(person(2)), 1, swap.clone()).applied(),
        told(&[
            ("m", "parts.4"),
            ("m", "parts.2"),
            ("foot", "about"),
            ("nameless", "about")
        ])
    );
    let mut board = held();
    let elsewhere = json!([{ "set": { "node": "foot", "to": { "annotation": { "about": { "node": "m", "node_index": 3 } } } } }]);
    board.hand(elsewhere).applied();
    // Carried over or dropped, somebody wrote it since.
    assert_eq!(
        board.aqua(1, swap.clone()).changed(),
        told(&[("foot", "about")])
    );
    let words = json!([{ "set": { "node": "lid", "to": { "annotation": { "text": "newer" } } } }]);
    let mut board = held();
    board.hand(words).applied();
    board.aqua(1, swap).applied();
}

#[test]
fn a_part_an_asset_or_a_movement_is_named_only_where_it_is() {
    let mut board = held();
    let set = |is: Json| json!([{ "set": { "node": "m", "to": { "model": is } } }]);
    assert_eq!(
        board
            .hand(set(
                json!({ "parts": [{ "node_index": 9, "hidden": true }] })
            ))
            .changed(),
        told(&[("m", "parts.9")])
    );
    assert_eq!(
        board.hand(set(json!({ "plays": "run" }))).changed(),
        told(&[("m", "plays")])
    );
    assert_eq!(
        board.hand(set(json!({ "asset": "none" }))).changed(),
        told(&[("m", "asset")])
    );
    board.hand(set(json!({ "plays": "walk" }))).applied();
    let part = json!([{ "set": { "node": "all", "to": { "annotation": { "about": { "node": "m", "node_index": 9 } } } } }]);
    assert_eq!(board.hand(part).changed(), told(&[("m", "parts.9")]));
    assert_eq!(
        board.hand(json!([bring("one", "data/2.glb")])).refused(),
        "asset_name_taken"
    );
    board.hand(json!([bring("one", "data/1.glb")])).applied();
    // An image shows no model, and a model no picture.
    board.has_picture("data/p.png", 10, 10);
    let image = |asset: &str| json!({ "add": { "node": "p", "is": { "image": { "asset": asset, "says": "It" } } } });
    assert_eq!(
        board.hand(json!([image("one")])).changed(),
        told(&[("p", "asset")])
    );
    let shown = json!([bring("pic", "data/p.png"), shows("m", "pic")]);
    assert_eq!(board.hand(shown).refused(), "asset_of_another_kind");
    board
        .hand(json!([bring("pic", "data/p.png"), image("pic")]))
        .applied();
}

/// A model that is given another file, or none, keeps its movement only where
/// that is one of what it shows then. Its writer is told whose it was, and
/// says another or none with the file.
#[test]
fn a_movement_is_one_of_the_file_that_is_shown() {
    let mut board = Board::default();
    let lid = [(0, Some("lid"))];
    board.has_moving("data/1.glb", &lid, &["walk"]);
    board.has_moving("data/2.glb", &lid, &["run"]);
    board.has_moving("data/3.glb", &lid, &["run", "walk"]);
    let recipe = json!({ "made_with": "g", "source": "" });
    let is = json!({ "asset": "one", "plays": "walk", "recipe": recipe });
    let first = json!([
        scene("yard"),
        bring("one", "data/1.glb"),
        bring("two", "data/2.glb"),
        bring("three", "data/3.glb"),
        model("m", "yard", is)
    ]);
    let source = {
        let mut board = board.clone();
        let is = json!({ "recipe": recipe });
        let bare = json!([scene("yard"), model("m", "yard", is)]);
        board.hand(bare).applied();
        board.view("m").source.unwrap()
    };
    let mut first = first;
    first[4]["add"]["is"]["model"]["made_from"] = json!(source);
    board.does(By::hand(person(2)), 0, first).applied();
    let swap = |asset: &str, more: Json| {
        let mut set =
            json!({ "node": "m", "to": { "model": { "asset": asset, "made_from": source } } });
        set["to"]["model"]
            .as_object_mut()
            .unwrap()
            .extend(more["to"].as_object().cloned().unwrap_or_default());
        if let Some(without) = more.get("without") {
            set["without"] = without.clone();
        }
        json!([{ "set": set }])
    };
    let none = json!([{ "set": { "node": "m", "without": ["asset"] } }]);
    for ops in [swap("two", json!({})), none] {
        for by in [By::hand(person(1)), By::aqua(person(1))] {
            let Ok(Outcome::Changed { newer, .. }) = board.tries(by, 1, &ops) else {
                panic!("{ops} is not done")
            };
            let told = newer.iter().map(|it| (it.what.as_str(), it.at, it.by));
            let told: Vec<_> = told.collect();
            assert_eq!(told, [("plays", 1, By::hand(person(2)))], "{ops}");
        }
    }
    let plays = |ops: Json| {
        let mut board = board.clone();
        board.hand(ops).applied();
        let m = board.doc.get(&id("m")).unwrap();
        (
            m.text("asset").map(str::to_owned),
            m.text("plays").map(str::to_owned),
        )
    };
    let is = |asset: &str, plays: Option<&str>| (Some(asset.to_owned()), plays.map(str::to_owned));
    assert_eq!(plays(swap("three", json!({}))), is("three", Some("walk")));
    assert_eq!(
        plays(swap("two", json!({ "to": { "plays": "run" } }))),
        is("two", Some("run"))
    );
    assert_eq!(
        plays(swap("two", json!({ "without": ["plays"] }))),
        is("two", None)
    );
    let neither = json!([{ "set": { "node": "m", "without": ["asset", "plays"] } }]);
    assert_eq!(plays(neither), (None, None));
}

/// A part that somebody did something to since is not taken out by a turn that
/// had not read that, however its key is written: there is one way to.
#[test]
fn a_part_is_taken_out_by_the_one_way_it_is_written() {
    let mut board = held();
    let hides = json!([{ "set": { "node": "m", "to": { "model": { "parts": [{ "node_index": 4, "hidden": false }] } } } }]);
    board.hand(hides).applied();
    let before = board.timeless();
    let without = |parts: Json| json!([{ "set": { "node": "m", "without": parts } }]);
    for key in ["parts.04", "parts.+4", "parts.4.0"] {
        let refused = board.aqua(1, without(json!([key]))).refused();
        assert_eq!(refused, "part_unreadable", "{key}");
    }
    assert_eq!(
        board
            .hand(without(json!(["parts.4", "parts.04"])))
            .refused(),
        "part_unreadable"
    );
    assert_eq!(
        board.aqua(1, without(json!(["parts.4"]))).changed(),
        told(&[("m", "parts.4")])
    );
    assert_eq!(board.timeless(), before);
    board.aqua(2, without(json!(["parts.4"]))).applied();
    board.hand(json!([{ "undo": 3 }])).applied();
    assert_eq!(board.timeless(), before);
}

/// An image shows another picture once it is given one, as large as that is.
#[test]
fn an_image_shows_the_picture_it_is_given() {
    let mut board = Board::default();
    board.has_picture("data/small.png", 10, 10);
    board.has_picture("data/wide.png", 50, 20);
    let image =
        json!({ "add": { "node": "i", "is": { "image": { "asset": "small", "says": "A dot" } } } });
    board
        .hand(json!([bring("small", "data/small.png"), image]))
        .applied();
    assert_eq!(board.rect("i"), [0, 0, 10, 10]);
    let wide =
        json!({ "set": { "node": "i", "to": { "image": { "asset": "wide", "says": "A line" } } } });
    board
        .hand(json!([bring("wide", "data/wide.png"), wide]))
        .applied();
    let is = json!(board.view("i"))["is"]["image"].clone();
    assert_eq!(is, json!({ "asset": "wide", "says": "A line" }));
    assert_eq!(board.rect("i"), [0, 0, 50, 20]);
    board.hand(json!([{ "undo": 2 }])).applied();
    assert_eq!(board.rect("i"), [0, 0, 10, 10]);
}

/// A model with no file left has no parts to say anything of.
#[test]
fn a_model_without_its_file_lets_fall_what_was_said_of_its_parts() {
    let mut board = held();
    let recipe = json!({ "set": { "node": "m", "to": { "model": { "recipe": { "made_with": "g", "source": "" } } } } });
    board.hand(json!([recipe])).applied();
    let before = board.timeless();
    let without = json!([{ "set": { "node": "m", "without": ["asset"] } }]);
    let fell = told(&[
        ("m", "parts.0"),
        ("m", "parts.2"),
        ("m", "parts.4"),
        ("foot", "about"),
        ("lid", "about"),
        ("nameless", "about"),
    ]);
    assert_eq!(board.hand(without).applied(), fell);
    let m = board.doc.get(&id("m")).unwrap();
    assert_eq!((m.value("asset"), m.value("parts")), (None, None));
    board.hand(json!([{ "undo": 3 }])).applied();
    assert_eq!(board.timeless(), before);
}

/// A result fits its source, or it is not taken, whoever brings it.
#[test]
fn a_result_of_an_earlier_recipe_or_of_none_is_not_taken() {
    let mut board = plate();
    files(&mut board);
    let source = board.view("plate").source.unwrap();
    let result = |made_from: Option<&str>| {
        let mut is = json!({ "asset": "r1" });
        if let Some(made_from) = made_from {
            is["made_from"] = json!(made_from);
        }
        json!([bring("r1", "data/1.glb"), { "set": { "node": "plate", "to": { "model": is } } }])
    };
    let another = format!("sha256:{}", "0".repeat(64));
    for by in [By::hand(person(1)), By::aqua(person(1))] {
        for made_from in [None, Some(another.as_str())] {
            let came = board.does(by, 1, result(made_from));
            assert_eq!(came.changed(), told(&[("plate", "made_from")]));
        }
    }
    assert!(board.doc.assets.is_empty());
    // Somebody moved the slider while it ran.
    let gap = |value: i64| json!([{ "set": { "node": "plate", "to": { "model": { "params": [{ "key": "gap", "value": value }] } } } }]);
    board.hand(gap(7)).applied();
    assert_ne!(board.view("plate").source.as_deref(), Some(source.as_str()));
    assert_eq!(
        board.aqua(2, result(Some(&source))).changed(),
        told(&[("plate", "made_from")])
    );
    // What the batch takes back it does not say, and what it says last counts.
    let mut takes_back = result(Some(&source));
    let ops = takes_back.as_array_mut().unwrap();
    ops.push(json!({ "set": { "node": "plate", "without": ["made_from"] } }));
    let mut fits = plate();
    files(&mut fits);
    assert_eq!(
        fits.hand(takes_back).changed(),
        told(&[("plate", "made_from")])
    );
    let mut says_later = result(Some(&another));
    let ops = says_later.as_array_mut().unwrap();
    let says = json!({ "set": { "node": "plate", "to": { "model": { "made_from": source } } } });
    ops.push(says);
    fits.hand(says_later).applied();
    assert_eq!(fits.view("plate").stale, Some(false));
    // It is of that file, and no word of the one there is next.
    let next = json!([bring("r2", "data/2.glb"), shows("plate", "r2")]);
    assert_eq!(fits.hand(next).changed(), told(&[("plate", "made_from")]));
    // Undone, what was made from it fits again.
    board.hand(json!([{ "undo": 2 }])).applied();
    assert_eq!(board.view("plate").source.as_deref(), Some(source.as_str()));
    board.aqua(3, result(Some(&source))).applied();
    assert_eq!(board.view("plate").stale, Some(false));
    board.hand(gap(8)).applied();
    assert_eq!(board.view("plate").stale, Some(true));
    // What it is called and how far it goes is no part of what it is.
    board.hand(gap(5)).applied();
    let label = json!([{ "set": { "node": "plate", "to": { "model": { "params": [{ "key": "gap", "label": "Hole", "most": 99 }] } } } }]);
    board.hand(label).applied();
    assert_eq!(board.view("plate").stale, Some(false));
    // Without its recipe it is a model that still draws.
    board
        .hand(json!([{ "set": { "node": "plate", "without": ["recipe"] } }]))
        .applied();
    assert_eq!(
        (board.view("plate").source, board.view("plate").stale),
        (None, None)
    );
    board
        .hand(json!([bring("r2", "data/2.glb"), shows("plate", "r2")]))
        .applied();
}

#[test]
fn a_face_is_all_a_person_is_shown_and_not_what_it_says_now() {
    let mut board = plate();
    let face = |board: &Board| board.view("s").face.unwrap();
    let first = face(&board);
    let set =
        |is: Json| json!([{ "set": { "node": "plate", "to": { "model": { "params": [is] } } } }]);
    board
        .hand(set(json!({ "key": "gap", "value": 9 })))
        .applied();
    assert_eq!(face(&board), first);
    board
        .hand(set(json!({ "key": "gap", "label": "Depth" })))
        .applied();
    let second = face(&board);
    assert_ne!(second, first);
    // Whoever has the control on their screen hears that it is another.
    assert_eq!(board.view("s").changed, board.revision());
    board
        .hand(set(json!({ "key": "gap", "most": 20 })))
        .applied();
    assert_ne!(face(&board), second);
    // A button of the same name that is another has another.
    let button = json!({ "add": { "node": "b", "is": { "button": { "label": "Go" } } } });
    board.hand(json!([button.clone()])).applied();
    let was = board.view("b").face;
    board.hand(json!([{ "remove": "b" }])).applied();
    board.hand(json!([button])).applied();
    assert_ne!(board.view("b").face, was);
}

#[test]
fn a_measure_is_as_long_as_its_ends_are_apart_now() {
    let mut board = Board::default();
    let at = |node: &str, x: i64| json!({ "node": node, "point": { "x": x, "y": 0, "z": 0 } });
    let measure = |scene: &str, node: &str| {
        inside(
            scene,
            json!({ "add": { "node": node, "is": { "measure": { "from": at("a", 0), "to": at("b", 0) } } } }),
        )
    };
    let pose = |node: &str, x: i64, y: i64| {
        let kind = if node == "g" { "group" } else { "solid" };
        json!({ "set": { "node": node, "to": { kind: { "pose": { "at": { "x": x, "y": y, "z": 0 } } } } } })
    };
    let group = inside(
        "yard",
        json!({ "add": { "node": "g", "is": { "group": {} } } }),
    );
    board
        .hand(json!([
            scene("yard"),
            group,
            cube("a", "yard"),
            cube("b", "g"),
            measure("yard", "len")
        ]))
        .applied();
    assert_eq!(board.view("len").length, Some(0));
    board.hand(json!([pose("b", 3_000, 0)])).applied();
    board.hand(json!([pose("g", 0, 4_000)])).applied();
    // What it holds moved with what that is in.
    assert_eq!(
        (board.view("len").length, board.view("len").changed),
        (Some(5_000), 3)
    );
    let along = json!([{ "set": { "node": "len", "to": { "measure": { "along": "y" } } } }]);
    board.hand(along).applied();
    assert_eq!(board.view("len").length, Some(4_000));
    let elsewhere = json!([scene("other"), measure("other", "far")]);
    assert_eq!(
        board.hand(elsewhere).changed(),
        told(&[("a", "place"), ("b", "place")])
    );
    let no_point = inside(
        "yard",
        json!({ "add": { "node": "n", "is": { "measure": {
        "from": { "node": "a" }, "to": at("b", 0) } } } }),
    );
    assert_eq!(board.hand(json!([no_point])).refused(), "node_incomplete");
}

#[test]
fn a_shape_is_the_same_whatever_it_looks_like_and_wherever_it_is() {
    let mut board = Board::default();
    board
        .hand(json!([scene("yard"), cube("q", "yard")]))
        .applied();
    let geometry = |board: &Board| board.view("q").geometry.unwrap();
    let first = geometry(&board);
    let set = |is: Json| json!([{ "set": { "node": "q", "to": { "solid": is } } }]);
    board
        .hand(set(
            json!({ "pose": { "scale": 2_000 }, "material": { "color": "red" } }),
        ))
        .applied();
    assert_eq!(geometry(&board), first);
    board
        .hand(set(
            json!({ "size": { "x": 1_000, "y": 1_000, "z": 2_000 } }),
        ))
        .applied();
    assert_ne!(geometry(&board), first);
}
