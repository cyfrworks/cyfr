// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The four vectors of a canvas (`contracts/vectors/canvas_*.json`), which
//! Prism is held to as well. Each says what is done, which is written by
//! hand, and what comes of it, which `CANVAS_VECTORS=write cargo test -p
//! canvas --lib vectors` writes from these rules.

use std::path::Path;

use prima::testkit::contracts_json;
use serde_json::json;

use super::*;
use crate::changes::change;
use crate::inspect::{Json as Described, inspect, tags_are_whole};
use crate::ops::canvas::{Batch, Change, Present};
use crate::scene::pointing::resolve;
use crate::tables::LogRow;

/// `value` with its first `deep` levels on lines of their own.
fn written(value: &Json, deep: usize, indent: usize) -> String {
    let lines = |open: char, close: char, items: Vec<String>| {
        let margin = "  ".repeat(indent + 1);
        let items: Vec<_> = items.iter().map(|it| format!("{margin}{it}")).collect();
        format!(
            "{open}\n{}\n{}{close}",
            items.join(",\n"),
            "  ".repeat(indent)
        )
    };
    let within = |it: &Json| written(it, deep - 1, indent + 1);
    match value {
        Json::Object(held) if deep > 0 && !held.is_empty() => {
            let items = held.iter().map(|(name, it)| {
                let name = Json::from(name.as_str());
                format!("{name}: {}", within(it))
            });
            lines('{', '}', items.collect())
        }
        Json::Array(held) if deep > 0 && !held.is_empty() => {
            lines('[', ']', held.iter().map(within).collect())
        }
        _ => value.to_string(),
    }
}

/// Fails unless what `replays` makes of the vector `name` is the vector.
fn holds(name: &str, deep: usize, replays: impl Fn(&mut Json)) {
    let path = format!("vectors/{name}.json");
    let mut made = contracts_json(&path).clone();
    replays(&mut made);
    if std::env::var("CANVAS_VECTORS").as_deref() == Ok("write") {
        let at = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contracts");
        std::fs::write(at.join(&path), written(&made, deep, 0) + "\n").unwrap();
        return;
    }
    let held = contracts_json(&path).as_object().unwrap();
    for (section, made) in made.as_object().unwrap() {
        let Some(cases) = made.as_array() else {
            assert_eq!(made, &held[section], "{name}: {section}");
            continue;
        };
        assert!(!cases.is_empty(), "{name}: {section}");
        for (made, held) in cases.iter().zip(held[section].as_array().unwrap()) {
            let what = held.get("name").unwrap_or(&Json::Null);
            assert_eq!(made, held, "{name}: {section}: {what}");
        }
    }
}

fn each(file: &mut Json, section: &str, mut does: impl FnMut(&mut Json)) {
    file[section]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .for_each(&mut does);
}

/// A canvas nobody drew on, whose people have `files`: models of the parts
/// each has, and pictures of their edges.
fn board_of(files: &Json) -> Board {
    let mut board = Board::default();
    for (path, file) in files.as_object().into_iter().flatten() {
        if let Some(edges) = file.get("picture") {
            let edge = |at: usize| edges[at].as_u64().unwrap();
            board.has_picture(path, edge(0), edge(1));
            continue;
        }
        let parts = file["parts"].as_array().unwrap().iter();
        let parts = parts.map(|it| (it[0].as_u64().unwrap(), it[1].as_str()));
        board.has_model(path, &parts.collect::<Vec<_>>());
    }
    board
}

fn by(wire: &Json) -> By {
    let person = wire["person"].as_str().unwrap().parse().unwrap();
    match wire["through"].as_str() {
        Some("hand") => By::hand(person),
        Some("aqua") => By::aqua(person),
        other => panic!("{other:?}"),
    }
}

/// Does `step`, and answers what its writer is answered and the item every
/// reader is told.
fn done(board: &mut Board, step: &Json) -> (Json, Option<Json>) {
    let by = by(&step["by"]);
    let base = step["base"].as_u64().unwrap();
    let told = |news: &[News]| -> Vec<_> { news.iter().map(News::wire).collect() };
    let done = match board.tries(by, base, &step["ops"]) {
        Err(why) => {
            let why = json!({ "class": why.class, "reason": why.reason.as_str() });
            return (json!({ "refused": why }), None);
        }
        Ok(Outcome::Changed { doc, newer, .. }) => {
            let changed = json!({ "revision": doc.revision, "newer": told(&newer), "more": 0 });
            return (json!({ "changed": changed }), None);
        }
        Ok(Outcome::Done(done)) => *done,
    };
    let replaced = told(&done.replaced);
    let applied = json!({ "revision": done.revision, "replaced": replaced, "more": 0 });
    let row = LogRow {
        revision: done.revision,
        by,
        nodes: Some(done.touched.iter().cloned().collect()),
        at: done.revision * 1_000,
    };
    board.keeps(done);
    let item = change(&board.doc, &row, &mut BTreeMap::new()).unwrap();
    (json!({ "applied": applied }), Some(json!(item)))
}

/// Does each of `draws`, which are all by hand and all come to something.
fn drawn(files: &Json, draws: &Json) -> Board {
    let mut board = board_of(files);
    for ops in draws.as_array().unwrap() {
        board.hand(ops.clone()).applied();
    }
    board
}

#[test]
fn a_batch_comes_to_what_the_vector_says() {
    holds("canvas_ops", 5, |file| {
        each(file, "cases", |case| {
            let mut board = board_of(&case["files"]);
            each(case, "steps", |step| {
                let (came, then) = done(&mut board, step);
                step["came"] = came;
                match then {
                    Some(then) => step["then"] = then,
                    None => drop(step.as_object_mut().unwrap().remove("then")),
                }
            });
        });
    });
}

#[test]
fn everything_is_where_the_vector_says() {
    holds("canvas_layout", 4, |file| {
        each(file, "cases", |case| {
            let board = drawn(&case["files"], &case["draws"]);
            let rects = board.doc.nodes().map(|node| {
                let rect = node.placed.is_some().then(|| board.rect(node.id.as_str()));
                (node.id.to_string(), json!(rect))
            });
            case["rects"] = rects.collect();
        });
        each(file, "not_done", |case| {
            let mut board = drawn(&Json::Null, &case["draws"]);
            case["came"] = match board.hand(case["ops"].clone()) {
                Came::Refused(why) => json!({ "refused": why }),
                other => json!({ "changed": other.changed() }),
            };
        });
    });
}

#[test]
fn a_pointing_comes_to_what_the_vector_says() {
    holds("canvas_pointing", 4, |file| {
        each(file, "files", |case| {
            let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
            let bytes = std::fs::read(root.join(case["file"].as_str().unwrap())).unwrap();
            let model = inspect(&bytes).unwrap().model.unwrap();
            case["parts"] = json!(model.parts);
            case["surfaces"] = json!(model.facts.surfaces);
        });
        each(file, "tags", |case| {
            let mesh = case["mesh"].to_string();
            let mesh = Described::read(mesh.as_bytes()).unwrap();
            let triangles: Vec<u64> = serde_json::from_value(case["triangles"].clone()).unwrap();
            case["whole"] = json!(tags_are_whole(&mesh, &triangles));
        });
        each(file, "outcomes", |case| {
            let mut board = drawn(&case["files"], &case["draws"]);
            let pointing = prima::op::read(&case["pointing"].to_string()).unwrap();
            let come = |board: &Board| {
                let doc = board.read_for(&pointing);
                match resolve(&doc, &pointing) {
                    Ok(it) => {
                        json!({ "pointed": { "first": it.first, "still": it.still } })
                    }
                    Err(why) => json!({ "refused": why.reason.as_str() }),
                }
            };
            let came = come(&board);
            // It says the same once nothing of the past is kept.
            (board.kept, board.doc.gone) = Default::default();
            assert_eq!(come(&board), came);
            case["came"] = came;
        });
    });
}

/// What a reader has of a canvas, by the one rule that merges what it reads
/// with what it is told: of each node, the highest revision it heard anything
/// at, whichever way that came.
#[derive(Default)]
pub(super) struct Reader(BTreeMap<String, (u64, Option<Json>)>);

impl Reader {
    fn takes(&mut self, node: &str, at: u64, is: Option<Json>) {
        let held = self.0.get(node).map(|(at, _)| *at);
        if held.is_none_or(|held| held < at) {
            self.0.insert(node.to_owned(), (at, is));
        }
    }

    pub(super) fn reads(&mut self, nodes: &Json) {
        for view in nodes.as_array().unwrap() {
            let at = view["changed"].as_u64().unwrap();
            self.takes(view["node"].as_str().unwrap(), at, Some(view.clone()));
        }
    }

    /// Whatever it had is nothing once it has to start over.
    pub(super) fn hears(&mut self, change: &Json) {
        let Some(batch) = change.get("batch") else {
            assert_eq!(change, &json!({ "reread": true }));
            self.0.clear();
            return;
        };
        self.reads(&batch["nodes"]);
        for gone in batch["gone"].as_array().unwrap() {
            let at = gone["at"].as_u64().unwrap();
            self.takes(gone["node"].as_str().unwrap(), at, None);
        }
    }

    pub(super) fn has(&self) -> BTreeMap<&str, &Json> {
        let there = self.0.iter();
        there
            .filter_map(|(node, (_, is))| Some((node.as_str(), is.as_ref()?)))
            .collect()
    }
}

#[test]
fn a_page_and_what_follows_it_come_to_what_the_vector_says() {
    holds("canvas_scene", 4, |file| {
        let whole = &mut file["whole"];
        let board = drawn(&whole["files"], &whole["draws"]);
        let nodes: Vec<&crate::scene::doc::Node> = board.doc.nodes().collect();
        let kinds = nodes.iter().map(|it| crate::scene::kinds::word(it.kind));
        let kinds: std::collections::BTreeSet<_> = kinds.collect();
        assert_eq!(kinds.len(), 23, "one of every kind");
        let assets = view::assets_of(&board.doc, nodes.iter().copied());
        let views = nodes.iter().map(|it| view::view(&board.doc, it).unwrap());
        let page = json!({
            "revision": board.revision(), "nodes": views.collect::<Vec<_>>(), "assets": assets,
        });
        whole["reads"] = json!({ "canvas": page });

        each(file, "readings", |case| {
            let mut reader = Reader::default();
            each(case, "hears", |told| {
                if let Some(page) = told.get("page") {
                    reader.reads(page);
                } else {
                    let change = &told["change"];
                    serde_json::from_value::<Change>(change.clone()).unwrap();
                    reader.hears(change);
                }
                let has = reader.has();
                let has = has
                    .iter()
                    .map(|(node, is)| ((*node).to_owned(), is["changed"].clone()));
                told["has"] = has.collect();
            });
        });
        each(file, "refused", |case| {
            let is_none = match (case.get("change"), case.get("present")) {
                (Some(item), None) => prima::op::read::<Change>(&item.to_string()).is_err(),
                (None, Some(item)) => prima::op::read::<Present>(&item.to_string()).is_err(),
                _ => panic!("an item of one stream"),
            };
            assert!(is_none, "{}", case["name"]);
        });
        each(file, "presence", |case| {
            let mut there: BTreeMap<u64, Json> = BTreeMap::new();
            let mut whose = Json::Null;
            each(case, "hears", |told| {
                let item = &told["item"];
                serde_json::from_value::<Present>(item.clone()).unwrap();
                // Another number of its own is another reading.
                if let Some(you) = item.get("you").filter(|you| **you != whose) {
                    whose = you.clone();
                    there.clear();
                }
                for screen in item["left"].as_array().unwrap() {
                    there.remove(&screen.as_u64().unwrap());
                }
                for here in item["here"].as_array().unwrap() {
                    there.insert(here["screen"].as_u64().unwrap(), here["now"].clone());
                }
                let has = there
                    .iter()
                    .map(|(screen, now)| (screen.to_string(), now.clone()));
                told["there"] = has.collect();
            });
        });
    });
}

/// Every reading ends at the home's document, whatever order its pages and
/// the items come in, how late each was read and however often it came.
#[test]
fn a_reader_of_the_vectors_cases_ends_at_the_document() {
    let ops = contracts_json("vectors/canvas_ops.json");
    for case in ops["cases"].as_array().unwrap() {
        let mut reader = Reader::default();
        let mut board = board_of(&case["files"]);
        for step in case["steps"].as_array().unwrap() {
            let (_, then) = done(&mut board, step);
            let Some(then) = then else { continue };
            assert!(matches!(
                serde_json::from_value(then.clone()).unwrap(),
                Change::Batch(Batch { .. })
            ));
            reader.hears(&then);
            let views = board.doc.nodes().map(|it| {
                let view = view::view(&board.doc, it).unwrap();
                (it.id.as_str(), json!(view))
            });
            let views: BTreeMap<_, _> = views.collect();
            let views: BTreeMap<_, _> = views.iter().map(|(node, view)| (*node, view)).collect();
            assert_eq!(reader.has(), views, "{}", case["name"]);
        }
    }
}
