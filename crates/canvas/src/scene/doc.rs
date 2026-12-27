// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The document: a flat set of nodes, each a bag of properties that know when
//! they were written and by whom, in the containers they are inside.
//!
//! Every change goes through `Doc::put` and `Doc::take`, which write down
//! what was there before. So whatever turns out not to be done whole is taken
//! back (`Doc::back_to`), and what a batch touched is what the log names.

use std::cell::OnceCell;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::LazyLock;

use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::{PersonId, ScopeSet};
use serde_json::{Map, Value as Json};

use crate::ops::canvas::{self as wire, ByThrough, Kind, ModelFacts, OutlinedKind, Part, Placed};
use crate::scene::kinds;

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
/// keeps its mark for a while: whoever writes it from an older reading is
/// told that it went.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Mark {
    pub(crate) at: u64,
    pub(crate) by: By,
    /// Since when it has been there. An entry of a keyed list that was taken
    /// out and added again is another.
    pub(crate) made: u64,
}

/// What a node is, by the names `Mark`s have: `text`, `rows.r7`, `place`.
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct Held {
    pub(crate) props: Map<String, Json>,
    pub(crate) marks: BTreeMap<String, Mark>,
}

/// A node's properties, read when they are first asked for: most of a canvas
/// is in nobody's way when one node of it changes.
#[derive(Debug, Clone)]
pub(crate) struct Bag {
    text: (String, String),
    /// None inside for what was stored and does not read.
    read: OnceCell<Option<Held>>,
}

impl Bag {
    pub(crate) fn stored(props: String, marks: String) -> Self {
        Self {
            text: (props, marks),
            read: OnceCell::new(),
        }
    }

    pub(crate) fn of(held: Held) -> Self {
        let read = OnceCell::new();
        let _ = read.set(Some(held));
        Self {
            text: (String::new(), String::new()),
            read,
        }
    }

    fn read(&self) -> &Option<Held> {
        self.read.get_or_init(|| {
            let (props, marks) = &self.text;
            Some(Held {
                props: serde_json::from_str(props).ok()?,
                marks: marks_of(&serde_json::from_str(marks).ok()?)?,
            })
        })
    }

    /// Whether what was stored was asked for and did not read.
    fn is_corrupt(&self) -> bool {
        self.read.get().is_some_and(Option::is_none)
    }

    pub(crate) fn held(&self) -> &Held {
        static NOTHING: LazyLock<Held> = LazyLock::new(Held::default);
        self.read().as_ref().unwrap_or(&NOTHING)
    }

    pub(crate) fn written(&self) -> (String, String) {
        match self.read.get() {
            Some(Some(held)) => (
                Json::Object(held.props.clone()).to_string(),
                marks_as(&held.marks).to_string(),
            ),
            _ => self.text.clone(),
        }
    }
}

/// `{"text": [57, "hand", "usr_…", 12]}`: when, through what, by whom, and
/// since when it has been there.
pub(crate) fn mark_as(mark: &Mark) -> Json {
    let through = if mark.by.is_hand() { "hand" } else { "aqua" };
    serde_json::json!([mark.at, through, mark.by.person.to_string(), mark.made])
}

pub(crate) fn mark_of(value: &Json) -> Option<Mark> {
    let [at, through, person, made] = value.as_array()?.as_slice() else {
        return None;
    };
    let through = match through.as_str()? {
        "hand" => ByThrough::Hand,
        "aqua" => ByThrough::Aqua,
        _ => return None,
    };
    Some(Mark {
        at: at.as_u64()?,
        by: By {
            person: person.as_str()?.parse().ok()?,
            through,
        },
        made: made.as_u64()?,
    })
}

fn marks_as(marks: &BTreeMap<String, Mark>) -> Json {
    let marks = marks
        .iter()
        .map(|(what, mark)| (what.clone(), mark_as(mark)));
    Json::Object(marks.collect())
}

fn marks_of(value: &Json) -> Option<BTreeMap<String, Mark>> {
    let marks = value.as_object()?.iter();
    marks
        .map(|(what, mark)| Some((what.clone(), mark_of(mark)?)))
        .collect()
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
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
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
        let Some((list, key)) = what.split_once('.') else {
            return self.props().get(what);
        };
        let entries = self.props().get(list)?.as_array()?;
        entries
            .iter()
            .find(|entry| kinds::key_of(list, entry).as_deref() == Some(key))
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
        let own = own.map(|(name, value)| (name.clone(), value.clone()));
        kinds::typed(self.kind, own.collect())
    }

    /// Has `f` change what it holds, and works out again what follows from it.
    pub(crate) fn changes(&mut self, f: impl FnOnce(&mut Held)) {
        let mut held = self.bag.held().clone();
        f(&mut held);
        self.holds.clear();
        self.assets.clear();
        for (what, value) in kinds::each(&held.props) {
            self.holds
                .extend(kinds::holding(&what, value).and_then(|it| NodeId::parse(it.node).ok()));
            self.assets
                .extend(kinds::assets(&what, value).into_iter().map(str::to_owned));
        }
        self.bag = Bag::of(held);
    }
}

/// A file a canvas holds a copy of. It never changes.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Asset {
    pub(crate) id: String,
    pub(crate) blob: Digest,
    pub(crate) media: wire::Media,
    pub(crate) size: u64,
    pub(crate) texture_bytes: u64,
    pub(crate) edges: Option<(u64, u64)>,
    pub(crate) model: Option<ModelFacts>,
    /// Of a model: what it is made of, by the places of its nodes.
    pub(crate) parts: Vec<Part>,
    pub(crate) plays: Vec<String>,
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

    pub(crate) fn part(&self, index: u64) -> Option<&Part> {
        let at = self.parts.binary_search_by_key(&index, |it| it.node_index);
        at.ok().map(|at| &self.parts[at])
    }

    /// The one part that is called `name`, if exactly one is.
    pub(crate) fn only(&self, name: &str) -> Option<&Part> {
        let mut called = self
            .parts
            .iter()
            .filter(|it| it.part_name.as_deref() == Some(name));
        called.next().filter(|_| called.next().is_none())
    }
}

/// What was there and is not: when it was removed last, and by whom.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Gone {
    pub(crate) at: u64,
    pub(crate) by: By,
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
    /// What each change found, in the order they were made.
    log: Vec<(NodeId, Option<Node>)>,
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
        self.log.push((id, was));
    }

    pub(crate) fn take(&mut self, id: &NodeId) {
        let was = self.unlink(id);
        self.log.push((id.clone(), was));
    }

    /// How far the log is, to come back to.
    pub(crate) fn mark(&self) -> usize {
        self.log.len()
    }

    /// Takes back every change since `mark`.
    pub(crate) fn back_to(&mut self, mark: usize) {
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

    /// Every node that was put or taken, as it stood before the first of it.
    pub(crate) fn before(&self) -> BTreeMap<&NodeId, Option<&Node>> {
        let mut before = BTreeMap::new();
        for (id, was) in &self.log {
            before.entry(id).or_insert(was.as_ref());
        }
        before
    }
}
