// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is so after any batches at all.

use proptest::prelude::*;
use serde_json::json;

use super::*;
use crate::changes::change;
use crate::scene::bounds as limits;
use crate::scene::undo::Put;
use crate::scene::{kinds, layout};
use crate::tables::LogRow;

/// A node by its place among those there are of a sort, which is only known
/// once the batches before it were done: `@any:3`, `@model:0`. One in twelve
/// is somebody's guess.
fn a(sort: &'static str) -> impl Strategy<Value = String> {
    (0u32..12, 0usize..40).prop_map(move |(guess, nth)| {
        let sort = if guess == 0 { "any" } else { sort };
        format!("@{sort}:{nth}")
    })
}

fn is_of(node: &crate::scene::doc::Node, sort: &str, in_scene: bool) -> bool {
    match sort {
        "board" => !in_scene,
        "space" => in_scene,
        "holds" => matches!(kinds::word(node.kind), "group" | "card") && !in_scene,
        "any" => true,
        kind => kinds::word(node.kind) == kind,
    }
}

/// `op` with each `@sort:nth` as the node it names on `board`.
fn named(board: &Board, op: &Json) -> Json {
    match op {
        Json::String(text) => {
            let Some((sort, nth)) = text.strip_prefix('@').and_then(|it| it.split_once(':')) else {
                return op.clone();
            };
            let of = board.doc.nodes();
            let of = of.filter(|node| is_of(node, sort, board.doc.is_in_scene(&node.id)));
            let of: Vec<_> = of.map(|node| node.id.to_string()).collect();
            let nth: usize = nth.parse().unwrap();
            json!(of.get(nth % of.len().max(1)).map_or("none", String::as_str))
        }
        Json::Array(items) => items.iter().map(|it| named(board, it)).collect(),
        Json::Object(held) => held
            .iter()
            .map(|(name, it)| (name.clone(), named(board, it)))
            .collect(),
        _ => op.clone(),
    }
}

fn hold(sort: &'static str) -> impl Strategy<Value = Json> {
    prop_oneof![
        a(sort).prop_map(|node| json!({ "node": node })),
        (a("model"), 0u64..3).prop_map(|(node, part)| json!({ "node": node, "node_index": part })),
    ]
}

fn param() -> impl Strategy<Value = &'static str> {
    prop::sample::select(&["p", "q"][..])
}

fn layout() -> impl Strategy<Value = Json> {
    let flow = prop::sample::select(&["free", "stack", "row", "grid"][..]);
    let line_up = prop::sample::select(&["start", "center", "end", "stretch"][..]);
    (flow, line_up, 0u64..40)
        .prop_map(|(flow, line_up, gap)| json!({ "flow": flow, "line_up": line_up, "gap": gap }))
}

/// A kind the board holds.
fn flat() -> impl Strategy<Value = Json> {
    prop_oneof![
        2 => "[a-z\u{4e00} \n]{0,40}".prop_map(|text| json!({ "note": { "text": text } })),
        1 => "[a-z\u{4e00} \n]{0,400}".prop_map(|text| json!({ "markdown": { "text": text } })),
        3 => layout().prop_map(|layout| json!({ "group": { "layout": layout } })),
        1 => layout().prop_map(|layout| json!({ "card": { "title": "Card", "layout": layout } })),
        3 => (hold("any"), hold("any")).prop_map(|(from, to)| json!({ "connector": { "from": from, "to": to } })),
        1 => hold("any").prop_map(|about| json!({ "annotation": { "about": about, "text": "x" } })),
        2 => (hold("any"), param()).prop_map(|(about, key)| json!({ "table": {
            "columns": [{ "key": "c" }], "rows": [{ "key": key, "about": about }, { "key": "z" }] } })),
        3 => (a("model"), param()).prop_map(|(node, param)| json!({ "slider": {
            "label": "s", "moves": { "node": node, "param": param } } })),
        1 => a("any").prop_map(|of| json!({ "inspector": { "of": of } })),
        1 => Just(json!({ "scene": {} })),
    ]
}

fn model() -> impl Strategy<Value = Json> {
    let asset = prop::sample::select(&["one", "two"][..]);
    (asset, any::<bool>()).prop_map(|(asset, parts)| {
        let parts = if parts {
            json!([{ "node_index": 0, "hidden": true }])
        } else {
            json!([])
        };
        json!({ "model": { "asset": asset, "parts": parts,
            "params": [{ "key": "p", "value": 1 }, { "key": "q", "value": 2 }] } })
    })
}

/// A kind a scene holds.
fn solid() -> impl Strategy<Value = Json> {
    let end =
        || a("space").prop_map(|node| json!({ "node": node, "point": { "x": 1, "y": 2, "z": 3 } }));
    prop_oneof![
        3 => model(),
        1 => Just(json!({ "group": {} })),
        1 => Just(json!({ "solid": { "form": "wedge", "size": { "x": 1, "y": 1, "z": 1 } } })),
        1 => hold("model").prop_map(|about| json!({ "annotation": { "about": about, "text": "x" } })),
        1 => (end(), end()).prop_map(|(from, to)| json!({ "measure": { "from": from, "to": to } })),
    ]
}

fn set(
    node: impl Strategy<Value = String>,
    with: impl Strategy<Value = Json>,
) -> impl Strategy<Value = Json> {
    (node, with).prop_map(|(node, mut with)| {
        with["node"] = json!(node);
        json!({ "set": with })
    })
}

fn op() -> impl Strategy<Value = Json> {
    let new = || (0u32..60).prop_map(|nth| format!("n{nth}"));
    let within = |sort: &'static str| prop::option::weighted(0.6, a(sort));
    let side = prop::sample::select(&["above", "below", "left_of", "right_of", "over"][..]);
    let add = |node: String, inside: Option<String>, is: Json| {
        let mut op = json!({ "add": { "node": node, "is": is } });
        if let Some(inside) = inside {
            op["add"]["at"] = json!({ "inside": inside });
        }
        op
    };
    prop_oneof![
        8 => (new(), within("holds"), flat()).prop_map(move |(node, inside, is)| add(node, inside, is)),
        5 => (new(), a("scene"), solid()).prop_map(move |(node, inside, is)| add(node, Some(inside), is)),
        3 => set(a("model"), model().prop_map(|to| json!({ "to": to }))),
        2 => set(a("group"), layout().prop_map(|it| json!({ "to": { "group": { "layout": it } } }))),
        1 => set(a("note"), "[a-z]{0,9}".prop_map(|text| json!({ "to": { "note": { "text": text } } }))),
        2 => set(a("board"), (a("board"), side).prop_map(|(node, side)| json!({ "align_to": { "node": node, "side": side } }))),
        2 => set(a("board"), (-400i64..400, 1u64..400).prop_map(|(x, w)| json!({ "rect": { "x": x, "w": w } }))),
        2 => set(a("model"), param().prop_map(|param| json!({ "without": [format!("params.{param}")] }))),
        1 => set(a("model"), param().prop_map(|param| json!({ "to": { "model": { "params": [{ "key": param, "value": 7 }] } } }))),
        1 => set(a("model"), (0u64..3).prop_map(|part| json!({ "to": { "model": { "parts": [{ "node_index": part, "hidden": true }] } } }))),
        1 => set(a("board"), Just(json!({ "without": ["align_to"] }))),
        1 => set(a("connector"), hold("any").prop_map(|from| json!({ "to": { "connector": { "from": from } } }))),
        1 => set(a("annotation"), hold("model").prop_map(|about| json!({ "to": { "annotation": { "about": about } } }))),
        1 => set(a("slider"), (a("model"), param()).prop_map(|(node, param)| json!({ "to": { "slider": {
            "moves": { "node": node, "param": param } } } }))),
        1 => set(a("any"), prop::bool::weighted(0.3).prop_map(|locked| json!({ "locked": locked }))),
        3 => (a("board"), within("holds")).prop_map(|(node, inside)| {
            let at = inside.map_or(json!({}), |inside| json!({ "inside": inside }));
            json!({ "place": { "node": node, "at": at } })
        }),
        1 => (a("board"), a("board")).prop_map(|(node, after)| json!({ "place": { "node": node, "at": { "after": after } } })),
        3 => a("any").prop_map(|node| json!({ "remove": node })),
    ]
}

/// One batch: by a hand or a turn, from so many revisions ago.
fn batches() -> impl Strategy<Value = Vec<(bool, u64, Vec<Json>)>> {
    let back = prop_oneof![4 => Just(0u64), 1 => 1u64..4];
    let batch = (any::<bool>(), back, prop::collection::vec(op(), 1..4));
    prop::collection::vec(batch, 1..24)
}

/// A canvas that has both models in some history of its own, so that each
/// name of a part is met.
fn begun() -> Board {
    let mut board = Board::default();
    board.has_model(
        "data/1.glb",
        &[(0, Some("lid")), (1, Some("foot")), (2, None)],
    );
    board.has_model("data/2.glb", &[(0, Some("foot")), (3, Some("lid"))]);
    board
        .hand(json!([
            { "bring": { "asset": "one", "file": "data/1.glb", "seen": 1 } },
            { "bring": { "asset": "two", "file": "data/2.glb", "seen": 1 } },
            scene("a"), inside("a", json!({ "add": { "node": "b", "is": { "model": { "asset": "one",
                "params": [{ "key": "p", "value": 1 }] } } } })),
            json!({ "add": { "node": "c", "is": { "group": {} } } }),
        ]))
        .applied();
    board
}

/// Every name names something, nothing is inside itself, no bound is passed,
/// and everything is where laying it all out anew puts it.
fn is_whole(board: &Board) -> Result<(), TestCaseError> {
    let doc = &board.doc;
    for node in doc.nodes() {
        for (what, value) in kinds::each(node.props()) {
            if let Some(holding) = kinds::holding(&what, value) {
                let held = doc.get(&id(holding.node));
                prop_assert!(held.is_some(), "{} {what}", node.id);
                if let Some(param) = holding.param {
                    let param = format!("params.{param}");
                    prop_assert!(held.unwrap().value(&param).is_some());
                }
                if let Some(part) = holding.part {
                    let asset = held.unwrap().text("asset").unwrap();
                    prop_assert!(doc.assets[asset].parts.has(part), "{} {what}", node.id);
                }
            }
            for asset in kinds::assets(&what, value) {
                prop_assert!(doc.assets.contains_key(asset));
            }
            prop_assert!(
                node.mark(&what)
                    .is_some_and(|it| it.at <= doc.revision && it.made <= it.at)
            );
        }
        let above: Vec<_> = doc.above(&node.id).map(|it| it.id.clone()).collect();
        prop_assert!(!above.contains(&node.id) && above.len() <= limits::MAX_DEPTH);
        prop_assert!(node.inside.as_ref().is_none_or(|it| doc.has(it)));
        prop_assert!(node.changed <= doc.revision && node.made <= node.changed);
        prop_assert!(view::longest(doc, node) <= limits::MAX_NODE);
        let assets = node
            .assets
            .iter()
            .map(|it| view::bytes(&doc.assets[it].wire()) + 1);
        let beside = node.weight.bytes as usize + assets.sum::<usize>() + limits::TOLD_BESIDE;
        prop_assert!(view::longest(doc, node) <= beside);
        let told = serde_json::to_string(&view::view(doc, node).unwrap()).unwrap();
        prop_assert!(told.len() <= view::longest(doc, node));
        prop_assert_eq!(
            node.placed.is_some(),
            !doc.is_in_scene(&node.id),
            "{}",
            node.id
        );
    }
    let nodes = doc.nodes().cloned().map(|mut node| {
        node.placed = None;
        node
    });
    let mut anew = Doc::new(
        doc.revision,
        nodes.collect::<Vec<_>>(),
        doc.assets.values().cloned(),
    );
    let all = anew.nodes().map(|it| it.id.clone()).collect();
    layout::lay(&mut anew, &all);
    for (one, other) in doc.nodes().zip(anew.nodes()) {
        prop_assert_eq!(&one.placed, &other.placed, "{}", one.id);
    }
    Ok(())
}

/// Of each node of `now`, all that it holds and where it is are as they are
/// `there`, just before an undo, or as they were before what that undoes, and
/// never what was between. Answers whether all of `pieces` went back.
fn is_either(now: &Doc, there: &Doc, was: &Doc, pieces: &[Piece]) -> Result<bool, TestCaseError> {
    for node in now.nodes() {
        let of = |doc: &'_ Doc| {
            let found = doc.get(&node.id).filter(|it| it.made == node.made);
            found.cloned()
        };
        let (there, was) = (of(there), of(was));
        let either = || [&there, &was].into_iter().flatten();
        prop_assert!(
            either().any(|it| it.inside == node.inside),
            "{} place",
            node.id
        );
        let all = either().flat_map(|it| kinds::each(it.props()).map(|(what, _)| what));
        let all: std::collections::BTreeSet<String> = all.collect();
        for (what, _) in kinds::each(node.props()) {
            prop_assert!(all.contains(&what), "{} {}", node.id, what);
        }
        for what in all {
            let is_one = either().any(|it| it.value(&what) == node.value(&what));
            prop_assert!(is_one, "{} {}", node.id, what);
        }
    }
    // What goes again was not there before, whatever else was done to it.
    let puts = || pieces.iter().flat_map(|it| &it.puts);
    let went = |id: &NodeId| {
        let mut goes = puts().filter_map(|put| match put {
            Put::Remove { nodes } => Some(nodes),
            _ => None,
        });
        !now.has(id) && goes.any(|nodes| nodes.iter().any(|it| it.id == *id))
    };
    let is_back = |put: &Put| match put {
        Put::Value { node, .. } | Put::Place { node, .. } if went(&node.id) => true,
        Put::Value {
            node, what, value, ..
        } => {
            let now = now.get(&node.id).filter(|it| it.made == node.made);
            now.is_some_and(|it| it.value(what) == value.as_ref())
        }
        Put::Place { node, inside, .. } => now
            .get(&node.id)
            .is_some_and(|it| it.inside.as_ref() == inside.as_ref().map(|it| &it.id)),
        Put::Restore { nodes } => nodes.iter().all(|it| now.has(&it.node.id)),
        Put::Remove { nodes } => nodes
            .iter()
            .all(|it| now.get(&it.id).is_none_or(|now| now.made != it.made)),
    };
    // Of what a batch wrote twice the first says what was there before it.
    let mut said = std::collections::BTreeSet::new();
    let puts = puts().filter(|put| match put {
        Put::Value { node, what, .. } => said.insert((node.id.clone(), what.clone())),
        Put::Place { node, .. } => said.insert((node.id.clone(), "place".to_owned())),
        Put::Restore { .. } | Put::Remove { .. } => true,
    });
    Ok(puts.filter(|put| !is_back(put)).count() == 0)
}

/// A quarter of what `PROPTEST_CASES` asks for: each case is many batches.
fn cases() -> ProptestConfig {
    let whole = ProptestConfig::default();
    ProptestConfig {
        cases: whole.cases / 4,
        ..whole
    }
}

proptest! {
    #![proptest_config(cases())]

    #[test]
    fn no_accepted_batch_leaves_a_canvas_that_is_not_whole(batches in batches()) {
        let mut board = begun();
        for (by_hand, back, ops) in batches {
            let by = if by_hand { By::hand(person(1)) } else { By::aqua(person(1)) };
            let base = board.revision().saturating_sub(back);
            board.does(by, base, named(&board, &json!(ops)));
            is_whole(&board)?;
        }
    }

    /// With nothing between the two, whatever a batch did is as it was. What
    /// a turn locked it does not unlock, by an undo either.
    #[test]
    fn a_batch_undone_at_once_leaves_what_was_there(batches in batches()) {
        let mut board = begun();
        for (by_hand, _, ops) in batches {
            let by = if by_hand { By::hand(person(1)) } else { By::aqua(person(1)) };
            if !by_hand && json!(ops).to_string().contains("\"locked\":true") {
                continue;
            }
            let (before, at) = (board.timeless(), board.revision());
            let Came::Applied(_) = board.does(by, at, named(&board, &json!(ops))) else {
                continue;
            };
            let after = board.timeless();
            match board.does(by, at + 1, json!([{ "undo": at + 1 }])) {
                Came::Applied(left) => prop_assert!(left.is_empty(), "{left:?} {ops:?}"),
                // What did nothing has nothing to undo.
                Came::Changed(left) => prop_assert!(left.is_empty(), "{left:?} {ops:?}"),
                Came::Refused(why) => prop_assert!(false, "{why} {ops:?}"),
            }
            is_whole(&board)?;
            if board.revision() == at + 1 {
                prop_assert_eq!(before, after, "{:?}", ops);
                continue;
            }
            prop_assert_eq!(board.timeless(), before, "{:?}", ops);
        }
    }

    /// Whatever came since, a batch is undone as far as it goes: what is left
    /// is told, and what is there holds together.
    #[test]
    fn any_batch_is_undone_as_far_as_it_goes(
        batches in batches(),
        undone in prop::collection::vec(any::<prop::sample::Index>(), 1..6),
    ) {
        let mut board = begun();
        let mut stood = vec![Doc::default(), board.doc.clone()];
        for (_, back, ops) in batches {
            let base = board.revision().saturating_sub(back);
            board.does(By::hand(person(1)), base, named(&board, &json!(ops)));
            stood.resize(board.revision() as usize + 1, board.doc.clone());
        }
        for at in undone {
            let at = at.index(board.revision() as usize) as u64 + 1;
            let (before, there) = (board.timeless(), board.doc.clone());
            match board.hand(json!([{ "undo": at }])) {
                Came::Applied(left) => {
                    is_whole(&board)?;
                    let was = &stood[at as usize - 1];
                    let all_went = is_either(&board.doc, &there, was, &board.kept[&at].1)?;
                    prop_assert!(all_went || !left.is_empty(), "undo {}", at);
                    stood.push(board.doc.clone());
                }
                Came::Changed(left) => {
                    prop_assert!(!left.is_empty() || board.kept[&at].1.is_empty());
                    prop_assert_eq!(board.timeless(), before);
                }
                Came::Refused(why) => prop_assert!(false, "undo {}: {}", at, why),
            }
        }
    }

    /// A turn never writes over, moves or removes anything newer than what it
    /// had read, and no batch takes a scope off a node that is still there.
    #[test]
    fn a_turn_writes_over_nothing_newer_and_sources_only_grow(batches in batches()) {
        let mut board = begun();
        for (nth, (by_hand, back, ops)) in (1u8..).zip(batches) {
            board.sources = ScopeSet::from_iter([scope(nth)]);
            let by = if by_hand { By::hand(person(1)) } else { By::aqua(person(1)) };
            let base = board.revision().saturating_sub(back);
            let before = board.doc.clone();
            let Came::Applied(replaced) = board.does(by, base, named(&board, &json!(ops))) else {
                continue;
            };
            if !by_hand {
                // What fell with a file it replaced was there when it read,
                // or is of the batch itself.
                let is_known = |at: u64| at <= base || at == board.revision();
                prop_assert!(replaced.iter().all(|it| is_known(it.at)));
            }
            for was in before.nodes() {
                let now = board.doc.get(&was.id).filter(|now| now.made == was.made);
                if let Some(now) = now {
                    for scope in was.sources.iter() {
                        prop_assert!(now.sources.contains(scope));
                    }
                }
                if by_hand {
                    continue;
                }
                for (what, mark) in &was.bag.held().marks {
                    let same = now.is_some_and(|now| {
                        let place = (was.inside == now.inside, was.order == now.order) == (true, true);
                        now.value(what) == was.value(what) && (what != "place" || place)
                    });
                    // Where no number was left between two, they are spread
                    // out again, and nobody wrote that.
                    prop_assert!(same || mark.at <= base, "{} {what} {ops:?}", was.id);
                }
            }
        }
    }

    /// Whoever is asked has every operation before them, word for word, ahead
    /// of whatever follows from it.
    #[test]
    fn what_a_card_shows_is_the_batch(batches in batches()) {
        let mut board = begun();
        for (_, _, ops) in batches {
            let ops = named(&board, &json!(ops));
            let Some(shown) = disclosure::shown(&board, &ops) else {
                continue;
            };
            let ops = ops.as_array().unwrap();
            prop_assert!(shown.len() >= ops.len());
            for (op, line) in ops.iter().zip(&shown) {
                prop_assert_eq!(&disclosure::read_back(line), op, "{}", line);
            }
            board.hand(json!(ops));
        }
    }

    /// Pages that were each read at another time and items that were each
    /// read late, in any order and any of them twice, come to the document.
    #[test]
    fn every_reading_ends_at_the_document(
        batches in batches(),
        cuts in prop::collection::btree_set(0u32..60, 0..4),
        late in prop::collection::vec(0usize..24, 32),
        order in prop::collection::vec(any::<prop::sample::Index>(), 40),
    ) {
        let mut board = begun();
        let from = board.revision();
        let (mut stood, mut touched) = (vec![board.doc.clone()], Vec::new());
        for (by_hand, back, ops) in batches {
            let by = if by_hand { By::hand(person(1)) } else { By::aqua(person(1)) };
            let base = board.revision().saturating_sub(back);
            let ops = named(&board, &json!(ops));
            if let Ok(Outcome::Done(done)) = board.tries(by, base, &ops) {
                touched.push(done.touched.iter().cloned().collect::<Vec<_>>());
                board.keeps(*done);
                stood.push(board.doc.clone());
            }
        }
        let view = |doc: &Doc, node: &crate::scene::doc::Node| json!(view::view(doc, node).unwrap());
        // The first page is what the reading began with. Each after it was
        // read whenever, and so was each item, once its revision was there.
        let whenever = |nth: usize, least: usize| &stood[(least + late[nth % 32]).min(stood.len() - 1)];
        let mut heard: Vec<(bool, Json)> = Vec::new();
        let edges: Vec<String> = cuts.iter().map(|nth| format!("n{nth}")).collect();
        for nth in 0..=edges.len() {
            let doc = if nth == 0 { &stood[0] } else { whenever(nth, 0) };
            let is_of = |id: &str| {
                let after = nth == 0 || edges[nth - 1].as_str() < id;
                after && edges.get(nth).is_none_or(|edge| id <= edge.as_str())
            };
            let mut sorted = edges.clone();
            sorted.sort_unstable();
            prop_assume!(sorted == edges);
            let page: Vec<Json> = doc.nodes().filter(|it| is_of(it.id.as_str())).map(|it| view(doc, it)).collect();
            heard.push((true, json!(page)));
        }
        for (nth, touched) in touched.iter().enumerate() {
            let doc = whenever(nth + 7, nth + 1);
            let row = LogRow {
                revision: from + nth as u64 + 1,
                by: By::hand(person(1)),
                nodes: Some(touched.clone()),
                at: 0,
            };
            let item = change(doc, &row, &mut BTreeMap::new()).unwrap();
            heard.push((false, json!(item)));
        }
        let mut reader = vectors::Reader::default();
        let again: Vec<_> = order.iter().map(|it| it.get(&heard).clone()).collect();
        let mut left: Vec<_> = heard;
        for pick in &order {
            if !left.is_empty() {
                let at = pick.index(left.len());
                let (is_page, told) = left.swap_remove(at);
                if is_page { reader.reads(&told) } else { reader.hears(&told) }
            }
        }
        for (is_page, told) in left.into_iter().chain(again) {
            if is_page { reader.reads(&told) } else { reader.hears(&told) }
        }
        let doc = &board.doc;
        let expected: BTreeMap<String, Json> = doc.nodes().map(|it| (it.id.to_string(), view(doc, it))).collect();
        let has: BTreeMap<String, Json> = reader.has().into_iter().map(|(node, is)| (node.to_owned(), is.clone())).collect();
        prop_assert_eq!(has, expected);
    }
}
