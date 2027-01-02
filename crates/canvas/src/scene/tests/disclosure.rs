// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the one card of a batch shows: all of it, or none.

use serde_json::{Map, json};

use super::*;
use crate::scene::doc::Node;
use crate::scene::{disclose, kinds};

/// What a card shows of `ops`, if they come to anything.
pub(super) fn shown(board: &Board, ops: &Json) -> Option<Vec<String>> {
    let came = board.tries(By::aqua(person(1)), board.revision(), ops);
    let Ok(Outcome::Done(done)) = came else {
        return None;
    };
    let batch = checked(board.revision(), ops).unwrap();
    let brought: Vec<Asset> = batch
        .brings()
        .map(|it| Asset {
            id: it.asset.clone(),
            ..board.files[&it.file].clone()
        })
        .collect();
    Some(disclose::lines(&batch, &done, &brought))
}

fn lines(board: &Board, ops: &Json) -> Vec<String> {
    shown(board, ops).expect("it is done")
}

/// Reads an operation back from the line a card shows of it.
pub(super) fn read_back(line: &str) -> Json {
    let mut read = Read(line);
    if read.has("undo what was done at revision ") {
        return json!({ "undo": read.value("") });
    }
    if read.has("bring in your file ") {
        let file = read.value("");
        assert!(read.has(" at revision "));
        let seen = read.value("");
        assert!(read.has(" as "));
        let asset = read.until(&[':']);
        return json!({ "bring": { "asset": asset, "file": file, "seen": seen } });
    }
    let (verb, rest) = line.split_once(' ').unwrap();
    let mut read = Read(rest);
    let node = read.until(&[' ', ':']);
    if verb == "remove" {
        return json!({ "remove": node });
    }
    let mut kind = String::new();
    if read.has(" (") {
        kind = read.until(&[' ', ')']).to_owned();
        if read.has(" ") {
            read.value("");
        }
        assert!(read.has(")"));
    }
    let common: &[&str] = match verb {
        "add" => &["align_to", "at", "name", "rect"],
        "change" => &["align_to", "hidden", "locked", "name", "rect", "without"],
        _ => &["at"],
    };
    let place = |name: &str| match common.contains(&name) {
        true => name.to_owned(),
        false => format!("{kind}.{name}"),
    };
    let all = match read.has(": ") {
        true => read.members(&place),
        false => Map::new(),
    };
    let (mut whole, own): (Map<_, _>, Map<_, _>) = all
        .into_iter()
        .partition(|(name, _)| common.contains(&name.as_str()));
    whole.insert("node".into(), node.into());
    match verb {
        "add" => _ = whole.insert("is".into(), json!({ kind: own })),
        "change" if !own.is_empty() => _ = whole.insert("to".into(), json!({ kind: own })),
        _ => assert!(own.is_empty()),
    }
    json!({ match verb { "change" => "set", "move" => "place", add => add }: whole })
}

/// What somebody knows who saw the canvas before and then reads the card, and
/// nothing else.
struct Reader {
    nodes: BTreeMap<String, Seen>,
    /// What had its name taken by another before the card said that it goes.
    owed: BTreeMap<String, String>,
}

#[derive(Clone)]
struct Seen {
    kind: String,
    is_new: bool,
    inside: Option<String>,
    props: BTreeMap<String, Json>,
}

impl Seen {
    fn of(node: &Node) -> Self {
        let props = kinds::each(node.props());
        Self {
            kind: kinds::word(node.kind).to_owned(),
            is_new: false,
            inside: node.inside.as_ref().map(ToString::to_string),
            props: props.map(|(what, it)| (what, it.clone())).collect(),
        }
    }

    fn called(&self, node: &str) -> String {
        let name = self.props.get("name").map(|it| format!(" {it}"));
        format!("{node} ({}{})", self.kind, name.unwrap_or_default())
    }

    /// It has `given` as its `what`. A rectangle and an entry of a list are
    /// given in part, and keep the rest.
    fn has(&mut self, what: String, given: &Json) {
        let is_in_part = what == "rect" || what.contains('.');
        match (self.props.get_mut(&what), given) {
            (Some(Json::Object(there)), Json::Object(given)) if is_in_part => {
                there.extend(given.clone());
            }
            _ => _ = self.props.insert(what, given.clone()),
        }
    }

    /// Each thing that `op`, an `add` or a `set`, says of it.
    fn hears(&mut self, op: &Json) {
        let held = ["is", "to"].iter().find_map(|it| op[*it].as_object());
        let own = held.into_iter().flat_map(Map::values);
        let own = own.flat_map(|it| it.as_object().unwrap().clone());
        let common = ["align_to", "hidden", "locked", "name", "rect"];
        let common = common
            .iter()
            .filter_map(|it| Some(((*it).to_owned(), op.get(*it)?.clone())));
        for (what, given) in kinds::each(&own.chain(common).collect()) {
            if ["hidden", "locked"].contains(&&*what) && *given == json!(false) {
                self.props.remove(&what);
            } else {
                self.has(what, given);
            }
        }
        for what in op["without"].as_array().into_iter().flatten() {
            let what = what.as_str().unwrap();
            let entries = format!("{what}.");
            self.props
                .retain(|it, _| it != what && !it.starts_with(&entries));
        }
    }
}

impl Reader {
    /// Reads the line of an operation, which calls what it is of as it stands by
    /// then.
    fn reads(&mut self, line: &str) {
        let op = read_back(line);
        if let Some(add) = op.get("add") {
            let node = add["node"].as_str().unwrap();
            let mut new = Seen {
                kind: add["is"]
                    .as_object()
                    .unwrap()
                    .keys()
                    .next()
                    .unwrap()
                    .clone(),
                is_new: true,
                inside: None,
                props: BTreeMap::new(),
            };
            new.hears(add);
            if let Some(was) = self.nodes.insert(node.to_owned(), new)
                && !was.is_new
            {
                self.owed.insert(node.to_owned(), was.kind);
            }
            return;
        }
        let of = ["set", "place"]
            .iter()
            .find_map(|it| op[*it]["node"].as_str());
        let Some(node) = of.or(op["remove"].as_str()) else {
            return;
        };
        let seen = self.nodes.get_mut(node).expect("it is there");
        let (_, told) = line.split_once(' ').unwrap();
        let called = seen.called(node);
        assert!(told.starts_with(&called), "{line} is not of {called}");
        if let Some(set) = op.get("set") {
            seen.hears(set);
        }
        if op.get("remove").is_some() {
            self.nodes.remove(node);
        }
    }

    /// Reads a line of what follows from the operations, on a canvas that was
    /// `before`: it says something that nobody knew who read those above it.
    fn follows(&mut self, before: &Doc, line: &str) -> Option<String> {
        let called = |node: &str| Seen::of(before.get(&id(node)).unwrap()).called(node);
        let mut read = Read(line);
        if read.has("also remove ") {
            let node = Read(read.0).until(&[' ']);
            assert_eq!(read.0, called(node));
            if self.owed.remove(node).is_none() {
                self.nodes.remove(node).expect("it was there");
            }
        } else if read.has("bring back ") {
            let node = read.until(&[' ']);
            assert!(read.has(" ("));
            let kind = read.until(&[' ', ')']).to_owned();
            let name = read.has(" ").then(|| read.value(""));
            assert!(read.has(")"));
            let inside = read.has(" inside ").then(|| read.until(&[':']).to_owned());
            let place = |name: &str| match ["align_to", "hidden", "locked", "name", "rect"]
                .contains(&name)
            {
                true => name.to_owned(),
                false => format!("{kind}.{name}"),
            };
            let all = if read.has(": ") {
                read.members(&place)
            } else {
                Map::new()
            };
            assert_eq!(all.get("name"), name.as_ref());
            let props = kinds::each(&all)
                .map(|(what, it)| (what, it.clone()))
                .collect();
            let seen = Seen {
                kind,
                is_new: false,
                inside,
                props,
            };
            assert!(self.nodes.insert(node.to_owned(), seen).is_none());
        } else if read.has("put ") {
            let node = read.until(&[' ']);
            assert!(read.has(" back into "));
            let inside = (read.0 != "the canvas").then(|| read.0.to_owned());
            let was = std::mem::replace(&mut self.nodes.get_mut(node).unwrap().inside, inside);
            assert_ne!(was, self.nodes[node].inside, "{line}");
            return Some(node.to_owned());
        } else if read.has("move ") {
            let node = Read(read.0).until(&[' ']);
            assert_eq!(read.0, format!("{} back to where it was", called(node)));
            return Some(node.to_owned());
        } else if read.has("also change ") {
            let seen = self.nodes.get_mut(read.until(&[':'])).unwrap();
            assert!(read.has(": "));
            let what = read.property();
            assert!(read.has(": "));
            let value = read.value(&format!("{}.{}", seen.kind, kinds::list_of(&what)));
            let was = seen.props.get(&what).cloned();
            seen.has(what.clone(), &value);
            assert_ne!(was.as_ref(), seen.props.get(&what), "{line}");
        } else {
            assert!(read.has("also clear "), "{line}");
            let (what, node) = read.0.rsplit_once(" of ").unwrap();
            let seen = self.nodes.get_mut(node).unwrap();
            // What only a part of it lost is named before it.
            let name = Read(what).until(&['"']);
            let was = match name.split_once(" of ") {
                None => seen.props.remove(&Read(what).property()),
                Some((lost, _)) => {
                    let of = Read(&what[lost.len() + " of ".len()..]).property();
                    let there = seen.props.get_mut(&of).and_then(Json::as_object_mut);
                    there.unwrap().remove(&lost.replace(' ', "_"))
                }
            };
            assert!(was.is_some(), "{line}");
        }
        None
    }
}

/// Whoever reads the card knows all that comes of `ops`: what is there, what it
/// is and what it is called, every property of it, and what is gone.
pub(super) fn is_told(board: &Board, ops: &Json, lines: &[String]) {
    let Ok(Outcome::Done(done)) = board.tries(By::aqua(person(1)), board.revision(), ops) else {
        panic!("it is done");
    };
    let (before, after) = (&board.doc, &done.doc);
    let nodes = before.nodes().map(|it| (it.id.to_string(), Seen::of(it)));
    let mut reader = Reader {
        nodes: nodes.collect(),
        owed: BTreeMap::new(),
    };
    let (said, follow) = lines.split_at(ops.as_array().unwrap().len());
    said.iter().for_each(|line| reader.reads(line));
    let moved: Vec<String> = follow
        .iter()
        .filter_map(|line| reader.follows(before, line))
        .collect();
    assert!(reader.owed.is_empty(), "{:?} {lines:#?}", reader.owed);
    for now in after.nodes() {
        let seen = reader.nodes.remove(now.id.as_str());
        let seen = seen.unwrap_or_else(|| panic!("{} {lines:#?}", now.id));
        let now = (&now.id, Seen::of(now));
        assert_eq!(
            (&seen.kind, &seen.props),
            (&now.1.kind, &now.1.props),
            "{} {lines:#?}",
            now.0
        );
        // Where an operation puts something is in its own line.
        if ops[0].get("undo").is_some() {
            assert_eq!(seen.inside, now.1.inside, "{} {lines:#?}", now.0);
        }
    }
    // What the batch adds and loses again is the one thing it may keep to itself.
    assert!(reader.nodes.values().all(|it| it.is_new), "{lines:#?}");
    if ops[0].get("undo").is_none() {
        return;
    }
    // Whatever nobody was told is moved stands among the others as it did.
    let stays = |doc: &Doc, other: &Doc, inside: Option<&NodeId>| -> Vec<NodeId> {
        let there = doc.within(inside).filter(|it| {
            let other = other.get(&it.id).filter(|other| other.made == it.made);
            other.is_some() && !moved.contains(&it.id.to_string())
        });
        there.map(|it| it.id.clone()).collect()
    };
    for inside in after.nodes().map(|it| Some(&it.id)).chain([None]) {
        let (was, now) = (stays(before, after, inside), stays(after, before, inside));
        assert_eq!(was, now, "inside {inside:?} {lines:#?}");
    }
}

/// What is left to read of a line.
struct Read<'a>(&'a str);

impl<'a> Read<'a> {
    fn has(&mut self, next: &str) -> bool {
        let rest = self.0.strip_prefix(next);
        self.0 = rest.unwrap_or(self.0);
        rest.is_some()
    }

    fn until(&mut self, ends: &[char]) -> &'a str {
        let (read, rest) = self.0.split_at(self.0.find(ends).unwrap_or(self.0.len()));
        self.0 = rest;
        read
    }

    /// The name of a property, with which entry of a list it is.
    fn property(&mut self) -> String {
        let name = self.until(&[':', '"']);
        if !self.0.starts_with('"') {
            return name.replace(' ', "_");
        }
        let entry = self.value("");
        let list = name.trim_end().replace(' ', "_");
        format!("{list}.{}", entry.as_str().unwrap())
    }

    /// Every `name: value` up to the end of what holds them, each of which stands
    /// where `place` says.
    fn members(&mut self, place: &dyn Fn(&str) -> String) -> Map<String, Json> {
        let mut read = Map::new();
        loop {
            let name = self.until(&[':']).replace(' ', "_");
            assert!(self.has(": "), "{}", self.0);
            let value = self.value(&place(&name));
            assert!(read.insert(name, value).is_none());
            if !self.has(", ") {
                return read;
            }
        }
    }

    fn value(&mut self, place: &str) -> Json {
        if self
            .0
            .starts_with(|it: char| it == '-' || it.is_ascii_digit())
        {
            let number = self.until(&[',', ')', ' ', ':']);
            return serde_json::from_str(number).unwrap();
        }
        if self.0.starts_with('"') {
            let mut read = serde_json::Deserializer::from_str(self.0).into_iter::<Json>();
            let value = read.next().unwrap().unwrap();
            self.0 = &self.0[read.byte_offset()..];
            return value;
        }
        if self.has("()") {
            return json!({});
        }
        if !self.has("(") {
            return match self.until(&[',', ')']) {
                "yes" => true.into(),
                "no" => false.into(),
                "none" if !disclose::is_word(place, "none") => json!([]),
                word if place == "without" => match word.split_once(" \"") {
                    None => word.replace(' ', "_").into(),
                    Some((list, entry)) => {
                        let entry = entry.trim_end_matches('"');
                        format!("{}.{entry}", list.replace(' ', "_")).into()
                    }
                },
                word => word.replace(' ', "_").into(),
            };
        }
        let is_plain = |it: char| it.is_ascii_lowercase() || it == ' ';
        let after = self.0.trim_start_matches(is_plain);
        let held = if after.len() < self.0.len() && after.starts_with(": ") {
            Json::Object(self.members(&|name| format!("{place}.{name}")))
        } else {
            let mut items = Vec::new();
            loop {
                items.push(self.value(place));
                if !self.has(", ") {
                    break Json::Array(items);
                }
            }
        };
        assert!(self.has(")"), "{}", self.0);
        held
    }
}

#[test]
fn what_a_card_shows_read_back_is_the_batch() {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid")), (1, None)]);
    board
        .hand(json!([note("a"), note("b"), { "set": { "node": "b", "name": "The \"b\"" } }]))
        .applied();
    let ops = json!([
        note("n"), text("a", "Two\nlines · and {braces}"),
        { "place": { "node": "a", "at": { "after": "b" } } }, { "remove": "b" },
        { "bring": { "asset": "m", "file": "data/1.glb", "seen": 4 } },
    ]);
    let lines = lines(&board, &ops);
    assert_eq!(Json::from_iter(lines.iter().map(|it| read_back(it))), ops);
    let hash = board.files["data/1.glb"].blob;
    assert_eq!(
        lines,
        [
            r#"add n (note): text: "n""#.to_owned(),
            r#"change a (note): text: "Two\nlines · and {braces}""#.to_owned(),
            r#"move a (note): at: (after: "b")"#.to_owned(),
            r#"remove b (note "The \"b\"")"#.to_owned(),
            format!(
                "bring in your file \"data/1.glb\" at revision 4 as m: a 3D model (GLB) of 1,000 bytes, \
                 {hash}, 2 parts called (\"lid\"), movements called (\"walk\")"
            ),
        ]
    );
}

/// What is one of a few values in one place is somebody's own text under the same
/// name in another, and has its quotes there.
#[test]
fn a_persons_own_text_keeps_its_quotes_whatever_it_says() {
    let board = Board::default();
    let chart = |unit: &str| {
        json!({ "add": { "node": "c", "is": { "chart": { "drawn_as": "bar", "unit": unit,
            "along": ["x", "straight"], "series": [{ "key": "s", "values": [1, 2] }] } } } })
    };
    let slider = json!({ "add": { "node": "s", "is": { "slider": { "label": "Wide", "unit": "mm", "least": 0, "most": 9, "value": 1 } } } });
    let of = |op: &Json| lines(&board, &json!([op])).remove(0);
    for unit in ["mm", "none", "a day"] {
        let said = of(&chart(unit));
        assert!(said.contains(&format!("unit: \"{unit}\"")), "{said}");
        assert!(said.contains("drawn as: bar"), "{said}");
        assert!(said.contains(r#"along: ("x", "straight")"#), "{said}");
    }
    let said = of(&slider);
    assert!(
        said.contains("unit: mm") && said.contains(r#"label: "Wide""#),
        "{said}"
    );
}

/// What follows from an operation is put in front of others as much as what
/// it says.
#[test]
fn what_follows_from_a_batch_is_shown_with_it() {
    let mut board = Board::default();
    board.hand(json!([note("a"), note("b"), connector("k", "a", "b"), { "set": { "node": "b", "align_to": { "node": "a", "side": "below" } } }])).applied();
    let shown = lines(&board, &json!([{ "remove": "a" }]));
    assert_eq!(
        shown,
        [
            "remove a (note)",
            "also clear align to of b",
            "also remove k (connector)"
        ]
    );
    board.hand(json!([{ "remove": "a" }])).applied();
    // What an undo brings back is shown whole.
    board.kept.get_mut(&2).unwrap().0 = By::aqua(person(1));
    let shown = lines(&board, &json!([{ "undo": 2 }]));
    assert_eq!(shown[0], "undo what was done at revision 2");
    assert_eq!(shown[1], "bring back a (note): text: \"a\"");
    assert_eq!(
        shown[2],
        "also change b: align to: (node: \"a\", side: below)"
    );
    assert!(
        shown[3].starts_with("bring back k (connector): from: (node: \"a\""),
        "{}",
        shown[3]
    );
}

/// Each step is told of what stands under its name once those before it are done:
/// another may have that name by then, or the same be called something else.
#[test]
fn each_step_is_told_of_what_stands_there_by_then() {
    let mut board = Board::default();
    let called = |node: &str, name: &str| json!({ "set": { "node": node, "name": name } });
    board
        .hand(json!([note("a"), called("a", "Old"), note("g")]))
        .applied();
    let table = json!({ "add": { "node": "a", "name": "Prices", "is": { "table": { "columns": [{ "key": "c" }] } } } });
    let rows = json!({ "set": { "node": "a", "to": { "table": { "rows": [{ "key": "p", "cells": ["2"] }] } } } });
    let to_front = |node: &str| json!({ "place": { "node": node, "at": { "after": "g" } } });
    let plain = json!({ "set": { "node": "a", "without": ["name"] } });
    let ops = json!([
        called("a", "New"), to_front("a"), { "remove": "a" }, table, rows, to_front("a"), plain, { "remove": "a" },
    ]);
    assert_eq!(
        lines(&board, &ops),
        [
            r#"change a (note "Old"): name: "New""#,
            r#"move a (note "New"): at: (after: "g")"#,
            r#"remove a (note "New")"#,
            r#"add a (table): columns: ((key: "c")), name: "Prices""#,
            r#"change a (table "Prices"): rows: ((cells: ("2"), key: "p"))"#,
            r#"move a (table "Prices"): at: (after: "g")"#,
            r#"change a (table "Prices"): without: (name)"#,
            "remove a (table)",
        ]
    );
}

/// What falls with something else is told as gone, also where the batch gives its
/// name to another, and whatever becomes of that one.
#[test]
fn what_falls_is_told_though_another_has_its_name() {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid"))]);
    board
        .hand(json!([
            { "bring": { "asset": "one", "file": "data/1.glb", "seen": 1 } }, scene("s"),
            inside("s", json!({ "add": { "node": "b", "is": { "model": { "asset": "one", "params": [{ "key": "p", "value": 1 }] } } } })),
            { "add": { "node": "n4", "name": "Width", "is": { "slider": { "label": "s", "moves": { "node": "b", "param": "p" } } } } },
        ]))
        .applied();
    let falls = json!({ "set": { "node": "b", "without": ["params.p"] } });
    let table = json!({ "add": { "node": "n4", "is": { "table": { "columns": [{ "key": "c" }], "rows": [{ "key": "z", "cells": ["1"] }] } } } });
    let rows = json!({ "set": { "node": "n4", "to": { "table": { "rows": [{ "key": "p", "cells": ["2"] }] } } } });
    let told = [
        r#"change b (model): without: (params "p")"#,
        r#"add n4 (table): columns: ((key: "c")), rows: ((cells: ("1"), key: "z"))"#,
        r#"change n4 (table): rows: ((cells: ("2"), key: "p"))"#,
        r#"also remove n4 (slider "Width")"#,
    ];
    let ops = json!([falls, table, rows]);
    assert_eq!(lines(&board, &ops), told);
    let gone = lines(&board, &json!([falls, table, { "remove": "n4" }]));
    assert_eq!(gone, [told[0], told[1], "remove n4 (table)", told[3]]);

    // And its undo: the one goes, and the other is shown whole as it comes back.
    board.does(By::aqua(person(1)), 1, ops).applied();
    let undone = lines(&board, &json!([{ "undo": 2 }]));
    assert!(
        undone.contains(&"also remove n4 (table)".to_owned()),
        "{undone:?}"
    );
    let back = r#"bring back n4 (slider "Width"): label: "s", "#;
    assert!(undone.iter().any(|it| it.starts_with(back)), "{undone:?}");
}

/// What one step sets, a later one may take away again with something else: that
/// is told of what was there before, of what never was but for that step, and of
/// what the batch adds.
#[test]
fn what_is_set_and_lost_again_is_told_as_lost() {
    let mut board = Board::default();
    board.has_model("data/1.glb", &[(0, Some("lid")), (1, None)]);
    board.has_model("data/2.glb", &[(0, Some("foot"))]);
    let align = |node: &str, to: &str| json!({ "set": { "node": node, "align_to": { "node": to, "side": "below" } } });
    let row = |row: Json| json!({ "set": { "node": "t", "to": { "table": { "rows": [row] } } } });
    let hides = |at: u64| json!({ "set": { "node": "m", "to": { "model": { "parts": [{ "node_index": at, "hidden": true }] } } } });
    board
        .hand(json!([
            { "bring": { "asset": "one", "file": "data/1.glb", "seen": 1 } },
            { "bring": { "asset": "two", "file": "data/2.glb", "seen": 1 } },
            note("a"), note("b"), note("c"), note("d"), align("a", "c"), scene("s"),
            { "add": { "node": "t", "is": { "table": { "columns": [{ "key": "k" }], "rows": [{ "key": "r", "cells": ["0"], "about": { "node": "c" } }] } } } },
            inside("s", json!({ "add": { "node": "m", "is": { "model": { "asset": "one" } } } })), hides(1),
        ]))
        .applied();
    let follows = |ops: Json| {
        let lines = lines(&board, &ops);
        is_told(&board, &ops, &lines);
        lines[ops.as_array().unwrap().len()..].to_vec()
    };
    let gone = json!({ "remove": "b" });
    for node in ["a", "d"] {
        let told = follows(json!([align(node, "b"), gone]));
        assert_eq!(told, [format!("also clear align to of {node}")]);
    }
    let new = json!({ "add": { "node": "n", "align_to": { "node": "b", "side": "below" }, "is": { "note": { "text": "n" } } } });
    assert_eq!(follows(json!([new, gone])), ["also clear align to of n"]);
    let about = json!({ "key": "r", "about": { "node": "b" } });
    let told = [r#"also clear about of rows "r" of t"#];
    assert_eq!(follows(json!([row(about), gone])), told);
    let other = json!({ "set": { "node": "m", "to": { "model": { "asset": "two" } } } });
    let told = [
        r#"also clear parts "0" of m"#,
        r#"also clear parts "1" of m"#,
    ];
    assert_eq!(follows(json!([hides(0), hides(1), other])), told);
    // What a later step says itself is told by that alone.
    assert!(follows(json!([align("a", "b"), align("a", "d"), gone])).is_empty());
}

/// A step that changes a row's cells leaves what the row is about. Once a later
/// one removes that, the card names what the row lost, and not the row again.
#[test]
fn a_row_that_loses_what_it_is_about_says_so() {
    let mut board = Board::default();
    let row = json!({ "key": "tea", "cells": ["Tea", "12"], "about": { "node": "list" } });
    let columns = json!([{ "key": "what" }, { "key": "cost" }]);
    board
        .hand(json!([
            note("list"),
            { "add": { "node": "budget", "name": "Costs", "is": { "table": { "columns": columns, "rows": [row] } } } },
        ]))
        .applied();
    let cells = json!({ "key": "tea", "cells": ["Tea", "18"] });
    let ops = json!([
        { "set": { "node": "budget", "to": { "table": { "rows": [cells] } } } },
        { "remove": "list" },
    ]);
    let lines = lines(&board, &ops);
    assert_eq!(
        lines,
        [
            r#"change budget (table "Costs"): rows: ((cells: ("Tea", "18"), key: "tea"))"#,
            "remove list (note)",
            r#"also clear about of rows "tea" of budget"#,
        ]
    );
    is_told(&board, &ops, &lines);
}

/// What is put elsewhere among the same others is told as moved by an undo too.
#[test]
fn an_undo_of_a_move_says_what_it_moves() {
    let mut board = Board::default();
    let named = json!({ "set": { "node": "a", "name": "Tea" } });
    board
        .hand(json!([note("a"), named, note("b"), note("c")]))
        .applied();
    let moves = json!([{ "place": { "node": "a", "at": { "after": "c" } } }]);
    board.does(By::aqua(person(1)), 1, moves).applied();
    let undo = json!([{ "undo": 2 }]);
    let lines = lines(&board, &undo);
    assert_eq!(
        lines,
        [
            "undo what was done at revision 2",
            r#"move a (note "Tea") back to where it was"#
        ]
    );
    is_told(&board, &undo, &lines);
}

#[test]
fn a_card_holds_each_line_whole_and_nothing_nobody_would_see() {
    let short = vec!["remove".to_owned(); 40];
    let facts = disclose::facts(&short);
    assert_eq!(facts.len(), 1);
    assert_eq!(facts[0].value.matches("remove").count(), 40);
    let long = vec![
        "a".repeat(500),
        "b".repeat(1_300),
        "c".to_owned(),
        "x\u{200b}y".to_owned(),
    ];
    let facts = disclose::facts(&long);
    let sizes: Vec<_> = facts.iter().map(|it| it.value.chars().count()).collect();
    assert!(sizes.iter().all(|size| *size <= 512), "{sizes:?}");
    let all: String = facts.iter().map(|it| it.value.as_str()).collect();
    assert_eq!(
        all.matches('b').count(),
        1_300 + usize::from(all.contains("\\u{200b}"))
    );
    assert!(all.contains("x\\u{200b}y"));
    assert!(facts.iter().all(|it| it.untrusted));
}
