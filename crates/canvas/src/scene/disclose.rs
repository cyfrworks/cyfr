// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a batch would put in front of others, written out for the one card
//! its person is asked on: each operation as it was given, with the node, the
//! kind and the name it is of, and everything that follows from it. Nothing
//! of it is counted in place of being shown.

use std::collections::BTreeSet;

use prima::canvas::NodeId;
use sanctum::cards::{Fact, FactKind};
use serde_json::Value as Json;

use crate::ops::canvas::{Bring, Media, Op};
use crate::scene::batch::Done;
use crate::scene::check::Checked;
use crate::scene::doc::{Asset, Node};
use crate::scene::{kinds, view};

/// The most characters one fact of a card shows.
const PIECE: usize = 512;
const LABEL: &str = "Draws";

/// One line for each operation of `batch` and each thing that follows from
/// it, in that order. `brought` are the files it brings in, in its order.
pub(crate) fn lines(batch: &Checked, done: &Done, brought: &[Asset]) -> Vec<String> {
    let before = done.doc.before();
    let stood = |id: &str| -> Option<&Node> {
        let id = NodeId::parse(id).ok()?;
        match before.get(&id) {
            Some(was) => was.or_else(|| done.doc.get(&id)),
            None => done.doc.get(&id),
        }
    };
    let mut brought = brought.iter();
    let mut lines = Vec::new();
    let mut said: BTreeSet<(String, String)> = BTreeSet::new();
    for op in batch.ops() {
        let whole = serde_json::to_value(op).unwrap_or_default();
        lines.push(match op {
            Op::Add(add) => {
                said.insert((add.node.clone(), String::new()));
                format!("add {}", whole["add"])
            }
            Op::Set(set) => {
                said.extend(written(&set.node, &whole["set"]));
                format!(
                    "set {} {}",
                    called(&set.node, stood(&set.node)),
                    whole["set"]
                )
            }
            Op::Place(place) => {
                let named = called(&place.node, stood(&place.node));
                format!("place {named} {}", whole["place"])
            }
            Op::Remove(id) => format!("remove {}", called(id, stood(id))),
            Op::Bring(bring) => brings(bring, &whole["bring"], brought.next()),
            Op::Undo(undone) => format!("undo {undone}"),
        });
    }
    let is_undo = matches!(batch.ops(), [Op::Undo(_)]);
    for (id, was) in &before {
        let now = done.doc.get(id);
        let is_said = |what: &str| {
            let of = |what: &str| (id.as_str().to_owned(), what.to_owned());
            said.contains(&of("")) || said.contains(&of(what))
        };
        match (was, now) {
            (Some(was), None) => {
                let named = batch
                    .ops()
                    .iter()
                    .any(|op| matches!(op, Op::Remove(removed) if removed == id.as_str()));
                if !named {
                    lines.push(format!("also remove {}", called(id.as_str(), Some(was))));
                }
            }
            (None, Some(now)) if is_undo => {
                let inside = now.inside.as_ref().map(|it| format!(" inside {it}"));
                let inside = inside.unwrap_or_default();
                let named = called(id.as_str(), Some(now));
                lines.push(format!(
                    "bring back {named}{inside} {}",
                    view::props_as_json(now)
                ));
            }
            (Some(was), Some(now)) => {
                if is_undo && was.inside != now.inside {
                    let inside = now.inside.as_ref().map_or("the board", NodeId::as_str);
                    lines.push(format!("put {id} back inside {inside}"));
                }
                lines.extend(others(was, now, is_said));
            }
            (None, _) => {}
        }
    }
    lines
}

/// What of `now` is another than it `was` and no operation said itself.
fn others(was: &Node, now: &Node, is_said: impl Fn(&str) -> bool) -> Vec<String> {
    let mut lines = Vec::new();
    for (what, value) in kinds::each(now.props()) {
        if was.value(&what) != Some(value) && !is_said(&what) {
            lines.push(format!("also set {} {what} to {value}", now.id));
        }
    }
    for (what, _) in kinds::each(was.props()) {
        if now.value(&what).is_none() && !is_said(&what) {
            lines.push(format!("also take {what} out of {}", now.id));
        }
    }
    lines
}

/// Each property of `node` that the `set` operation `whole` says itself.
fn written(node: &str, whole: &Json) -> BTreeSet<(String, String)> {
    let mut said = BTreeSet::new();
    let mut adds = |what: &str| {
        said.insert((node.to_owned(), what.to_owned()));
    };
    for name in kinds::COMMON {
        if whole.get(name).is_some() {
            adds(name);
        }
    }
    let to = whole.get("to").and_then(Json::as_object);
    for own in to.into_iter().flat_map(|it| it.values()) {
        if let Some(own) = own.as_object() {
            kinds::each(own).for_each(|(what, _)| adds(&what));
        }
    }
    let without = whole.get("without").and_then(Json::as_array);
    let without = without.into_iter().flatten().filter_map(Json::as_str);
    without.for_each(adds);
    said
}

/// `bracket (model "Bracket")`.
fn called(id: &str, node: Option<&Node>) -> String {
    let Some(node) = node else {
        return id.to_owned();
    };
    let name = node.props().get("name");
    let name = name.map(|name| format!(" {name}")).unwrap_or_default();
    format!("{id} ({}{name})", kinds::word(node.kind))
}

const fn media(media: Media) -> &'static str {
    match media {
        Media::Glb => "glb",
        Media::Vrm => "vrm",
        Media::Png => "png",
        Media::Jpeg => "jpeg",
        Media::Webp => "webp",
        Media::Ktx2 => "ktx2",
    }
}

/// A file by all that is known of it but what it looks like: its path, its
/// kind, its size, its hash, how large its picture is, and what every part
/// and movement of it is called.
fn brings(bring: &Bring, whole: &Json, asset: Option<&Asset>) -> String {
    let Some(asset) = asset else {
        return format!("bring {} {whole}", bring.asset);
    };
    let mut line = format!(
        "bring {whole} which is {} of {} bytes, {}",
        media(asset.media),
        asset.size,
        asset.blob
    );
    if let Some((width, height)) = asset.edges {
        line.push_str(&format!(", {width} by {height} pixels"));
    }
    let names = |names: Vec<&str>| Json::from(names).to_string();
    if let Some(model) = &asset.model {
        let parts = asset.parts.iter();
        let parts = parts.filter_map(|at| asset.names().part(at)).collect();
        line.push_str(&format!(", {} parts called {}", model.parts, names(parts)));
        let plays = asset.names().plays.iter().map(String::as_str).collect();
        line.push_str(&format!(", movements called {}", names(plays)));
    }
    line
}

/// `lines` as facts of a card, in their order: as many to a fact as it holds
/// whole, and one that is longer than a fact in as many as it takes.
pub(crate) fn facts(lines: &[String]) -> Vec<Fact> {
    let mut values: Vec<String> = Vec::new();
    for line in lines {
        // What nobody would see in it is spelled out first: that is longer.
        let line = Fact::written(LABEL, line).value;
        let length = line.chars().count();
        if let Some(last) = values.last_mut()
            && last.chars().count() + 3 + length <= PIECE
        {
            last.push_str(" · ");
            last.push_str(&line);
            continue;
        }
        let mut left = line.chars();
        loop {
            let piece: String = left.by_ref().take(PIECE).collect();
            if piece.is_empty() {
                break;
            }
            values.push(piece);
        }
    }
    let fact = |value| Fact {
        label: LABEL.to_owned(),
        value,
        untrusted: true,
        kind: FactKind::Plain,
    };
    values.into_iter().map(fact).collect()
}
