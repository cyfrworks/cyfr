// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One batch, from what was checked of it to the canvas it leaves: done as a
//! whole, or not at all.

use std::collections::{BTreeMap, BTreeSet};

use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::{Refusal, ScopeSet};
use serde_json::{Map, Value as Json, json};

use crate::ops::canvas::{Add, Kind, Op, OutlinedKind, Place, Set};
use crate::scene::check::Checked;
use crate::scene::doc::{Asset, By, Doc, Node, Used, Weight};
use crate::scene::draft::{Draft, News, Since, Step, Stop};
use crate::scene::refusals::{self as no, at};
use crate::scene::undo::{self, Piece, Put};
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
    /// Of those that are gone again by an undo: the revision that had removed
    /// each before, or 0.
    pub(crate) again: BTreeMap<NodeId, u64>,
}

#[cfg(any(test, feature = "testkit"))]
impl Done {
    /// The document with what its rows would have of what went.
    pub(crate) fn keeps_gone(&self, doc: &mut Doc) {
        (doc.gone, doc.went) = (self.doc.gone.clone(), self.doc.went.clone());
        for (id, was) in self.doc.before() {
            let now = self.doc.get(id);
            if was.map(|it| it.made) == now.map(|it| it.made) {
                continue;
            }
            if let Some(was) = was {
                let went = self.again.get(id).copied().unwrap_or(self.revision);
                doc.went.insert((id.clone(), was.made), went);
            }
            if let Some(now) = now {
                doc.went.remove(&(id.clone(), now.made));
                doc.gone.remove(id);
            } else {
                let (at, by) = (self.revision, self.by);
                doc.gone
                    .insert(id.clone(), crate::scene::doc::Gone { at, by });
            }
        }
    }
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
    for (nth, op) in batch.ops().iter().enumerate() {
        let step = match op {
            Op::Add(add) => draft.add(add),
            Op::Set(set) => draft.set(set),
            Op::Place(place) => draft.place(place),
            Op::Remove(id) => draft.remove(id),
            Op::Bring(_) => brought
                .next()
                .ok_or(Stop::Refused(no::INCONSISTENT))
                .and_then(|asset| draft.bring(asset)),
            Op::Undo(_) => Err(no::UNDO_ALONE.into()),
        };
        draft.settles(step).map_err(|why| at(nth, why))?;
    }
    if draft.stops.is_empty() {
        draft.holds_results();
        let missing = draft.without_parts(&draft.touched).into_iter();
        let missing = missing.map(|(id, what)| draft.is_none(&id, &what));
        let missing: Vec<_> = missing.collect();
        draft.stops.extend(missing);
    }
    draft.done()
}

/// The node that `value`, which is given to the property `what`, names.
fn holds(what: &str, value: &Json) -> Option<NodeId> {
    NodeId::parse(kinds::holding(what, value)?.node).ok()
}

/// Every node that `batch` names, whether or not it is there.
pub(crate) fn names_nodes(batch: &Checked) -> BTreeSet<NodeId> {
    let mut named = BTreeSet::new();
    for op in batch.ops() {
        let (own, at, align, is) = match op {
            Op::Add(add) => (None, add.at.as_ref(), add.align_to.as_ref(), Some(&add.is)),
            Op::Set(set) => (
                Some(&set.node),
                None,
                set.align_to.as_ref(),
                set.to.as_ref(),
            ),
            Op::Place(place) => (Some(&place.node), Some(&place.at), None, None),
            Op::Remove(node) => (Some(node), None, None, None),
            Op::Bring(_) | Op::Undo(_) => continue,
        };
        let at = at.into_iter().flat_map(|it| [&it.inside, &it.after]);
        let ids = own.into_iter().chain(at.flatten());
        let ids = ids.chain(align.map(|it| &it.node));
        named.extend(ids.filter_map(|it| NodeId::parse(it).ok()));
        if let Some((_, props)) = is.and_then(kinds::untyped) {
            named.extend(kinds::values(&props).filter_map(|(what, it)| holds(what, it)));
        }
    }
    named
}

/// Every node that is not there and that `batch` goes by: it may say that they
/// are gone, and since when. Where it undoes, those that `kept` names, and all
/// that it is about: one of that id that is there may be another.
pub(crate) fn asks_gone(doc: &Doc, batch: &Checked, kept: &Kept) -> BTreeSet<NodeId> {
    let (mut asked, mut about) = (names_nodes(batch), BTreeSet::new());
    let pieces = match kept {
        Kept::There { pieces, .. } => &pieces[..],
        Kept::Unasked | Kept::Gone => &[],
    };
    for put in pieces.iter().flat_map(|it| &it.puts) {
        about.extend(put.of());
        match put {
            Put::Value {
                what, value, holds, ..
            } => {
                asked.extend(holds.iter().map(|it| it.node.id.clone()));
                asked.extend(value.as_ref().and_then(|it| self::holds(what, it)));
            }
            Put::Place { inside, .. } => asked.extend(inside.iter().map(|it| it.id.clone())),
            Put::Restore { nodes, .. } => {
                let holds = nodes.iter().flat_map(|it| &it.holds);
                asked.extend(holds.map(|(_, it)| it.node.id.clone()));
                let inside = nodes.iter().filter_map(|it| it.inside.as_ref());
                asked.extend(inside.map(|it| it.id.clone()));
            }
            Put::Remove { .. } => {}
        }
    }
    about.extend(asked.into_iter().filter(|id| !doc.has(id)));
    about
}

/// Every asset that `batch` may ask the names of, on the canvas `doc`: those a
/// model of its changes from and to, and that of a model whose movement it
/// says. They are read for it before it is done.
pub(crate) fn asks_names(doc: &Doc, batch: &Checked, kept: &Kept) -> BTreeSet<String> {
    let mut asked: BTreeSet<&str> = BTreeSet::new();
    let shows = |node: &str| doc.get(&NodeId::parse(node).ok()?)?.text("asset");
    for op in batch.ops() {
        let (node, is) = match op {
            Op::Add(add) => (&add.node, Some(&add.is)),
            Op::Set(set) => (&set.node, set.to.as_ref()),
            Op::Place(_) | Op::Remove(_) | Op::Bring(_) | Op::Undo(_) => continue,
        };
        if let Some(Kind::Model(model)) = is
            && (model.asset.is_some() || model.plays.is_some())
        {
            asked.extend(model.asset.as_deref());
            asked.extend(shows(node));
        }
    }
    let Kept::There { pieces, .. } = kept else {
        return asked.into_iter().map(str::to_owned).collect();
    };
    let puts = || pieces.iter().flat_map(|it| &it.puts);
    // One that comes back shows what it did as it went.
    let restored = puts().filter_map(|put| match put {
        Put::Restore { nodes, .. } => Some(nodes),
        _ => None,
    });
    let restored = restored.flatten().filter_map(|it| {
        let asset = it.held.props.get("asset")?.as_str()?;
        Some((&it.node.id, asset))
    });
    let restored: BTreeMap<&NodeId, &str> = restored.collect();
    for put in puts() {
        match put {
            Put::Value {
                node, what, value, ..
            } if what == "asset" || what == "plays" => {
                asked.extend(shows(node.id.as_str()));
                asked.extend(restored.get(&node.id));
                let asset = value.as_ref().filter(|_| what == "asset");
                asked.extend(asset.and_then(Json::as_str));
            }
            _ => {}
        }
    }
    asked.into_iter().map(str::to_owned).collect()
}

/// Every asset that `batch` names, whether or not it was there.
pub(crate) fn names_assets(batch: &Checked) -> BTreeSet<String> {
    let mut named = BTreeSet::new();
    for op in batch.ops() {
        let is = match op {
            Op::Add(add) => Some(&add.is),
            Op::Set(set) => set.to.as_ref(),
            Op::Bring(bring) => {
                named.insert(bring.asset.clone());
                None
            }
            Op::Place(_) | Op::Remove(_) | Op::Undo(_) => None,
        };
        let props = is.and_then(kinds::untyped).map(|(_, props)| props);
        for (what, value) in props.iter().flat_map(kinds::values) {
            let assets = kinds::assets(what, value).into_iter();
            named.extend(assets.map(str::to_owned));
        }
    }
    named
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
    draft.undoes(undone, &pieces)?;
    if draft.pieces.is_empty() {
        draft.stops = std::mem::take(&mut draft.replaced);
        return Ok(draft.changed());
    }
    draft.done()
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
        let step = step.map(|()| draft.puts(id, what, Some(value)));
        draft.settles(step)?;
    }
    if !draft.stops.is_empty() {
        return Ok(draft.changed());
    }
    draft.doc.change(control, |node| node.used = Some(used));
    draft.is_seen_anew(control);
    draft.done()
}

/// How often one batch is tried without something it wrote, to say what of it
/// does not go with the rest. Past that it is told all it wrote there.
const TRIES: usize = 256;

/// Whether `set`, which gives `node` the properties `to`, says anything of it,
/// though that may be so already. A list of nothing says nothing, and so does an
/// entry that gives no more than the key of one that is there, or of a model's
/// part which one it is.
fn says_something(node: &Node, set: &Set, to: &Map<String, Json>) -> bool {
    let is_given = |value: &Json| value.as_object().is_some_and(|it| !it.is_empty());
    let rect = set.rect.as_ref().and_then(|rect| untyped(rect).ok());
    let mut own = kinds::each(to).map(|(what, value)| {
        if kinds::list_of(&what) == "parts" {
            // It is there by its file, and its name only says which it is.
            return value.get("material").is_some() || value.get("hidden").is_some();
        }
        let is_entry = kinds::list_of(&what) != what;
        let members = value.as_object().map_or(0, Map::len);
        !is_entry || members > 1 || node.value(&what).is_none()
    });
    set.name.is_some()
        || set.align_to.is_some()
        || set.locked.is_some()
        || set.hidden.is_some()
        || set.without.is_some()
        || rect.as_ref().is_some_and(is_given)
        || own.any(|says| says)
}

impl Draft {
    fn changed(mut self) -> Outcome {
        // Nothing of it was done.
        self.doc.back_to(0);
        Outcome::Changed {
            doc: Box::new(self.doc),
            newer: self.stops.news,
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
        if !says_something(node, set, &to) {
            return Err(no::NOTHING.into());
        }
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
        // What a model shows takes with it all that is said of its parts.
        if kind == OutlinedKind::Model
            && let Some(asset) = to.remove("asset")
        {
            self.touches(&id, "asset")?;
            self.names((&id, kind), "asset", &asset)?;
            self.reassigns(&id, asset.as_str())?;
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
        let kind = self.doc.get(id).map(|node| node.kind);
        if let Some((value, kind)) = value.as_ref().zip(kind) {
            self.names((id, kind), what, value)?;
        }
        self.puts(id, what, value);
        self.seals();
        Ok(())
    }

    /// Writes the members `given` gives, and leaves the others as they are.
    fn merges(&mut self, id: &NodeId, what: &str, given: Json) -> Step<()> {
        let there = self.doc.get(id).and_then(|node| node.value(what)).cloned();
        // What is said of a row that somebody took out is told as that. One that
        // nobody wrote before is new, and needs cells of its own.
        if there.is_none() && kinds::list_of(what) == "rows" && given.get("cells").is_none() {
            let node = self.doc.get(id).filter(|_| !self.is_own(id));
            return Err(match node.and_then(|node| node.mark(what)) {
                Some(_) => Stop::News(self.is_none(id, what)),
                None => no::ROW.into(),
            });
        }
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
        let node = self.named(id)?;
        if !kinds::may_be_without(kind, what) {
            return Err(self.is_told_or(id, "kind", no::WITHOUT));
        }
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
            if kind == OutlinedKind::Model && what == "asset" {
                self.touches(id, "asset")?;
                self.reassigns(id, None)?;
                self.seals();
            } else {
                self.writes_one(id, &what, None)?;
            }
        }
        Ok(())
    }

    /// The node `id` as `what`, for one that somebody drew before. Of one that
    /// the batch adds itself `why` says nothing but what its writer wrote.
    fn is_told_or(&self, id: &NodeId, what: &str, why: Refusal) -> Stop {
        let node = self.doc.get(id).filter(|_| !self.is_own(id));
        node.map_or(why.into(), |node| self.is_other(node, what))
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
            self.is_outside(inside, &id)?;
        }
        // What either holds never goes from the one to the other.
        let scene = inside.as_ref().and_then(|it| self.doc.scene_of(it));
        if scene.is_some() != was_in_scene {
            let container = inside.as_ref().filter(|it| !self.is_own(it));
            return Err(self.is_told_or(container.unwrap_or(&id), "kind", no::NOT_HELD));
        }
        self.touches(&id, "place")?;
        self.moves(&id, inside, order, self.mark_since(None));
        Ok(())
    }

    /// Fails if `inside` is anywhere in `id`: as the first that somebody put
    /// there before, or as what its writer wrote where the batch put them all.
    fn is_outside(&self, inside: &NodeId, id: &NodeId) -> Step<()> {
        let above = self
            .doc
            .get(inside)
            .into_iter()
            .chain(self.doc.above(inside));
        let within: Vec<&Node> = above.take_while(|it| it.id != *id).collect();
        let top = within.last().and_then(|it| it.inside.as_ref());
        if inside != id && top != Some(id) {
            return Ok(());
        }
        let is_new = |it: &&&Node| it.mark("place").is_some_and(|it| it.at == self.revision);
        let stored = within.iter().find(|it| !is_new(it));
        Err(stored.map_or(no::INSIDE_ITSELF.into(), |it| {
            Stop::News(self.is_elsewhere(it))
        }))
    }

    fn remove(&mut self, id: &str) -> Step<()> {
        let id = Self::id(id)?;
        self.touched.insert(id.clone());
        self.named(&id)?;
        self.removes(std::slice::from_ref(&id))?;
        self.removed.insert(id);
        Ok(())
    }

    fn bring(&mut self, asset: Asset) -> Step<()> {
        self.brings.insert(asset.id.clone());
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
            self.stops.hears(news);
        }
        self.results = results;
    }

    /// `what` of the node `id`, which names nothing of the file that is shown:
    /// as somebody wrote it before, or as what the batch says itself.
    fn is_none(&self, id: &NodeId, what: &str) -> News {
        let mark = self.doc.get(id).and_then(|node| node.mark(what));
        let stored = mark.filter(|mark| mark.at != self.revision);
        let (at, by) = stored.map_or((0, self.by), |mark| (mark.at, mark.by));
        self.news(id, what, at, by)
    }

    /// Each part and each movement of a model, one of `asked`, that is none of
    /// the file that model shows then. A part is asked for as the batch names
    /// it, and a movement whenever that or the file is another: what is said
    /// of parts goes with the file, and a movement stays as it was written.
    pub(crate) fn without_parts(&self, asked: &BTreeSet<NodeId>) -> Vec<(NodeId, String)> {
        let mut missing = Vec::new();
        for node in asked.iter().filter_map(|id| self.doc.get(id)) {
            let written = |what: &str| node.mark(what).is_some_and(|it| it.at == self.revision);
            let asset = node.text("asset").and_then(|it| self.doc.assets.get(it));
            let asks = |what: &str| written(what) || what == "plays" && written("asset");
            for (what, value) in kinds::each(node.props()).filter(|(what, _)| asks(what)) {
                let is_there = match what.as_str() {
                    "plays" => asset.is_some_and(|it| {
                        let mut plays = it.names().plays.iter();
                        plays.any(|name| Some(name.as_str()) == value.as_str())
                    }),
                    _ if what.starts_with("parts.") => {
                        let index = value.get("node_index").and_then(Json::as_u64);
                        asset.zip(index).is_some_and(|(it, at)| it.parts.has(at))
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
    pub(crate) fn is_seen_anew(&mut self, id: &NodeId) {
        let revision = self.revision;
        self.doc.change(id, |node| node.changed = revision);
    }

    /// Holds every node of the batch, and all of them together, to what any
    /// canvas is held to (§4.1). What the batch alone says wrong is refused.
    /// Whatever depends on what somebody drew before is told as that, since a
    /// refusal says to nobody what it was worked out from.
    fn holds_together(&mut self) -> Result<(), Refusal> {
        let (mut told, mut tries) = (Vec::new(), TRIES);
        let before = self.doc.before();
        for id in &self.touched {
            let Some(node) = self.doc.get(id) else {
                continue;
            };
            let in_scene = self.doc.is_in_scene(id);
            let Err(why) = needs::hold(node, in_scene) else {
                continue;
            };
            // It is a bound, which says how much there may be of anything.
            if why == no::ENTRIES {
                return Err(why);
            }
            if let Some(was) = before.get(id).copied().flatten() {
                told.extend(self.goes_against((was, node), in_scene, &mut tries));
                continue;
            }
            let mut above = self.doc.above(id);
            let stored = above.find(|it| !self.is_own(&it.id));
            match stored.filter(|_| needs::hold(node, !in_scene).is_ok()) {
                Some(container) => told.push(self.news_of(container, "kind")),
                None => return Err(why),
            }
        }
        for wrong in needs::misnamed(&self.doc, &self.touched, &self.restored) {
            let stands = self.stands_against(&wrong);
            if stands.is_empty() {
                return Err(wrong.why);
            }
            told.extend(stands);
        }
        for ring in layout::rings(&self.doc, &self.touched) {
            let stored = ring.iter().filter(|id| !self.is_own(id));
            let stored: Vec<_> = stored.filter_map(|id| self.doc.get(id)).collect();
            if stored.is_empty() {
                return Err(no::COMES_BACK);
            }
            told.extend(
                stored
                    .into_iter()
                    .flat_map(|it| self.is_placed_by(it, &ring)),
            );
        }
        drop(before);
        self.stops.extend(told);
        Ok(())
    }

    /// `node` as `what`, for being what it is.
    fn news_of(&self, node: &Node, what: &str) -> News {
        self.news(&node.id, what, node.changed, node.by)
    }

    /// What the batch wrote of the node that was `was`, and that does not go
    /// with the rest of it: each thing without which it would. Where no one
    /// thing is that, all it wrote there.
    fn goes_against(
        &self,
        (was, node): (&Node, &Node),
        in_scene: bool,
        tries: &mut usize,
    ) -> Vec<News> {
        let marks = node.bag.held().marks.iter();
        let written = marks.filter(|(what, mark)| mark.at == self.revision && *what != "place");
        let written: Vec<&String> = written.map(|(what, _)| what).collect();
        let is_it = |what: &&&String| {
            if *tries == 0 {
                return false;
            }
            *tries -= 1;
            let mut without = node.clone();
            let mark = was.mark(what).or(node.mark(what)).copied();
            if let Some(mark) = mark {
                without.writes(what, was.value(what).cloned(), mark, None);
            }
            needs::hold(&without, in_scene).is_ok()
        };
        let mut alone: Vec<&String> = written.iter().filter(is_it).copied().collect();
        if alone.is_empty() {
            alone = written;
        }
        let told = alone.into_iter().map(|what| {
            let (at, by) = was.mark(what).map_or((0, self.by), |it| (it.at, it.by));
            self.news(&node.id, what, at, by)
        });
        told.collect()
    }

    /// What somebody drew before that `wrong` does not go with: what says it,
    /// if that was there, or where its ends are. Nothing where the batch says
    /// all of it.
    fn stands_against(&self, wrong: &needs::Misnamed) -> Vec<News> {
        let Some(node) = self.doc.get(&wrong.node) else {
            return Vec::new();
        };
        let mark = node.mark(&wrong.what);
        if let Some(mark) = mark.filter(|mark| mark.at != self.revision) {
            return vec![self.news(&node.id, &wrong.what, mark.at, mark.by)];
        }
        let held = wrong.held.as_ref().and_then(|id| self.doc.get(id));
        // A scene opens at a camera of its own wherever it is itself.
        let node = (wrong.what != "opens_at").then_some(node);
        let ends = [node, held].into_iter().flatten();
        // Each by the first thing that somebody drew on the way out to where
        // it is.
        let told = ends.filter_map(|end| {
            let mut way = [end].into_iter().chain(self.doc.above(&end.id));
            let stored = way.find(|it| !self.is_own(&it.id))?;
            Some(self.is_elsewhere(stored))
        });
        told.collect()
    }

    /// Each property of `node` that has it placed by one of `ring`.
    fn is_placed_by<'n>(
        &'n self,
        node: &'n Node,
        ring: &'n BTreeSet<NodeId>,
    ) -> impl Iterator<Item = News> {
        let what = ["align_to", "from", "to"].into_iter();
        let there = what.filter_map(|what| {
            let holding = kinds::holding(what, node.value(what)?)?;
            let is_of_it = ring.iter().any(|id| id.as_str() == holding.node);
            Some((what, node.mark(what).filter(|_| is_of_it)?))
        });
        there.map(|(what, mark)| {
            let is_new = mark.at == self.revision;
            let (at, by) = if is_new {
                (0, self.by)
            } else {
                (mark.at, mark.by)
            };
            self.news(&node.id, what, at, by)
        })
    }

    /// Works out what each node of the batch weighs. What a shape leaves
    /// standing takes long to work out, and never is here where anybody knew
    /// it before.
    fn weighs(&mut self) -> Result<(), Refusal> {
        let before = self.doc.before();
        let nodes = self.touched.iter().filter_map(|id| self.doc.get(id));
        let weighed = nodes.map(|node| {
            let was = before.get(&node.id).copied().flatten();
            let weight = bounds::weigh(node, was, |node| self.knows(node))?;
            Ok((node.id.clone(), weight))
        });
        let weighed: Vec<(NodeId, Weight)> = weighed.collect::<Result<_, Refusal>>()?;
        for (id, weight) in weighed {
            self.doc.change(&id, |node| {
                node.weight = weight;
                node.folds(bounds::MAX_REMEMBERED);
            });
        }
        Ok(())
    }

    /// Holds what the batch leaves to every rule, and lays it out.
    fn done(mut self) -> Result<Outcome, Refusal> {
        if self.stops.is_empty() && !self.is_held {
            self.holds_together()?;
        }
        if !self.stops.is_empty() {
            return Ok(self.changed());
        }
        self.weighs()?;
        self.ripples();
        for id in layout::lay(&mut self.doc, &self.touched) {
            self.is_seen_anew(&id);
        }
        // What came and went within the batch was never there to anyone.
        let touched = self.doc.before().into_iter();
        let touched = touched.filter(|(id, was)| was.is_some() || self.doc.has(id));
        let touched: BTreeSet<NodeId> = touched.map(|(id, _)| id.clone()).collect();
        bounds::hold(&self.doc, &self.brings, &touched)?;
        let pieces = self.undoing();
        for id in &touched {
            if let Some(node) = self.doc.get(id) {
                bounds::fits(&self.doc, node)?;
            }
        }
        Ok(Outcome::Done(Box::new(Done {
            revision: self.revision,
            by: self.by,
            replaced: self.replaced.news,
            pieces,
            touched,
            brought: self.brings,
            again: self.again,
            doc: self.doc,
        })))
    }
}

/// A part of an operation as the JSON a node keeps.
fn untyped(value: &impl serde::Serialize) -> Step<Json> {
    serde_json::to_value(value).map_err(|_| no::INCONSISTENT.into())
}
