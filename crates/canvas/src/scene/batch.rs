// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One batch, from what was checked of it to the canvas it leaves: done as a
//! whole, or not at all.

use std::collections::BTreeSet;

use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::{Refusal, ScopeSet};
use serde_json::{Map, Value as Json, json};

use crate::ops::canvas::{Add, Kind, Media, Op, OutlinedKind, Place, Set};
use crate::scene::check::Checked;
use crate::scene::doc::{Asset, By, Doc, Node, Used};
use crate::scene::draft::{Draft, News, Since, Step, Stop};
use crate::scene::refusals::{self as no, at};
use crate::scene::undo::{self, Piece};
use crate::scene::{bounds, digests, kinds, layout, needs};

/// What a batch comes to.
#[derive(Debug)]
pub(crate) enum Outcome {
    Done(Box<Done>),
    /// Nothing is done: these are newer than what its writer had read, or
    /// there no more. With every node it would have touched, which is what
    /// the answer was worked out from.
    Changed {
        doc: Box<Doc>,
        newer: Vec<News>,
        touched: BTreeSet<NodeId>,
    },
}

/// A canvas as a batch leaves it.
#[derive(Debug)]
pub(crate) struct Done {
    pub(crate) doc: Doc,
    pub(crate) revision: u64,
    pub(crate) by: By,
    /// What was newer and is written over, and what fell with a file it was
    /// of; or, of an undo, what is left.
    pub(crate) replaced: Vec<News>,
    /// What undoes it.
    pub(crate) pieces: Vec<Piece>,
    /// Every node it wrote, moved or removed.
    pub(crate) touched: BTreeSet<NodeId>,
    /// The assets it brought in.
    pub(crate) brought: BTreeSet<String>,
}

/// Who writes, and what each write of theirs is made from.
#[derive(Debug, Clone)]
pub(crate) struct Writing {
    pub(crate) by: By,
    pub(crate) sources: ScopeSet,
}

/// What a batch that undoes is given of what is kept.
#[derive(Debug, Clone)]
pub(crate) enum Kept {
    /// The batch undoes nothing.
    Unasked,
    /// It is kept no more, or never was.
    Gone,
    /// Who made the revision, and what undoes it.
    There { by: By, pieces: Vec<Piece> },
}

/// Does `batch` to `doc`. `brought` are the files it brings in, in its order,
/// each inspected.
pub(crate) fn apply(
    doc: Doc,
    batch: &Checked,
    writing: Writing,
    brought: Vec<Asset>,
    kept: Kept,
) -> Result<Outcome, Refusal> {
    if batch.base() > doc.revision {
        return Err(no::REVISION_UNKNOWN);
    }
    if let [Op::Undo(undone)] = batch.ops() {
        return undoes(doc, *undone, writing, kept);
    }
    let Writing { by, sources } = writing;
    let mut draft = Draft::new(doc, by, Since::Read(batch.base()), sources);
    draft.known.clone_from(batch.known());
    let mut brought = brought.into_iter();
    let mut brings = BTreeSet::new();
    for (nth, op) in batch.ops().iter().enumerate() {
        let step = match op {
            Op::Add(add) => draft.add(add),
            Op::Set(set) => draft.set(set),
            Op::Place(place) => draft.place(place),
            Op::Remove(id) => draft.remove(id),
            Op::Bring(_) => brought
                .next()
                .ok_or(Stop::Refused(no::INCONSISTENT))
                .and_then(|asset| {
                    brings.insert(asset.id.clone());
                    draft.bring(asset)
                }),
            Op::Undo(_) => Err(no::UNDO_ALONE.into()),
        };
        draft.settles(step).map_err(|why| at(nth, why))?;
    }
    if draft.stops.is_empty() {
        draft.holds_results();
        let missing = draft.without_parts();
        let missing = missing.iter().map(|(id, what)| draft.news(id, what, 0, by));
        draft.stops = draft.stops.iter().cloned().chain(missing).collect();
    }
    if !draft.stops.is_empty() {
        return Ok(draft.changed());
    }
    draft.done(brings).map(|done| Outcome::Done(Box::new(done)))
}

fn undoes(doc: Doc, undone: u64, writing: Writing, kept: Kept) -> Result<Outcome, Refusal> {
    if undone > doc.revision {
        return Err(no::REVISION_UNKNOWN);
    }
    let Kept::There { by, pieces } = kept else {
        return Err(no::HISTORY_GONE);
    };
    let is_own = by.person == writing.by.person && (writing.by.is_hand() || !by.is_hand());
    if !is_own {
        return Err(no::NOT_YOURS);
    }
    let mut draft = Draft::new(doc, writing.by, undo::since(undone), writing.sources);
    draft.undoes(&pieces)?;
    if draft.pieces.is_empty() {
        draft.stops = std::mem::take(&mut draft.replaced);
        return Ok(draft.changed());
    }
    let done = draft.done(BTreeSet::new())?;
    Ok(Outcome::Done(Box::new(done)))
}

/// What a person did with the control `control`, as `used` says: it writes one
/// property of a node, or none. It is a batch like any other.
pub(crate) fn writes(
    doc: Doc,
    writing: Writing,
    writes: Option<(&NodeId, &str, Json)>,
    (control, used): (&NodeId, Used),
) -> Result<Outcome, Refusal> {
    let since = Since::Read(doc.revision);
    let mut draft = Draft::new(doc, writing.by, since, writing.sources);
    if let Some((id, what, value)) = writes {
        let step = draft.touches(id, what);
        let step = step.and_then(|()| draft.puts(id, what, Some(value)));
        draft.settles(step)?;
    }
    if !draft.stops.is_empty() {
        return Ok(draft.changed());
    }
    if let Some(mut node) = draft.doc.get(control).cloned() {
        node.used = Some(used);
        draft.doc.put(node);
        draft.is_seen_anew(control);
    }
    let done = draft.done(BTreeSet::new())?;
    Ok(Outcome::Done(Box::new(done)))
}

impl Draft {
    fn changed(mut self) -> Outcome {
        // Nothing of it was done.
        self.doc.back_to(0);
        Outcome::Changed {
            doc: Box::new(self.doc),
            newer: self.stops,
            touched: self.touched,
        }
    }

    fn add(&mut self, add: &Add) -> Step<()> {
        let id = Self::id(&add.node)?;
        let (kind, mut props) = kinds::untyped(&add.is).ok_or(no::INCONSISTENT)?;
        if let Some(name) = &add.name {
            props.insert("name".to_owned(), name.as_str().into());
        }
        if let Some(rect) = &add.rect {
            props.insert("rect".to_owned(), untyped(rect)?);
        }
        if let Some(align) = &add.align_to {
            props.insert("align_to".to_owned(), untyped(align)?);
        }
        // A list of nothing is as if nobody had written one.
        props.retain(|name, value| {
            !(kinds::is_keyed(name) && value.as_array().is_some_and(Vec::is_empty))
        });
        self.adds(&id, kind, add.at.as_ref(), props)?;
        self.gives_result(id, &add.is);
        Ok(())
    }

    /// Remembers that the batch gives the model `id` an asset: what that is
    /// of, and what it is said to be of, is only known once the batch is done.
    fn gives_result(&mut self, id: NodeId, kind: &Kind) {
        if matches!(kind, Kind::Model(model) if model.asset.is_some()) {
            self.results.insert(id);
        }
    }

    /// Each property is a piece of its own in what undoes it.
    fn set(&mut self, set: &Set) -> Step<()> {
        let id = Self::id(&set.node)?;
        self.touched.insert(id.clone());
        let node = self.named(&id)?;
        let kind = node.kind;
        let mut to = match &set.to {
            Some(to) => {
                let (named, props) = kinds::untyped(to).ok_or(no::INCONSISTENT)?;
                if named != kind {
                    return Err(self.is_other(node, "kind"));
                }
                props
            }
            None => Map::new(),
        };
        // First, so that what it unlocks it may write.
        if let Some(locked) = set.locked {
            self.writes_one(&id, "locked", locked.then_some(Json::Bool(true)))?;
        }
        if let Some(hidden) = set.hidden {
            self.writes_one(&id, "hidden", hidden.then_some(Json::Bool(true)))?;
        }
        if let Some(name) = &set.name {
            self.writes_one(&id, "name", Some(name.as_str().into()))?;
        }
        if let Some(rect) = &set.rect {
            self.merges(&id, "rect", untyped(rect)?)?;
        }
        if let Some(align) = &set.align_to {
            self.writes_one(&id, "align_to", Some(untyped(align)?))?;
        }
        // A result and what it says it was made from are one claim, and go
        // back as one, with whatever was carried over to it.
        let asset = to.remove("asset").filter(|_| kind == OutlinedKind::Model);
        if let Some(asset) = asset.as_ref().and_then(Json::as_str) {
            self.touches(&id, "asset")?;
            self.names(&id, "asset", &Json::from(asset))?;
            self.reassigns(&id, asset)?;
            if let Some(made_from) = to.remove("made_from") {
                self.touches(&id, "made_from")?;
                self.puts(&id, "made_from", Some(made_from))?;
            }
            self.seals();
        }
        for (name, value) in to {
            match value {
                Json::Array(entries) if kinds::is_keyed(&name) => {
                    for entry in entries {
                        let key = kinds::key_of(&name, &entry).ok_or(no::NAME)?;
                        self.merges(&id, &format!("{name}.{key}"), entry)?;
                    }
                }
                value => self.writes_one(&id, &name, Some(value))?,
            }
        }
        for what in set.without.iter().flatten() {
            self.takes_out(&id, kind, what)?;
        }
        if let Some(to) = &set.to {
            self.gives_result(id, to);
        }
        Ok(())
    }

    fn writes_one(&mut self, id: &NodeId, what: &str, value: Option<Json>) -> Step<()> {
        self.touches(id, what)?;
        if let Some(value) = &value {
            self.names(id, what, value)?;
        }
        self.puts(id, what, value)?;
        self.seals();
        Ok(())
    }

    /// Writes the members `given` gives, and leaves the others as they are.
    fn merges(&mut self, id: &NodeId, what: &str, given: Json) -> Step<()> {
        let there = self.doc.get(id).and_then(|node| node.value(what)).cloned();
        let whole = match (there, given) {
            (Some(Json::Object(mut there)), Json::Object(given)) => {
                there.extend(given);
                Json::Object(there)
            }
            (_, given) => given,
        };
        self.writes_one(id, what, Some(whole))
    }

    /// Takes `what` out of the node `id`, and with a parameter every control
    /// that moves it.
    fn takes_out(&mut self, id: &NodeId, kind: OutlinedKind, what: &str) -> Step<()> {
        if !kinds::may_be_without(kind, what) {
            return Err(no::WITHOUT.into());
        }
        let node = self.named(id)?;
        let whole = if kinds::is_keyed(what) {
            let entries = kinds::each(node.props()).map(|(it, _)| it);
            let of_it = |it: &String| it.split_once('.').is_some_and(|(list, _)| list == what);
            entries.filter(of_it).collect()
        } else {
            vec![what.to_owned()]
        };
        for what in whole {
            for moved_by in self.controls_of(id, &what) {
                self.removes(&[moved_by])?;
                self.seals();
            }
            self.writes_one(id, &what, None)?;
        }
        Ok(())
    }

    /// The controls that move the parameter `what` of `id`.
    pub(crate) fn controls_of(&self, id: &NodeId, what: &str) -> Vec<NodeId> {
        let Some(param) = what.strip_prefix("params.") else {
            return Vec::new();
        };
        let moves = |node: &&Node| {
            let moves = node.value("moves");
            moves.is_some_and(|it| *it == json!({ "node": id.as_str(), "param": param }))
        };
        let holders = self.doc.holders(id).filter(moves);
        holders.map(|it| it.id.clone()).collect()
    }

    fn place(&mut self, place: &Place) -> Step<()> {
        let id = Self::id(&place.node)?;
        self.touched.insert(id.clone());
        let node = self.named(&id)?;
        let (kind, was_in_scene) = (node.kind, self.doc.is_in_scene(&id));
        let (inside, order) = self.spot(&id, kind, Some(&place.at))?;
        if let Some(inside) = &inside {
            let below = self.doc.below(&id);
            if *inside == id || below.iter().any(|it| it.id == *inside) {
                return Err(no::INSIDE_ITSELF.into());
            }
        }
        // What either holds never goes from the one to the other.
        let scene = inside.as_ref().and_then(|it| self.doc.scene_of(it));
        if scene.is_some() != was_in_scene {
            return Err(no::NOT_HELD.into());
        }
        self.touches(&id, "place")?;
        self.moves(&id, inside, order)
    }

    fn remove(&mut self, id: &str) -> Step<()> {
        let id = Self::id(id)?;
        self.touched.insert(id.clone());
        self.named(&id)?;
        self.removes(&[id])
    }

    fn bring(&mut self, asset: Asset) -> Step<()> {
        match self.doc.assets.get(&asset.id) {
            Some(held) if held.blob != asset.blob => Err(no::ASSET_TAKEN.into()),
            // It is there, from whoever brought it first, and from these.
            Some(held) => {
                let mut held = held.clone();
                held.sources.absorb(&asset.sources);
                self.doc.assets.insert(held.id.clone(), held);
                Ok(())
            }
            None => {
                self.doc.assets.insert(asset.id.clone(), asset);
                Ok(())
            }
        }
    }

    /// Whether each asset the batch gave a model with a recipe is said to be
    /// made from what that recipe is, both as the batch leaves them. One of an
    /// earlier recipe is not taken, and neither is one of which the batch does
    /// not say, or takes back what it said.
    fn holds_results(&mut self) {
        let results = std::mem::take(&mut self.results);
        for id in &results {
            let Some(node) = self.doc.get(id).filter(|it| it.text("asset").is_some()) else {
                continue;
            };
            let Some(source) = digests::source(node) else {
                continue;
            };
            let is_said = node
                .mark("made_from")
                .is_some_and(|it| it.at == self.revision);
            let made_from = node.text("made_from").filter(|_| is_said);
            if made_from.map(Digest::parse) == Some(Ok(source)) {
                continue;
            }
            // Whoever wrote the recipe or a parameter last.
            let marks = node.bag.held().marks.iter();
            let marks = marks.filter(|(it, _)| *it == "recipe" || it.starts_with("params."));
            let last = marks.map(|(_, mark)| mark).max_by_key(|mark| mark.at);
            let (at, by) = last.map_or((0, self.by), |it| (it.at.min(self.doc.revision), it.by));
            let news = self.news(id, "made_from", at, by);
            self.stops.push(news);
        }
        self.results = results;
    }

    /// Each part and each movement that the batch names of a model and that is
    /// none of the file that model shows then.
    pub(crate) fn without_parts(&self) -> Vec<(NodeId, String)> {
        let mut missing = Vec::new();
        for node in self.touched.iter().filter_map(|id| self.doc.get(id)) {
            let written = |what: &str| node.mark(what).is_some_and(|it| it.at == self.revision);
            let asset = node.text("asset").and_then(|it| self.doc.assets.get(it));
            for (what, value) in kinds::each(node.props()).filter(|(what, _)| written(what)) {
                let is_there = match what.as_str() {
                    "plays" => asset.is_some_and(|it| {
                        it.plays
                            .iter()
                            .any(|name| Some(name.as_str()) == value.as_str())
                    }),
                    _ if what.starts_with("parts.") => {
                        let index = value.get("node_index").and_then(Json::as_u64);
                        asset
                            .zip(index)
                            .is_some_and(|(it, at)| it.part(at).is_some())
                    }
                    _ => true,
                };
                if !is_there {
                    missing.push((node.id.clone(), what));
                }
            }
        }
        missing
    }

    /// What of the canvas is another now since something it is told with is:
    /// a control's face by the parameter it moves, a measure's length by where
    /// what it holds is.
    fn ripples(&mut self) {
        let touched: Vec<NodeId> = self.touched.iter().cloned().collect();
        let mut others = BTreeSet::new();
        for id in &touched {
            let Some(node) = self.doc.get(id) else {
                continue;
            };
            // What is inside it is somewhere else with it, and holds the
            // figures it did.
            let within = self.doc.below(id).into_iter().map(|it| (&it.id, false));
            for (id, is_itself) in within.chain([(&node.id, true)]) {
                let told = self.doc.holders(id).filter(|it| {
                    let with = match it.kind {
                        OutlinedKind::Measure => true,
                        OutlinedKind::Slider | OutlinedKind::Toggle => is_itself,
                        _ => false,
                    };
                    with && it.changed != self.revision
                });
                others.extend(told.map(|it| it.id.clone()));
            }
        }
        for id in others {
            self.is_seen_anew(&id);
        }
    }

    /// Raises when the node `id` changed: it is told otherwise now, and
    /// nobody wrote any of it. Who wrote it last is who did before, so nobody
    /// who presses something is said to have drawn it.
    fn is_seen_anew(&mut self, id: &NodeId) {
        if let Some(node) = self.doc.get(id) {
            let mut node = node.clone();
            node.changed = self.revision;
            self.doc.put(node);
        }
    }

    /// Holds what the batch leaves to every rule, and lays it out.
    fn done(mut self, brought: BTreeSet<String>) -> Result<Done, Refusal> {
        for id in &self.touched {
            if let Some(node) = self.doc.get(id) {
                needs::hold(&self.doc, node)?;
            }
        }
        let weighed: Vec<Node> = self
            .touched
            .iter()
            .filter_map(|id| self.doc.get(id).cloned())
            .collect();
        for mut node in weighed {
            let was = self.doc.before().get(&node.id).copied().flatten();
            node.weight = bounds::weigh(&node, was, &self.known)?;
            self.doc.put(node);
        }
        needs::hold_names(&self.doc, &self.touched)?;
        layout::check(&self.doc, &self.touched)?;
        self.ripples();
        for id in layout::lay(&mut self.doc, &self.touched) {
            self.is_seen_anew(&id);
        }
        bounds::hold(&self.doc, &brought)?;
        let pieces = self.undoing();
        // What came and went within the batch was never there to anyone.
        let touched = self.doc.before().into_iter();
        let touched = touched.filter(|(id, was)| was.is_some() || self.doc.has(id));
        let touched: BTreeSet<NodeId> = touched.map(|(id, _)| id.clone()).collect();
        for id in &touched {
            if let Some(node) = self.doc.get(id) {
                bounds::fits(&self.doc, node)?;
            }
        }
        Ok(Done {
            revision: self.revision,
            by: self.by,
            replaced: self.replaced,
            pieces,
            touched,
            brought,
            doc: self.doc,
        })
    }
}

/// A part of an operation as the JSON a node keeps.
fn untyped(value: &impl serde::Serialize) -> Step<Json> {
    serde_json::to_value(value).map_err(|_| no::INCONSISTENT.into())
}

/// Whether a node of `kind` may show an asset of `media`.
pub(crate) const fn shows(kind: OutlinedKind, what_is_texture: bool, media: Media) -> bool {
    match (kind, media) {
        (OutlinedKind::Model, Media::Glb | Media::Vrm) => !what_is_texture,
        (_, Media::Glb | Media::Vrm) => false,
        (OutlinedKind::Image, Media::Ktx2) => false,
        (OutlinedKind::Model, _) => what_is_texture,
        _ => true,
    }
}
