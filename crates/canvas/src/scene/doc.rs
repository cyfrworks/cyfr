// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The document: a flat set of nodes, each a bag of properties that know when
//! they were written and by whom, in the containers they are inside.
//!
//! Every change goes through `Doc::put` and `Doc::take`, which write down
//! what was there before. So whatever turns out not to be done whole is taken
//! back (`Doc::back_to`), and what a batch touched is what the log names.

use std::cell::OnceCell;
use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, LazyLock};

use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::{PersonId, ScopeSet};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value as Json};

use crate::inspect::Model;
use crate::ops::canvas::{self as wire, ByThrough, Kind, ModelFacts, OutlinedKind, Part, Placed};
use crate::scene::kinds;
use crate::scene::view::bytes;

/// Whose hand, or whose Aqua, wrote something.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct By {
    pub(crate) person: PersonId,
    pub(crate) through: ByThrough,
}

impl By {
    pub(crate) fn hand(person: PersonId) -> Self {
        Self {
            person,
            through: ByThrough::Hand,
        }
    }

    pub(crate) fn aqua(person: PersonId) -> Self {
        Self {
            person,
            through: ByThrough::Aqua,
        }
    }

    pub(crate) fn is_hand(&self) -> bool {
        self.through == ByThrough::Hand
    }

    pub(crate) fn wire(self) -> wire::By {
        wire::By {
            person: self.person,
            through: self.through,
        }
    }
}

/// When one property was written last, and by whom. One that was taken out
/// keeps its mark while there is room for it (`Held::folded`): whoever writes
/// it from an older reading is told that it went.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "MarkRow", into = "MarkRow")]
pub(crate) struct Mark {
    pub(crate) at: u64,
    pub(crate) by: By,
    /// Since when it has been there. An entry of a keyed list that was taken
    /// out and added again is another.
    pub(crate) made: u64,
    /// Of a parameter whose value alone was written since: when anything else
    /// of it was written last, and by whom.
    pub(crate) shaped: Option<(u64, By)>,
    /// Of what an undo put back: the revision that had written it.
    pub(crate) back: Option<u64>,
}

impl Mark {
    /// Which revision wrote what is there. An undo writes nothing of its own:
    /// what it puts back is what it was.
    pub(crate) fn wrote(&self) -> u64 {
        self.back.unwrap_or(self.at)
    }

    /// When whatever a person is shown of it but its value was written last,
    /// and by whom.
    pub(crate) fn shaped(&self) -> (u64, By) {
        self.shaped.unwrap_or((self.at, self.by))
    }
}

/// `[57, "hand", "usr_…", 12]`: when, through what, by whom, and since when it
/// has been there. With `[12, "aqua", "usr_…"]` after that where its value
/// alone was written since, or null there where `41` comes after it: an undo
/// put back what revision 41 had written.
#[derive(Serialize, Deserialize)]
struct MarkRow(
    u64,
    ByThrough,
    PersonId,
    u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    Option<Option<(u64, ByThrough, PersonId)>>,
    #[serde(default, skip_serializing_if = "Option::is_none")] Option<u64>,
);

impl From<MarkRow> for Mark {
    fn from(MarkRow(at, through, person, made, shaped, back): MarkRow) -> Self {
        let by = By { person, through };
        let shaped = shaped.flatten();
        let shaped = shaped.map(|(at, through, person)| (at, By { person, through }));
        Self {
            at,
            by,
            made,
            shaped,
            back,
        }
    }
}

impl From<Mark> for MarkRow {
    fn from(mark: Mark) -> Self {
        let Mark {
            at,
            by,
            made,
            shaped,
            back,
        } = mark;
        let shaped = shaped.map(|(at, by)| (at, by.through, by.person));
        let shaped = (shaped.is_some() || back.is_some()).then_some(shaped);
        Self(at, by.through, by.person, made, shaped, back)
    }
}

/// What a node is, by the names `Mark`s have: `text`, `rows.r7`, `place`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Held {
    /// Whoever keeps how a node stood keeps these very ones: most of what a
    /// batch does to a node leaves them as they are.
    #[serde(with = "shared")]
    pub(crate) props: Arc<Map<String, Json>>,
    pub(crate) marks: BTreeMap<String, Mark>,
    /// Up to which revision anything may have been taken out that has no mark
    /// of it any more. A mark of what was taken out later than any of that is
    /// always there.
    #[serde(default)]
    pub(crate) folded: u64,
}

impl Held {
    /// The marks there are of what was taken out and is not there since.
    pub(crate) fn gone(&self) -> impl Iterator<Item = (&String, &Mark)> {
        let there: BTreeSet<String> = kinds::each(&self.props).map(|(it, _)| it).collect();
        let marks = self.marks.iter();
        marks.filter(move |(what, _)| *what != "place" && !there.contains(*what))
    }

    /// Keeps as many marks of what was taken out as are no longer than `room`
    /// together, the newest, and of the others only up to when they were.
    pub(crate) fn folds(&mut self, room: usize) {
        let gone = self.gone().map(|(what, mark)| {
            // Each with what stands between the two, and before the next.
            (mark.at, bytes(what) + bytes(mark) + 2, what.clone())
        });
        let mut gone: Vec<(u64, usize, String)> = gone.collect();
        gone.sort_by_key(|(at, ..)| Reverse(*at));
        let mut long = 0;
        let stays = gone.iter().take_while(|(_, each, _)| {
            long += each;
            long <= room
        });
        let old = gone.split_off(stays.count());
        if let Some((last, ..)) = old.first() {
            self.folded = self.folded.max(*last);
        }
        for (.., what) in &old {
            self.marks.remove(what);
        }
    }
}

mod shared {
    use super::*;

    pub(super) fn serialize<S: serde::Serializer>(
        props: &Arc<Map<String, Json>>,
        to: S,
    ) -> Result<S::Ok, S::Error> {
        props.as_ref().serialize(to)
    }

    pub(super) fn deserialize<'d, D: serde::Deserializer<'d>>(
        from: D,
    ) -> Result<Arc<Map<String, Json>>, D::Error> {
        Map::deserialize(from).map(Arc::new)
    }
}

/// A node's properties, read when they are first asked for: most of a canvas
/// is in nobody's way when one node of it changes.
#[derive(Debug, Clone)]
pub(crate) struct Bag {
    text: (String, String),
    folded: u64,
    /// None inside for what was stored and does not read.
    read: OnceCell<Option<Held>>,
}

impl Bag {
    pub(crate) fn stored(props: String, marks: String, folded: u64) -> Self {
        Self {
            text: (props, marks),
            folded,
            read: OnceCell::new(),
        }
    }

    pub(crate) fn of(held: Held) -> Self {
        Self {
            text: (String::new(), String::new()),
            folded: 0,
            read: OnceCell::from(Some(held)),
        }
    }

    fn read(&self) -> &Option<Held> {
        self.read.get_or_init(|| {
            let (props, marks) = &self.text;
            Some(Held {
                props: serde_json::from_str(props).ok().map(Arc::new)?,
                marks: serde_json::from_str(marks).ok()?,
                folded: self.folded,
            })
        })
    }

    /// Whether it was asked for at all.
    #[cfg(test)]
    pub(crate) fn is_read(&self) -> bool {
        self.read.get().is_some()
    }

    /// Whether what was stored was asked for and did not read.
    fn is_corrupt(&self) -> bool {
        self.read.get().is_some_and(Option::is_none)
    }

    pub(crate) fn held(&self) -> &Held {
        static NOTHING: LazyLock<Held> = LazyLock::new(Held::default);
        self.read().as_ref().unwrap_or(&NOTHING)
    }

    /// The same to change. None for what was stored and does not read, which
    /// stays as it is and is told as that (`Doc::is_corrupt`).
    fn held_mut(&mut self) -> Option<&mut Held> {
        self.read();
        self.read.get_mut()?.as_mut()
    }

    /// The three as they are stored.
    pub(crate) fn written(&self) -> Result<(String, String, u64), serde_json::Error> {
        let Some(Some(held)) = self.read.get() else {
            let (props, marks) = self.text.clone();
            return Ok((props, marks, self.folded));
        };
        let props = serde_json::to_string(held.props.as_ref())?;
        Ok((props, serde_json::to_string(&held.marks)?, held.folded))
    }
}

/// What a node comes to among the bounds of a canvas.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Weight {
    /// Of what is stored of it.
    pub(crate) bytes: u64,
    pub(crate) copies: u64,
    /// Without those of an asset it shows.
    pub(crate) triangles: u64,
    /// What its own shape takes on a graphics card.
    pub(crate) memory: u64,
}

/// What people did with a control, as far as every reader is told.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Used {
    pub(crate) people: u64,
    pub(crate) last: u64,
    pub(crate) by: PersonId,
}

#[derive(Debug, Clone)]
pub(crate) struct Node {
    pub(crate) id: NodeId,
    pub(crate) kind: OutlinedKind,
    /// None for one on the board itself.
    pub(crate) inside: Option<NodeId>,
    /// Among those beside it. Two alike go by their ids.
    pub(crate) order: i64,
    pub(crate) bag: Bag,
    /// Every node this one holds on to.
    pub(crate) holds: BTreeSet<NodeId>,
    /// Every asset it names.
    pub(crate) assets: BTreeSet<String>,
    /// Where the layout puts it. None in a scene.
    pub(crate) placed: Option<Placed>,
    pub(crate) made: u64,
    pub(crate) changed: u64,
    pub(crate) by: By,
    pub(crate) used: Option<Used>,
    pub(crate) weight: Weight,
    /// Everything any write it ever took was made from.
    pub(crate) sources: ScopeSet,
}

impl Node {
    pub(crate) fn props(&self) -> &Map<String, Json> {
        &self.bag.held().props
    }

    pub(crate) fn mark(&self, what: &str) -> Option<&Mark> {
        self.bag.held().marks.get(what)
    }

    /// The property or the entry `what`: `text`, `rows.r7`, `parts.3`.
    pub(crate) fn value(&self, what: &str) -> Option<&Json> {
        kinds::value(self.props(), what)
    }

    /// Where the entry `what` is in its list, for one that is an entry.
    pub(crate) fn place_of(&self, what: &str) -> Option<usize> {
        let (list, key) = what.split_once('.')?;
        kinds::place_of(list, self.props().get(list)?.as_array()?, key)
    }

    /// The text of the property `what`, for one that is a text.
    pub(crate) fn text(&self, what: &str) -> Option<&str> {
        self.props().get(what)?.as_str()
    }

    pub(crate) fn is_locked(&self) -> bool {
        self.props().get("locked") == Some(&Json::Bool(true))
    }

    /// It as its own kind, with the properties of that kind alone.
    pub(crate) fn is(&self) -> Option<Kind> {
        let own = self.props().iter();
        let own = own.filter(|(name, _)| !kinds::COMMON.contains(&name.as_str()));
        kinds::typed(self.kind, own.map(|(name, value)| (name.as_str(), value)))
    }

    /// It with every node and every asset that its properties name.
    pub(crate) fn naming(mut self) -> Self {
        let Bag { read, .. } = &self.bag;
        let held = read.get().and_then(Option::as_ref);
        for (what, value) in held.into_iter().flat_map(|it| kinds::values(&it.props)) {
            self.holds.extend(held_by(what, value));
            let assets = kinds::assets(what, value).into_iter();
            self.assets.extend(assets.map(str::to_owned));
        }
        self
    }

    /// Has it hold `value` as `what`, or nothing, written at `mark`. An entry
    /// that is new to its list comes at `place` in it, or last. What was not
    /// there is not taken out, and has no mark of that. An undo leaves its own
    /// on what a batch had put there and taken out again. Answers the node it
    /// no longer holds on to for that.
    pub(crate) fn writes(
        &mut self,
        what: &str,
        value: Option<Json>,
        mark: Mark,
        place: Option<usize>,
    ) -> Option<NodeId> {
        let held = self.bag.held_mut()?;
        let now = value.as_ref().and_then(|it| held_by(what, it));
        let assets = value.iter().flat_map(|it| kinds::assets(what, it));
        self.assets.extend(assets.map(str::to_owned));
        let is_there = value.is_some();
        let was = write(Arc::make_mut(&mut held.props), what, value, place);
        let is_back = mark.back.is_some() && held.marks.contains_key(what);
        if is_there || was.is_some() || is_back {
            held.marks.insert(what.to_owned(), mark);
        }
        for asset in was.iter().flat_map(|it| kinds::assets(what, it)) {
            let mut values = kinds::values(&held.props);
            if !values.any(|(what, value)| kinds::assets(what, value).contains(&asset)) {
                self.assets.remove(asset);
            }
        }
        let was = was.as_ref().and_then(|it| kinds::holding(what, it));
        let is_let_go = was.filter(|was| {
            let mut values = kinds::values(&held.props);
            !values.any(|(what, value)| {
                kinds::holding(what, value).is_some_and(|it| it.node == was.node)
            })
        });
        let let_go = is_let_go.and_then(|it| NodeId::parse(it.node).ok());
        if let Some(id) = &let_go {
            self.holds.remove(id);
        }
        self.holds.extend(now);
        let_go
    }

    /// Which revision wrote each thing that is there of it, and where it is.
    pub(crate) fn written(&self) -> Digest {
        let held = self.bag.held();
        let there = kinds::each(&held.props).map(|(what, _)| what);
        let there: BTreeSet<String> = there.chain(["place".to_owned()]).collect();
        let written = there.into_iter().map(|what| {
            let wrote = held.marks.get(&what).map_or(0, Mark::wrote);
            format!("{what} {wrote}\n")
        });
        Digest::of(written.collect::<String>().as_bytes())
    }

    /// Folds what it keeps of what was taken out, as `Held::folds` does.
    pub(crate) fn folds(&mut self, room: usize) {
        if let Some(held) = self.bag.held_mut() {
            held.folds(room);
        }
    }

    /// Has it be in its container from `mark` on.
    pub(crate) fn placed_at(&mut self, mark: Mark) {
        if let Some(held) = self.bag.held_mut() {
            held.marks.insert("place".to_owned(), mark);
        }
    }
}

fn held_by(what: &str, value: &Json) -> Option<NodeId> {
    NodeId::parse(kinds::holding(what, value)?.node).ok()
}

/// Has `props` hold `value` as `what`, or nothing, and answers what was
/// there. An entry comes at `place` in its list. Without one it stays where it
/// is, and comes last if it is new.
fn write(
    props: &mut Map<String, Json>,
    what: &str,
    value: Option<Json>,
    place: Option<usize>,
) -> Option<Json> {
    let Some((list, key)) = what.split_once('.') else {
        return match value {
            Some(value) => props.insert(what.to_owned(), value),
            None => props.remove(what),
        };
    };
    if value.is_none() && !props.contains_key(list) {
        return None;
    }
    let entries = props.entry(list).or_insert_with(|| Json::Array(Vec::new()));
    let entries = entries.as_array_mut()?;
    let at = kinds::place_of(list, entries, key);
    let was = match (at, value) {
        (Some(at), Some(value)) if place.is_none_or(|it| it == at) => {
            Some(std::mem::replace(&mut entries[at], value))
        }
        (at, value) => {
            let was = at.map(|at| entries.remove(at));
            if let Some(value) = value {
                let place = place.unwrap_or(entries.len()).min(entries.len());
                entries.insert(place, value);
            }
            was
        }
    };
    // A list of nothing is no list: it is as if nobody had written one.
    if entries.is_empty() {
        props.remove(list);
    }
    was
}

/// Which nodes of a model's file draw something, by their places in it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub(crate) struct Places(Vec<u64>);

impl Places {
    const WORD: u64 = u64::BITS as u64;

    pub(crate) fn has(&self, place: u64) -> bool {
        let word = usize::try_from(place / Self::WORD).ok();
        let word = word.and_then(|at| self.0.get(at));
        word.is_some_and(|word| word & (1 << (place % Self::WORD)) != 0)
    }

    /// Each of them, in their order.
    pub(crate) fn iter(&self) -> impl Iterator<Item = u64> {
        (0..self.0.len() as u64 * Self::WORD).filter(|place| self.has(*place))
    }
}

impl FromIterator<u64> for Places {
    /// A file has at most 4,096 nodes.
    fn from_iter<I: IntoIterator<Item = u64>>(places: I) -> Self {
        let mut words = Vec::new();
        for place in places {
            let at = (place / Self::WORD) as usize;
            words.resize(words.len().max(at + 1), 0);
            words[at] |= 1 << (place % Self::WORD);
        }
        Self(words)
    }
}

/// What a model's file calls its parts and its movements.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Names {
    parts: BTreeMap<u64, String>,
    pub(crate) plays: Vec<String>,
}

impl Names {
    pub(crate) fn part(&self, place: u64) -> Option<&str> {
        self.parts.get(&place).map(String::as_str)
    }

    /// The parts that alone have their name, by those names.
    fn alone(&self) -> Vec<u64> {
        let mut parts: Vec<(&String, &u64)> = self.parts.iter().map(|(at, it)| (it, at)).collect();
        parts.sort_unstable();
        let same = parts.chunk_by(|(one, _), (other, _)| one == other);
        let alone = same.filter_map(|same| match same {
            [(_, at)] => Some(**at),
            _ => None,
        });
        alone.collect()
    }
}

/// The names of an asset, as far as they were read with the canvas. They may
/// be as long as all the rest of it, and few batches go by one, so a canvas
/// comes without them. Whoever asks for some that were not read finds none,
/// and the canvas is told as one that does not read (`Doc::is_corrupt`).
#[derive(Debug, Clone, Default)]
pub(crate) struct Called {
    text: Option<String>,
    read: OnceCell<Option<Names>>,
    /// The parts that alone have their name, by those names: worked out once,
    /// however often a batch goes by it.
    alone: OnceCell<Vec<u64>>,
}

impl Called {
    pub(crate) fn stored(text: String) -> Self {
        Self {
            text: Some(text),
            ..Self::default()
        }
    }

    fn of(names: Names) -> Self {
        Self {
            read: OnceCell::from(Some(names)),
            ..Self::default()
        }
    }

    fn names(&self) -> &Names {
        static NOTHING: LazyLock<Names> = LazyLock::new(Names::default);
        let read = || serde_json::from_str(self.text.as_deref()?).ok();
        self.read.get_or_init(read).as_ref().unwrap_or(&NOTHING)
    }

    /// The one part that is called `name`, if exactly one is.
    fn only(&self, name: &str) -> Option<u64> {
        let names = self.names();
        let alone = self.alone.get_or_init(|| names.alone());
        let at = alone.binary_search_by(|at| names.part(*at).cmp(&Some(name)));
        at.ok().map(|at| alone[at])
    }

    fn is_corrupt(&self) -> bool {
        self.read.get().is_some_and(Option::is_none)
    }
}

/// A file a canvas holds a copy of. It never changes.
#[derive(Debug, Clone)]
pub(crate) struct Asset {
    pub(crate) id: String,
    pub(crate) blob: Digest,
    pub(crate) media: wire::Media,
    pub(crate) size: u64,
    pub(crate) texture_bytes: u64,
    pub(crate) edges: Option<(u64, u64)>,
    pub(crate) model: Option<ModelFacts>,
    /// Of a model: what it is made of.
    pub(crate) parts: Places,
    pub(crate) called: Called,
    pub(crate) sources: ScopeSet,
}

impl Asset {
    pub(crate) fn wire(&self) -> wire::Asset {
        wire::Asset {
            asset: self.id.clone(),
            blob: self.blob.to_string(),
            height: self.edges.map(|(_, height)| height),
            media: self.media,
            model: self.model.clone(),
            size: self.size,
            texture_bytes: self.texture_bytes,
            width: self.edges.map(|(width, _)| width),
        }
    }

    /// What its file calls things.
    pub(crate) fn names(&self) -> &Names {
        self.called.names()
    }

    /// The part of `next` that has the name of the part `place` of this, if
    /// that name is one part's alone in both, and that name.
    pub(crate) fn carries(&self, place: u64, next: &Self) -> Option<(u64, &str)> {
        let name = self.names().part(place)?;
        self.called.only(name)?;
        Some((next.called.only(name)?, name))
    }

    /// Each part of it as it is told.
    pub(crate) fn told(&self) -> impl Iterator<Item = Part> {
        self.parts.iter().map(|node_index| Part {
            node_index,
            part_name: self.names().part(node_index).map(str::to_owned),
        })
    }

    /// It with all that `read` found in its file.
    pub(crate) fn inspected(mut self, read: Model) -> Self {
        let Model {
            facts,
            parts,
            plays,
        } = read;
        self.model = Some(facts);
        self.parts = parts.iter().map(|it| it.node_index).collect();
        let parts = parts.into_iter();
        let parts = parts.filter_map(|it| Some((it.node_index, it.part_name?)));
        let parts = parts.collect();
        self.called = Called::of(Names { parts, plays });
        self
    }
}

/// What was there and is not: when it was removed last, and by whom.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Gone {
    pub(crate) at: u64,
    pub(crate) by: By,
}

#[cfg(test)]
thread_local! {
    /// How many times all that was done to a canvas was gone over here.
    pub(crate) static GONE_OVER: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// One canvas as it stands, or as a batch would leave it.
#[derive(Debug, Clone, Default)]
pub(crate) struct Doc {
    /// The last that was committed.
    pub(crate) revision: u64,
    nodes: BTreeMap<NodeId, Node>,
    inside: BTreeMap<Option<NodeId>, BTreeSet<(i64, NodeId)>>,
    held_by: BTreeMap<NodeId, BTreeSet<NodeId>>,
    pub(crate) assets: BTreeMap<String, Asset>,
    /// As far as anyone asks of them.
    pub(crate) gone: BTreeMap<NodeId, Gone>,
    /// Which revision removed each node that is not there, by its id and when
    /// it was made. An undo removes nothing of its own: a node it has gone
    /// again went by the one that had removed it before, or by 0 where none
    /// had. One made at 0 is whichever of its id that revision removed
    /// (`Doc::went_by`).
    pub(crate) went: BTreeMap<(NodeId, u64), u64>,
    /// What a change found, in the order they were made: of each node, what
    /// the first since the last mark did.
    log: Vec<(NodeId, Option<Node>)>,
    /// The nodes it has something of since then.
    logged: BTreeSet<NodeId>,
}

impl Doc {
    pub(crate) fn new(
        revision: u64,
        nodes: impl IntoIterator<Item = Node>,
        assets: impl IntoIterator<Item = Asset>,
    ) -> Self {
        let mut doc = Self {
            revision,
            assets: assets.into_iter().map(|it| (it.id.clone(), it)).collect(),
            ..Self::default()
        };
        for node in nodes {
            doc.link(node);
        }
        doc
    }

    pub(crate) fn get(&self, id: &NodeId) -> Option<&Node> {
        self.nodes.get(id)
    }

    /// Which revision removed the node `id` that was made at `made`, as far as
    /// that is known. Of a node that went before it was kept which of its id it
    /// was, the last that removed any is: whoever goes by that very revision
    /// means this one.
    pub(crate) fn went_by(&self, id: &NodeId, made: u64) -> Option<u64> {
        let of = |made| self.went.get(&(id.clone(), made)).copied();
        of(made).or_else(|| of(0))
    }

    pub(crate) fn has(&self, id: &NodeId) -> bool {
        self.nodes.contains_key(id)
    }

    pub(crate) fn len(&self) -> usize {
        self.nodes.len()
    }

    /// Every node, by their ids.
    pub(crate) fn nodes(&self) -> impl Iterator<Item = &Node> {
        self.nodes.values()
    }

    /// Those after `after`, by their ids.
    pub(crate) fn after(&self, after: Option<&str>) -> impl Iterator<Item = &Node> {
        let is_after = move |id: &NodeId| after.is_none_or(|after| id.as_str() > after);
        self.nodes
            .iter()
            .filter(move |(id, _)| is_after(id))
            .map(|(_, node)| node)
    }

    /// What `container` holds, or the board itself, in their order.
    pub(crate) fn within<'d>(
        &'d self,
        container: Option<&NodeId>,
    ) -> impl DoubleEndedIterator<Item = &'d Node> + use<'d> {
        let held = self.inside.get(&container.cloned());
        let held = held.into_iter().flatten();
        held.filter_map(|(_, id)| self.nodes.get(id))
    }

    pub(crate) fn count_within(&self, container: Option<&NodeId>) -> usize {
        self.inside
            .get(&container.cloned())
            .map_or(0, BTreeSet::len)
    }

    /// Every node that holds on to `id`.
    pub(crate) fn holders<'d>(&'d self, id: &NodeId) -> impl Iterator<Item = &'d Node> + use<'d> {
        let held = self.held_by.get(id).into_iter().flatten();
        held.filter_map(|id| self.nodes.get(id))
    }

    /// The containers of `id`, from the nearest out.
    pub(crate) fn above<'d>(&'d self, id: &NodeId) -> impl Iterator<Item = &'d Node> + use<'d> {
        let mut at = self.nodes.get(id);
        std::iter::from_fn(move || {
            at = at
                .and_then(|node| node.inside.as_ref())
                .and_then(|inside| self.nodes.get(inside));
            at
        })
        // No container is inside itself, so this ends by itself. What was
        // stored otherwise ends here.
        .take(self.nodes.len())
    }

    /// Everything inside `id` at any depth, each after what it is inside.
    pub(crate) fn below(&self, id: &NodeId) -> Vec<&Node> {
        let mut found: Vec<&Node> = self.within(Some(id)).collect();
        let mut at = 0;
        while at < found.len() && found.len() <= self.nodes.len() {
            let within: Vec<_> = self.within(Some(&found[at].id)).collect();
            found.extend(within);
            at += 1;
        }
        found
    }

    /// The scene `id` is in, or is.
    pub(crate) fn scene_of(&self, id: &NodeId) -> Option<&Node> {
        let own = self.get(id).into_iter();
        own.chain(self.above(id))
            .find(|node| node.kind == OutlinedKind::Scene)
    }

    /// The scene that `id` is a thing in: none for a scene itself.
    pub(crate) fn is_in_scene(&self, id: &NodeId) -> bool {
        self.above(id).any(|node| node.kind == OutlinedKind::Scene)
    }

    /// Whether anything that was read of it was not what was stored.
    pub(crate) fn is_corrupt(&self) -> bool {
        self.nodes.values().any(|node| node.bag.is_corrupt())
            || self.assets.values().any(|it| it.called.is_corrupt())
    }

    fn link(&mut self, node: Node) {
        let beside = self.inside.entry(node.inside.clone()).or_default();
        beside.insert((node.order, node.id.clone()));
        for held in &node.holds {
            let held_by = self.held_by.entry(held.clone()).or_default();
            held_by.insert(node.id.clone());
        }
        self.nodes.insert(node.id.clone(), node);
    }

    fn unlink(&mut self, id: &NodeId) -> Option<Node> {
        let node = self.nodes.remove(id)?;
        if let Some(beside) = self.inside.get_mut(&node.inside) {
            beside.remove(&(node.order, id.clone()));
        }
        for held in &node.holds {
            if let Some(held_by) = self.held_by.get_mut(held) {
                held_by.remove(id);
            }
        }
        Some(node)
    }

    /// Has the canvas hold `node`, in the place of any of its id.
    pub(crate) fn put(&mut self, node: Node) {
        let id = node.id.clone();
        let was = self.unlink(&id);
        self.link(node);
        self.logs(id, was);
    }

    pub(crate) fn take(&mut self, id: &NodeId) {
        let was = self.unlink(id);
        self.logs(id.clone(), was);
    }

    fn logs(&mut self, id: NodeId, was: Option<Node>) {
        if self.logged.insert(id.clone()) {
            self.log.push((id, was));
        }
    }

    /// Has `f` change the node `id` where it is, but for where that is and
    /// what it names.
    pub(crate) fn change(&mut self, id: &NodeId, f: impl FnOnce(&mut Node)) {
        let Some(node) = self.nodes.get_mut(id) else {
            return;
        };
        if self.logged.insert(id.clone()) {
            self.log.push((id.clone(), Some(node.clone())));
        }
        f(node);
    }

    /// Has the node `id` be inside `inside` at `order`.
    pub(crate) fn moves(&mut self, id: &NodeId, inside: Option<NodeId>, order: i64) {
        let (mut was, mut now) = (None, None);
        self.change(id, |node| {
            was = Some((std::mem::replace(&mut node.inside, inside), node.order));
            node.order = order;
            now = Some(node.inside.clone());
        });
        let (Some((left, at)), Some(inside)) = (was, now) else {
            return;
        };
        if let Some(beside) = self.inside.get_mut(&left) {
            beside.remove(&(at, id.clone()));
        }
        let beside = self.inside.entry(inside).or_default();
        beside.insert((order, id.clone()));
    }

    /// Has the node `id` hold `value` as `what`, as `Node::writes` does.
    pub(crate) fn writes(
        &mut self,
        id: &NodeId,
        what: &str,
        value: Option<Json>,
        mark: Mark,
        place: Option<usize>,
    ) {
        let now = value.as_ref().and_then(|it| held_by(what, it));
        let mut let_go = None;
        self.change(id, |node| let_go = node.writes(what, value, mark, place));
        if let Some(held_by) = let_go.and_then(|it| self.held_by.get_mut(&it)) {
            held_by.remove(id);
        }
        if let Some(now) = now {
            self.held_by.entry(now).or_default().insert(id.clone());
        }
    }

    /// A place to come back to.
    pub(crate) fn mark(&mut self) -> usize {
        self.logged.clear();
        self.log.len()
    }

    /// Takes back every change since `mark`.
    pub(crate) fn back_to(&mut self, mark: usize) {
        self.logged.clear();
        while self.log.len() > mark {
            let Some((id, was)) = self.log.pop() else {
                return;
            };
            self.unlink(&id);
            if let Some(was) = was {
                self.link(was);
            }
        }
    }

    /// Every node that was put, taken or changed, as it stood before the first
    /// of it. It goes over all that was done.
    pub(crate) fn before(&self) -> BTreeMap<&NodeId, Option<&Node>> {
        #[cfg(test)]
        GONE_OVER.with(|it| it.set(it.get() + 1));
        let mut before = BTreeMap::new();
        for (id, was) in &self.log {
            before.entry(id).or_insert(was.as_ref());
        }
        before
    }
}
