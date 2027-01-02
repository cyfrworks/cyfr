// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is so after any batches at all.

use std::collections::{BTreeMap, BTreeSet};

use proptest::prelude::*;
use serde_json::json;

use super::*;
use crate::changes::change;
use crate::scene::back::ROUNDS_TAKEN;
use crate::scene::bounds as limits;
use crate::scene::doc::Node;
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

fn is_of(node: &Node, sort: &str, in_scene: bool) -> bool {
    match sort {
        "board" => !in_scene,
        "space" => in_scene,
        "holds" => matches!(kinds::word(node.kind), "group" | "box") && !in_scene,
        "room" => matches!(kinds::word(node.kind), "group") && in_scene,
        "any" => true,
        kind => kinds::word(node.kind) == kind,
    }
}

/// Whether `node` is one that no operation names (`with_its_own`).
fn is_apart(node: &str) -> bool {
    node.starts_with("free")
}

/// `op` with each `@sort:nth` as the node it names on `doc`. One in three is
/// one that was changed since the revision `since`, where any of that sort
/// was: with that of `doc`, one that the batch itself adds or changes.
fn named_on(doc: &Doc, since: u64, op: &Json) -> Json {
    match op {
        Json::String(text) => {
            let Some((sort, nth)) = text.strip_prefix('@').and_then(|it| it.split_once(':')) else {
                return op.clone();
            };
            let nth: usize = nth.parse().unwrap();
            let of = doc.nodes().filter(|it| !is_apart(it.id.as_str()));
            let of = of.filter(|node| is_of(node, sort, doc.is_in_scene(&node.id)));
            let (near, all): (Vec<_>, Vec<_>) = of.partition(|it| it.changed > since);
            let is_near = nth.is_multiple_of(3) && !near.is_empty() || all.is_empty();
            let of = if is_near { near } else { all };
            json!(
                of.get(nth % of.len().max(1))
                    .map_or("none", |it| it.id.as_str())
            )
        }
        Json::Array(items) => items.iter().map(|it| named_on(doc, since, it)).collect(),
        Json::Object(held) => held
            .iter()
            .map(|(name, it)| (name.clone(), named_on(doc, since, it)))
            .collect(),
        _ => op.clone(),
    }
}

/// `ops` with each of those as the node it names on `board`, once all before
/// it are done.
fn named(board: &Board, ops: &Json) -> Json {
    let mut done: Vec<Json> = Vec::new();
    let mut doc = board.doc.clone();
    for op in ops.as_array().unwrap() {
        done.push(named_on(&doc, board.revision(), op));
        let so_far = board.tries(By::hand(person(1)), board.revision(), &json!(done));
        if let Ok(Outcome::Done(done)) = so_far {
            doc = done.doc;
            doc.revision = board.revision();
        }
    }
    json!(done)
}

/// The same of those that go with the ones before them, as often about what
/// was changed since the revision `since`.
fn going(board: &Board, since: u64, ops: &[Json]) -> Json {
    let mut done: Vec<Json> = Vec::new();
    let mut doc = board.doc.clone();
    for op in ops {
        let mut tried = done.clone();
        tried.push(named_on(&doc, since, op));
        let came = board.tries(By::hand(person(1)), board.revision(), &json!(tried));
        if let Ok(Outcome::Done(after)) = came {
            (doc, done) = (after.doc, tried);
            doc.revision = board.revision();
        }
    }
    json!(done)
}

/// `ops`, and beside them a row of a table and a note that nothing else is
/// about: whatever becomes of the rest, the two are by themselves.
fn with_its_own(board: &Board, ops: &Json) -> Json {
    let (mut ops, nth) = (ops.clone(), board.revision());
    let row = json!([{ "key": format!("r{nth}") }]);
    let row = json!({ "set": { "node": "free", "to": { "table": { "rows": row } } } });
    let note = note(&format!("free_{nth}"));
    ops.as_array_mut().unwrap().extend([row, note]);
    ops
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
        1 => layout().prop_map(|layout| json!({ "box": { "title": "Box", "layout": layout } })),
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
        1 => Just(json!({ "camera": { "eye": { "x": 0, "y": 0, "z": 9 }, "looks_at": { "x": 0, "y": 0, "z": 0 } } })),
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
        1 => set(a("table"), hold("any").prop_map(|about| json!({ "to": { "table": { "rows": [{ "key": "p", "about": about }] } } }))),
        1 => set(a("scene"), a("camera").prop_map(|at| json!({ "to": { "scene": { "opens_at": at } } }))),
        1 => set(a("measure"), a("space").prop_map(|node| json!({ "to": { "measure": {
            "from": { "node": node, "point": { "x": 1, "y": 2, "z": 3 } } } } }))),
        2 => (a("space"), prop_oneof![a("scene"), a("room")]).prop_map(|(node, inside)| json!({
            "place": { "node": node, "at": { "inside": inside } } })),
        3 => (a("board"), within("holds")).prop_map(|(node, inside)| {
            let at = inside.map_or(json!({}), |inside| json!({ "inside": inside }));
            json!({ "place": { "node": node, "at": at } })
        }),
        1 => (a("board"), a("board")).prop_map(|(node, after)| json!({ "place": { "node": node, "at": { "after": after } } })),
        3 => a("any").prop_map(|node| json!({ "remove": node })),
        1 => set(a("any"), "[a-c]".prop_map(|name| json!({ "name": name }))),
        1 => set(a("any"), Just(json!({ "without": ["name"] }))),
    ]
}

/// What a batch is put together from: one operation, or a group that it adds
/// and what it puts into that, which may be a group it added before.
fn step() -> impl Strategy<Value = Vec<Json>> {
    let wraps = (60u32..64, a("board"), a("board")).prop_map(|(nth, one, other)| {
        let group = format!("n{nth}");
        let into =
            |node: String| json!({ "place": { "node": node, "at": { "inside": group.clone() } } });
        let add = json!({ "add": { "node": group.clone(), "is": { "group": {} } } });
        vec![add, into(one), into(other)]
    });
    prop_oneof![4 => op().prop_map(|op| vec![op]), 1 => wraps]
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
            json!({ "add": { "node": "free", "is": { "table": { "columns": [{ "key": "c" }] } } } }),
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

/// What an undo left of a canvas: `now`, of what was `there` just before it
/// and of what stood before the batch of `pieces`, which it undoes.
struct Undone<'d> {
    now: &'d Doc,
    there: &'d Doc,
    was: &'d Doc,
    pieces: &'d [Piece],
}

impl Undone<'_> {
    /// Every node of `doc` that is the one `made` then.
    fn of<'d>(doc: &'d Doc, id: &NodeId, made: u64) -> Option<&'d Node> {
        doc.get(id).filter(|it| it.made == made)
    }

    /// Of each node, all that it holds and where it is are as they are there,
    /// or as they were before the batch, and never what was between. What was
    /// there before the batch and is there since is there still.
    fn is_either(&self) -> Result<(), TestCaseError> {
        for node in self.there.nodes() {
            let stood = Self::of(self.was, &node.id, node.made).is_some();
            let stays = Self::of(self.now, &node.id, node.made).is_some();
            prop_assert!(stays || !stood, "{} went", node.id);
        }
        for node in self.now.nodes() {
            let of = |doc| Self::of(doc, &node.id, node.made);
            let either: Vec<&Node> = [of(self.there), of(self.was)]
                .into_iter()
                .flatten()
                .collect();
            let is_there = either.iter().any(|it| it.inside == node.inside);
            prop_assert!(is_there, "{} place", node.id);
            let all = [node].into_iter().chain(either.iter().copied());
            let all = all.flat_map(|it| kinds::each(it.props()).map(|(what, _)| what));
            for what in all.collect::<BTreeSet<String>>() {
                let is_one = either.iter().any(|it| it.value(&what) == node.value(&what));
                prop_assert!(is_one, "{} {}", node.id, what);
            }
        }
        Ok(())
    }

    /// Whether what `put` puts back is back. What goes again was not there
    /// before, whatever else was done to it.
    fn is_back(&self, put: &Put) -> bool {
        let puts = self.pieces.iter().flat_map(|it| &it.puts);
        let mut goes = puts.filter_map(|put| match put {
            Put::Remove { nodes, .. } => Some(nodes),
            _ => None,
        });
        match put {
            Put::Value { node, .. } | Put::Place { node, .. }
                if !self.now.has(&node.id) && goes.any(|it| it.contains(node)) =>
            {
                true
            }
            Put::Value {
                node, what, value, ..
            } => {
                let now = Self::of(self.now, &node.id, node.made);
                now.is_some_and(|it| it.value(what) == value.as_ref())
            }
            Put::Place { node, inside, .. } => {
                let now = Self::of(self.now, &node.id, node.made);
                let inside = inside.as_ref().map(|it| &it.id);
                now.is_some_and(|it| it.inside.as_ref() == inside)
            }
            Put::Restore { nodes, .. } => nodes.iter().all(|it| self.now.has(&it.node.id)),
            Put::Remove { nodes, .. } => nodes
                .iter()
                .all(|it| Self::of(self.now, &it.id, it.made).is_none()),
        }
    }

    /// Each thing that is to be back: of what a batch wrote twice the first
    /// says what was there before it.
    fn firsts(&self) -> impl Iterator<Item = &Put> {
        let mut said = BTreeSet::new();
        let puts = self.pieces.iter().flat_map(|it| &it.puts);
        puts.filter(move |put| match put {
            Put::Value { node, what, .. } => said.insert((node.id.clone(), what.clone())),
            Put::Place { node, .. } => said.insert((node.id.clone(), "place".to_owned())),
            Put::Restore { .. } | Put::Remove { .. } => true,
        })
    }

    /// What nothing else is about goes back whatever becomes of the rest,
    /// unless somebody was at that very thing since the revision `at`.
    fn leaves_nothing_apart(&self, at: u64) -> Result<(), TestCaseError> {
        for put in self.firsts() {
            let is_apart = match put {
                Put::Value { node, what, .. } => {
                    let mark = self.there.get(&node.id).and_then(|it| it.mark(what));
                    is_apart(node.id.as_str()) && mark.is_some_and(|it| it.at <= at)
                }
                Put::Remove { nodes, .. } => nodes.iter().all(|it| {
                    let there = Self::of(self.there, &it.id, it.made);
                    is_apart(it.id.as_str()) && there.is_some_and(|it| it.changed <= at)
                }),
                Put::Restore { nodes, .. } => nodes
                    .iter()
                    .all(|it| is_apart(it.node.id.as_str()) && !self.there.has(&it.node.id)),
                Put::Place { .. } => false,
            };
            prop_assert!(
                !is_apart || self.is_back(put),
                "undo {}: {:?} is left",
                at,
                put
            );
        }
        Ok(())
    }
}

/// Undoes the revision `at` of `board`, which `stood` has as it stood at each,
/// and holds what comes of that to what an undo is.
fn is_undone(board: &mut Board, stood: &mut Vec<Doc>, at: u64) -> Result<(), TestCaseError> {
    let (before, there) = (board.timeless(), board.doc.clone());
    let came = board.hand(json!([{ "undo": at }]));
    prop_assert!(ROUNDS_TAKEN.get() <= 3, "{} rounds", ROUNDS_TAKEN.get());
    let undone = Undone {
        now: &board.doc,
        there: &there,
        was: &stood[at as usize - 1],
        pieces: &board.kept[&at].1,
    };
    undone.leaves_nothing_apart(at)?;
    match came {
        Came::Applied(left) => {
            is_whole(board)?;
            undone.is_either()?;
            let all_went = undone.firsts().all(|put| undone.is_back(put));
            prop_assert!(all_went || !left.is_empty(), "undo {}", at);
            stood.push(board.doc.clone());
        }
        Came::Changed(left) => {
            prop_assert!(!left.is_empty() || board.kept[&at].1.is_empty());
            prop_assert_eq!(board.timeless(), before);
        }
        Came::Refused(why) => prop_assert!(false, "undo {}: {}", at, why),
    }
    Ok(())
}

/// What stands of a note, by which revision wrote each of it, or which one it
/// went by.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Stands {
    There { text: u64, place: u64 },
    Gone(u64),
}

/// What one revision was about.
#[derive(Debug, Clone, Copy, PartialEq)]
enum About {
    Text,
    Place,
    Whole,
}

/// Each note there ever was, by its name and when it was made.
type Notes = BTreeMap<(&'static str, u64), Stands>;

/// Two notes under the hands of two people, and beside the board what really
/// stood there after each revision.
struct Hands {
    board: Board,
    stood: Vec<Notes>,
    /// Whose each revision is, and which note and what of it it was about.
    did: Vec<(usize, (&'static str, u64), About)>,
    /// What each window would take back, the last last: two of either person.
    windows: [Vec<u64>; 4],
}

impl Hands {
    fn new() -> Self {
        let mut board = Board::default();
        let group = |id: &str| json!({ "add": { "node": id, "is": { "group": {} } } });
        board
            .hand(json!([group("g"), group("h"), note("a"), note("b")]))
            .applied();
        let begun = Stands::There { text: 1, place: 1 };
        let notes = ["a", "b"].map(|name| ((name, 1), begun));
        Self {
            board,
            stood: vec![Notes::new(), notes.into()],
            did: vec![(2, ("a", 1), About::Whole); 2],
            windows: Default::default(),
        }
    }

    /// Which of its name is there now.
    fn there(notes: &Notes, name: &str) -> Option<(&'static str, u64)> {
        let mut there = notes
            .iter()
            .filter(|(_, it)| matches!(it, Stands::There { .. }));
        there.find(|((of, _), _)| *of == name).map(|(of, _)| *of)
    }

    /// Holds what the board has to what really stands, and keeps that.
    fn stands(
        &mut self,
        now: Notes,
        did: (usize, (&'static str, u64), About),
    ) -> Result<(), TestCaseError> {
        for name in ["a", "b"] {
            let there = Self::there(&now, name);
            let node = self.board.doc.get(&id(name));
            prop_assert_eq!(node.map(|it| it.made), there.map(|(_, made)| made));
            let Some((node, of)) = node.zip(there) else {
                continue;
            };
            let Stands::There { text, place } = now[&of] else {
                continue;
            };
            let inside = (place != of.1).then(|| ["g", "h"][(place % 2) as usize]);
            let said = if text == of.1 {
                name.to_owned()
            } else {
                format!("r{text}")
            };
            prop_assert_eq!(node.text("text"), Some(said.as_str()));
            prop_assert_eq!(node.inside.as_ref().map(NodeId::as_str), inside);
        }
        self.stood.push(now);
        self.did.push(did);
        Ok(())
    }

    /// The person of `window` does something of their own to the note `name`,
    /// which every window of theirs may take back.
    fn does(&mut self, window: usize, name: &'static str, what: u8) -> Result<(), TestCaseError> {
        let (who, at) = (window / 2, self.board.revision() + 1);
        let mut now = self.stood[at as usize - 1].clone();
        let there = Self::there(&now, name);
        let of = there.unwrap_or((name, at));
        let stands = now.entry(of).or_insert(Stands::Gone(0));
        let (op, about) = match (&mut *stands, what) {
            (Stands::There { text, .. }, 0..3) => {
                *text = at;
                let to = json!({ "note": { "text": format!("r{at}") } });
                (json!({ "set": { "node": name, "to": to } }), About::Text)
            }
            (Stands::There { place, .. }, 3..5) => {
                *place = at;
                let into = ["g", "h"][(at % 2) as usize];
                let into = json!({ "inside": into });
                (
                    json!({ "place": { "node": name, "at": into } }),
                    About::Place,
                )
            }
            (Stands::There { .. }, _) => {
                *stands = Stands::Gone(at);
                (json!({ "remove": name }), About::Whole)
            }
            (Stands::Gone(_), _) => {
                *stands = Stands::There {
                    text: at,
                    place: at,
                };
                (note(name), About::Whole)
            }
        };
        let by = By::hand(person(who as u8));
        self.board.does(by, at - 1, json!([op])).applied();
        for window in [who * 2, who * 2 + 1] {
            self.windows[window].push(at);
        }
        self.stands(now, (who, of, about))
    }

    /// The person of `window` takes back the revision `undone`: it is,
    /// exactly where what stands is what that one left.
    fn undoes(&mut self, window: usize, undone: u64) -> Result<(), TestCaseError> {
        let (who, at) = (window / 2, self.board.revision() + 1);
        let (_, of, about) = self.did[undone as usize];
        let stood = |at: u64| self.stood[at as usize].get(&of).copied();
        let before = stood(undone - 1).unwrap_or(Stands::Gone(0));
        let (left, stands) = (stood(undone), stood(at - 1));
        let is_free = Self::there(&self.stood[at as usize - 1], of.0).is_none_or(|it| it == of);
        let next = match (about, stands, left, before) {
            (About::Whole, ..) => (stands == left && is_free).then_some(before),
            (
                about,
                Some(Stands::There { text, place }),
                Some(Stands::There {
                    text: said,
                    place: stood,
                }),
                Stands::There {
                    text: old,
                    place: from,
                },
            ) => match about {
                About::Text => (text == said).then_some(Stands::There { text: old, place }),
                _ => (place == stood).then_some(Stands::There { text, place: from }),
            },
            _ => None,
        };
        let by = By::hand(person(who as u8));
        let came = self.board.does(by, at - 1, json!([{ "undo": undone }]));
        let Some(next) = next else {
            let is_left = matches!(came, Came::Changed(_));
            prop_assert!(is_left, "undo {undone}: {came:?}, where {stands:?} stands");
            return Ok(());
        };
        let is_done = matches!(&came, Came::Applied(left) if left.is_empty());
        prop_assert!(is_done, "undo {undone}: {came:?}, where {stands:?} stands");
        let mut now = self.stood[at as usize - 1].clone();
        now.insert(of, next);
        // Another window of theirs hears of it as of something they did.
        self.windows[window ^ 1].push(at);
        self.stands(now, (who, of, about))
    }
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

    /// Whatever goes back whole at once goes back one batch at a time too, the
    /// newest first, to how it all began.
    #[test]
    fn one_batch_after_another_is_undone_the_newest_first(batches in batches()) {
        let mut board = begun();
        let begun = board.revision();
        let mut stood = vec![board.timeless()];
        for (_, _, ops) in batches {
            let mut next = board.clone();
            next.hand(named(&board, &json!(ops)));
            let at = next.revision();
            if at == board.revision() {
                continue;
            }
            let left = next.clone().hand(json!([{ "undo": at }])).changed_or_applied();
            if left.is_empty() {
                stood.push(next.timeless());
                board = next;
            }
        }
        for (at, before) in (begun + 1..).zip(&stood[..stood.len() - 1]).collect::<Vec<_>>().into_iter().rev() {
            match board.hand(json!([{ "undo": at }])) {
                // What did nothing has nothing to undo.
                Came::Applied(left) | Came::Changed(left) => {
                    prop_assert!(left.is_empty(), "undo {at}: {left:?}");
                }
                Came::Refused(why) => prop_assert!(false, "undo {at}: {why}"),
            }
            prop_assert_eq!(&board.timeless(), before, "undo {}", at);
        }
    }

    /// Two people at one board, each at two windows, who do things and press
    /// Undo there again and again, and Aquas that take back whatever of their
    /// person's they like: a step is undone exactly where what stands is what
    /// it left, and never puts back what anybody took back or away.
    #[test]
    fn a_step_is_undone_only_where_what_it_left_still_stands(
        steps in prop::collection::vec(
            (0usize..4, prop::sample::select(&["a", "b"][..]), 0u8..16, any::<prop::sample::Index>()),
            1..24,
        ),
    ) {
        let mut hands = Hands::new();
        for (window, name, what, any) in steps {
            match what {
                0..6 => hands.does(window, name, what)?,
                6..14 => {
                    if let Some(undone) = hands.windows[window].pop() {
                        hands.undoes(window, undone)?;
                    }
                }
                _ => {
                    let own = |at: &u64| hands.did[*at as usize].0 == window / 2;
                    let own: Vec<u64> = (2..=hands.board.revision()).filter(own).collect();
                    if !own.is_empty() {
                        hands.undoes(window, own[any.index(own.len())])?;
                    }
                }
            }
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
            board.does(By::hand(person(1)), base, with_its_own(&board, &named(&board, &json!(ops))));
            stood.resize(board.revision() as usize + 1, board.doc.clone());
        }
        for at in undone {
            let at = at.index(board.revision() as usize) as u64 + 1;
            is_undone(&mut board, &mut stood, at)?;
        }
    }

    /// One batch that ties what it adds to what was there, then a few changes
    /// to what it was about, and then its undo: that takes nothing that was
    /// there before, and leaves nothing that has no part in it. So does what
    /// undoes that, and what undoes it once more.
    #[test]
    fn an_undo_after_changes_to_the_same_nodes_takes_no_more_than_the_batch(
        first in prop::collection::vec(op(), 0..12),
        batch in prop::collection::vec(step(), 2..9),
        since in prop::collection::vec(prop::collection::vec(op(), 1..3), 0..5),
    ) {
        let mut board = begun();
        for op in first {
            board.hand(named(&board, &json!([op])));
        }
        let mut stood = vec![Doc::default(); board.revision() as usize];
        stood.push(board.doc.clone());
        let ops = with_its_own(&board, &going(&board, board.revision(), &batch.concat()));
        let Came::Applied(_) = board.hand(ops) else {
            return Ok(());
        };
        let mut at = board.revision();
        stood.push(board.doc.clone());
        for ops in since {
            let ops = going(&board, at - 1, &ops);
            if ops != json!([]) {
                board.does(By::hand(person(2)), board.revision(), ops);
            }
            stood.resize(board.revision() as usize + 1, board.doc.clone());
        }
        for _ in 0..3 {
            is_undone(&mut board, &mut stood, at)?;
            at = board.revision();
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
    /// of whatever follows from it. Each is told of what stands there once those
    /// before it are done, and whatever is gone is told as that, whoever has its name.
    #[test]
    fn what_a_card_shows_is_the_batch(batches in batches()) {
        let mut board = begun();
        for (_, _, ops) in batches {
            let ops = named(&board, &json!(ops));
            let Some(shown) = disclosure::shown(&board, &ops) else {
                continue;
            };
            let tries = |ops: &[Json]| match board.tries(By::aqua(person(1)), board.revision(), &json!(ops)) {
                Ok(Outcome::Done(done)) => Some(done.doc),
                _ => None,
            };
            let called = |doc: &Doc, node: &str| doc.get(&id(node)).map(|it| {
                let name = it.props().get("name").map(|name| format!(" {name}"));
                format!("{node} ({}{})", kinds::word(it.kind), name.unwrap_or_default())
            });
            let ops = ops.as_array().unwrap();
            prop_assert!(shown.len() >= ops.len());
            let mut removed = BTreeSet::new();
            for (nth, (op, line)) in ops.iter().zip(&shown).enumerate() {
                prop_assert_eq!(&disclosure::read_back(line), op, "{}", line);
                let of = ["set", "place"].iter().find_map(|verb| op[verb]["node"].as_str());
                let Some(node) = of.or(op["remove"].as_str()) else { continue };
                let is_new = ops[..nth].iter().any(|op| op["add"]["node"] == node);
                if op.get("remove").is_some() && !is_new {
                    removed.insert(node);
                }
                // What goes before it may be good only with what comes after.
                let by_then = if nth == 0 { Some(board.doc.clone()) } else { tries(&ops[..nth]) };
                let Some(by_then) = by_then else { continue };
                let called = called(&by_then, node).unwrap();
                let (_, told) = line.split_once(' ').unwrap();
                prop_assert!(told.starts_with(&called), "{} is not of {}", line, called);
            }
            let after = tries(ops).unwrap();
            for was in board.doc.nodes() {
                let is_there = after.get(&was.id).is_some_and(|now| now.made == was.made);
                if !is_there && !removed.contains(was.id.as_str()) {
                    let gone = format!("also remove {}", called(&board.doc, was.id.as_str()).unwrap());
                    prop_assert!(shown[ops.len()..].contains(&gone), "{} of {:?}", gone, shown);
                }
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
        let view = |doc: &Doc, node: &Node| json!(view::view(doc, node).unwrap());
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
