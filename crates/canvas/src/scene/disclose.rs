// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a batch would put in front of others, written out for the one card
//! its person is asked on: each operation in words, with the node, and the kind
//! and the name of what stands there by then, every property it gives, and
//! everything that follows from it. Nothing of it is counted in place of being
//! shown, or left out of it: the operation can be read back from its line.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::LazyLock;

use prima::Operation;
use prima::canvas::NodeId;
use prima::words::counted;
use sanctum::cards::{Fact, FactKind};
use serde_json::{Map, Value as Json};

use crate::ops::canvas::{Bring, CanvasApply, Media, Op};
use crate::scene::batch::Done;
use crate::scene::check::Checked;
use crate::scene::doc::{Asset, Node};
use crate::scene::kinds;

/// The most characters one fact of a card shows.
const PIECE: usize = 512;
const LABEL: &str = "On the canvas";

/// One line for each operation of `batch` and each thing that follows from
/// it, in that order. `brought` are the files it brings in, in its order.
pub(crate) fn lines(batch: &Checked, done: &Done, brought: &[Asset]) -> Vec<String> {
    let before = done.doc.before();
    let stood_first = |id: &str| -> Option<Stands> {
        let id = NodeId::parse(id).ok()?;
        let was = before.get(&id).copied();
        was.unwrap_or_else(|| done.doc.get(&id)).map(Stands::of)
    };
    // What the operations so far have put under a name, or called what stood there.
    let mut since: BTreeMap<&str, Stands> = BTreeMap::new();
    // What stood under these names before the batch is taken away by an operation.
    let mut removed: BTreeSet<&str> = BTreeSet::new();
    let mut brought = brought.iter();
    let mut lines = Vec::new();
    let mut said: BTreeSet<(String, String)> = BTreeSet::new();
    for op in batch.ops() {
        let whole = serde_json::to_value(op).unwrap_or_default();
        let stood = |id: &str| since.get(id).cloned().or_else(|| stood_first(id));
        lines.push(match op {
            Op::Add(add) => {
                let whole = &whole["add"];
                let (kind, own) = of_kind(&whole["is"]);
                let gives = gives(kind, own, whole);
                let stands = Stands {
                    kind: kind.to_owned(),
                    is_new: true,
                    name: whole.get("name").cloned(),
                };
                since.insert(&add.node, stands);
                format!("add {} ({}){gives}", add.node, in_words(kind))
            }
            Op::Set(set) => {
                let whole = &whole["set"];
                let says = written(&set.node, whole);
                let (kind, own) = of_kind(&whole["to"]);
                let gives = gives(kind, own, whole);
                let stood = stood(&set.node);
                let line = format!("change {}{gives}", called(&set.node, stood.as_ref()));
                if let Some(stands) = stood
                    && says.contains(&(set.node.clone(), "name".to_owned()))
                {
                    let name = whole.get("name").cloned();
                    since.insert(&set.node, Stands { name, ..stands });
                }
                said.extend(says);
                line
            }
            Op::Place(place) => {
                let gives = gives("", None, &whole["place"]);
                let stood = stood(&place.node);
                format!("move {}{gives}", called(&place.node, stood.as_ref()))
            }
            Op::Remove(id) => {
                // Whatever has the name of one that fell with another was added since.
                if since.get(id.as_str()).is_none_or(|it| !it.is_new) {
                    removed.insert(id);
                }
                format!("remove {}", called(id, stood(id).as_ref()))
            }
            Op::Bring(bring) => brings(bring, brought.next()),
            Op::Undo(undone) => format!("undo what was done at revision {undone}"),
        });
    }
    let is_undo = matches!(batch.ops(), [Op::Undo(_)]);
    for (id, was) in &before {
        let now = done.doc.get(id);
        if let (Some(was), Some(now)) = (was, now)
            && was.made == now.made
        {
            if is_undo && was.inside != now.inside {
                let inside = now.inside.as_ref().map_or("the canvas", NodeId::as_str);
                lines.push(format!("put {id} back into {inside}"));
            }
            let is_said = |what: &str| said.contains(&(id.as_str().to_owned(), what.to_owned()));
            lines.extend(others(was, now, is_said));
            continue;
        }
        // What stood there is gone, also where another has its name now.
        if let Some(was) = was
            && !removed.contains(id.as_str())
        {
            let named = called(id.as_str(), Some(&Stands::of(was)));
            lines.push(format!("also remove {named}"));
        }
        if let Some(now) = now
            && is_undo
        {
            let inside = now.inside.as_ref().map(|it| format!(" inside {it}"));
            let inside = inside.unwrap_or_default();
            let named = called(id.as_str(), Some(&Stands::of(now)));
            let gives = gives(kinds::word(now.kind), Some(now.props()), &Json::Null);
            lines.push(format!("bring back {named}{inside}{gives}"));
        }
    }
    lines
}

/// What of `now` is another than it `was` and no operation said itself.
fn others(was: &Node, now: &Node, is_said: impl Fn(&str) -> bool) -> Vec<String> {
    let mut lines = Vec::new();
    for (what, value) in kinds::each(now.props()) {
        if was.value(&what) != Some(value) && !is_said(&what) {
            let value = worded(&place(kinds::word(now.kind), name_of(&what)), value);
            lines.push(format!(
                "also change {}: {}: {value}",
                now.id,
                property(&what)
            ));
        }
    }
    for (what, _) in kinds::each(was.props()) {
        if now.value(&what).is_none() && !is_said(&what) {
            lines.push(format!("also clear {} of {}", property(&what), now.id));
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

/// What stands under a name, as the card calls it.
#[derive(Clone)]
struct Stands {
    kind: String,
    name: Option<Json>,
    /// It was added by the batch itself.
    is_new: bool,
}

impl Stands {
    /// `node`, which no operation of the batch added.
    fn of(node: &Node) -> Self {
        Self {
            kind: kinds::word(node.kind).to_owned(),
            name: node.props().get("name").cloned(),
            is_new: false,
        }
    }
}

/// `bracket (model "Bracket")`.
fn called(id: &str, stands: Option<&Stands>) -> String {
    let Some(Stands { kind, name, .. }) = stands else {
        return id.to_owned();
    };
    let name = name.as_ref().map(|name| format!(" {name}"));
    format!("{id} ({}{})", in_words(kind), name.unwrap_or_default())
}

/// The kind of an item that is `is` something, and what that holds.
fn of_kind(is: &Json) -> (&str, Option<&Map<String, Json>>) {
    let held = is.as_object().and_then(|it| it.iter().next());
    held.map_or(("", None), |(kind, own)| (kind, own.as_object()))
}

/// Every property an item is given by the operation `whole`, each with its value:
/// its `own`, which those of its `kind` have, and then those that any item has.
fn gives(kind: &str, own: Option<&Map<String, Json>>, whole: &Json) -> String {
    let every = whole.as_object().into_iter().flatten();
    let every = every.filter(|(name, _)| !matches!(name.as_str(), "node" | "is" | "to"));
    let own = own.into_iter().flatten();
    let own = own.map(|(name, value)| member(name, &place(kind, name), value));
    let all: Vec<_> = own
        .chain(every.map(|(name, value)| member(name, name, value)))
        .collect();
    if all.is_empty() {
        return String::new();
    }
    format!(": {}", all.join(", "))
}

/// The property `name`, which stands at `place`, with its value.
fn member(name: &str, place: &str, value: &Json) -> String {
    format!("{}: {}", in_words(name), worded(place, value))
}

/// Where the property `name` of an item of `kind` stands: by its kind, or by itself
/// where any item has it.
fn place(kind: &str, name: &str) -> String {
    if kinds::COMMON.contains(&name) {
        name.to_owned()
    } else {
        format!("{kind}.{name}")
    }
}

/// The word of a property, a kind or one of a few values, as it is read.
fn in_words(word: &str) -> String {
    word.replace('_', " ")
}

/// The name of the property `what`, without which entry of it that is.
fn name_of(what: &str) -> &str {
    what.split_once('.').map_or(what, |(name, _)| name)
}

/// The property `what`, which names the entry of a list after a dot.
fn property(what: &str) -> String {
    match what.split_once('.') {
        None => in_words(what),
        Some((name, entry)) => format!("{} {}", in_words(name), Json::from(entry)),
    }
}

/// What is one of a few values, with those, as the catalog has them: such a value is
/// the canvas's own word. Each by where it stands, its kind and every property down to
/// it: what is one of a few in one place is anybody's text under the same name in
/// another.
static FEW: LazyLock<BTreeMap<String, BTreeSet<String>>> = LazyLock::new(|| {
    fn finds(schema: &Json, at: &[&str], few: &mut BTreeMap<String, BTreeSet<String>>) {
        let values = schema.get("enum").and_then(Json::as_array);
        for value in values.into_iter().flatten().filter_map(Json::as_str) {
            // Past the operations, which one it is, and what it says the kind by.
            let place = match at {
                [_, _, "is" | "to", place @ ..] | [_, _, place @ ..] => place.join("."),
                _ => continue,
            };
            few.entry(place).or_default().insert(value.to_owned());
        }
        match schema {
            Json::Object(held) => {
                for (name, held) in held {
                    match held.as_object().filter(|_| name == "properties") {
                        None => finds(held, at, few),
                        Some(properties) => {
                            for (name, held) in properties {
                                finds(held, &[at, &[name]].concat(), few);
                            }
                        }
                    }
                }
            }
            Json::Array(held) => held.iter().for_each(|it| finds(it, at, few)),
            Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) => {}
        }
    }
    let mut few = BTreeMap::new();
    let schema = CanvasApply::DECL.args_schema.unwrap_or_default();
    let schema = serde_json::from_str(schema).unwrap_or_default();
    finds(&schema, &[], &mut few);
    few
});

/// Whether `value` is one of a few that may stand at `place`.
pub(crate) fn is_word(place: &str, value: &str) -> bool {
    FEW.get(place).is_some_and(|few| few.contains(value))
}

/// What is given at `place`. A text stands between quotes, so that nobody's words
/// read as the card's. Whatever holds others is in brackets.
fn worded(place: &str, value: &Json) -> String {
    match value {
        Json::Null => "nothing".to_owned(),
        Json::Bool(yes) => if *yes { "yes" } else { "no" }.to_owned(),
        Json::String(what) if place == "without" => property(what),
        Json::String(word) if is_word(place, word) => in_words(word),
        Json::Number(_) | Json::String(_) => value.to_string(),
        Json::Array(items) if items.is_empty() => "none".to_owned(),
        Json::Array(items) => {
            let items: Vec<_> = items.iter().map(|it| worded(place, it)).collect();
            format!("({})", items.join(", "))
        }
        Json::Object(held) => {
            let held = held.iter();
            let held = held.map(|(name, value)| member(name, &format!("{place}.{name}"), value));
            format!("({})", held.collect::<Vec<_>>().join(", "))
        }
    }
}

const fn media(media: Media) -> &'static str {
    match media {
        Media::Glb => "a 3D model (GLB)",
        Media::Vrm => "an avatar (VRM)",
        Media::Png => "a picture (PNG)",
        Media::Jpeg => "a picture (JPEG)",
        Media::Webp => "a picture (WebP)",
        Media::Ktx2 => "a texture (KTX2)",
    }
}

/// A file by all that is known of it but what it looks like: its path, its
/// kind, its size, its hash, how large its picture is, and what every part
/// and movement of it is called.
fn brings(bring: &Bring, asset: Option<&Asset>) -> String {
    let Bring {
        asset: id,
        file,
        seen,
    } = bring;
    let file = Json::from(&**file);
    let mut line = format!("bring in your file {file} at revision {seen} as {id}");
    let Some(asset) = asset else {
        return line;
    };
    let (media, size, blob) = (media(asset.media), asset.size, asset.blob);
    line.push_str(&format!(": {media} of {}, {blob}", counted(size, "byte")));
    if let Some((width, height)) = asset.edges {
        line.push_str(&format!(", {width} by {height} pixels"));
    }
    let names = |names: Vec<&str>| worded("", &Json::from(names));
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
