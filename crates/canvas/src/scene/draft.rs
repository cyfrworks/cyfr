// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A canvas as one batch would leave it. Everything the batch writes, moves,
//! clears, drops or removes is asked of `touches` first, whichever operation
//! it follows from: that set, and not the list of operations, is what is
//! held against what was written since, and against locks.

use std::collections::BTreeSet;

use prima::canvas::NodeId;
use prima::{Refusal, ScopeSet};
use serde_json::{Map, Value as Json};

use crate::ops::canvas::{Newer, OutlinedKind, Spot};
use crate::scene::bounds::Known;
use crate::scene::doc::{Asset, Bag, By, Doc, Held, Mark, Node, Weight};
use crate::scene::kinds::{self, Grip};
use crate::scene::refusals as no;
use crate::scene::undo::{Piece, Put, Snapshot, Was};

/// How far apart two neighbours are put, so that much goes between them
/// before anything beside them moves.
const APART: i64 = 1 << 32;
/// The furthest an order is from the middle: every language here holds it.
const FURTHEST: i64 = (1 << 53) - 1;
/// How long the mark of a property that was taken out is kept.
const MARKS_KEPT: u64 = 1_000;

/// What is newer than a batch, or there no more, as its writer is told it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct News {
    pub(crate) node: NodeId,
    pub(crate) what: String,
    pub(crate) at: u64,
    pub(crate) by: By,
}

impl News {
    pub(crate) fn wire(&self) -> Newer {
        Newer {
            by: self.by.wire(),
            node: self.node.to_string(),
            revision: self.at,
            what: self.what.clone(),
        }
    }
}

/// What a piece of a batch comes to where it may not be done.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Stop {
    /// It is told, and nothing of the batch is done.
    News(News),
    /// It names what an operation before it was to make, and that was not
    /// made: what is told of that one says why.
    Follows,
    Refused(Refusal),
}

impl From<Refusal> for Stop {
    fn from(why: Refusal) -> Self {
        Self::Refused(why)
    }
}

pub(crate) type Step<T> = Result<T, Stop>;

/// What a touch is held against.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Since {
    /// The revision the writer had read.
    Read(u64),
    /// The revision that is undone: whatever is newer stays, whoever wrote it.
    Undone(u64),
}

pub(crate) struct Draft {
    pub(crate) doc: Doc,
    pub(crate) by: By,
    /// The revision this makes.
    pub(crate) revision: u64,
    pub(crate) since: Since,
    /// What each write of this is made from.
    pub(crate) sources: ScopeSet,
    /// The nodes this batch adds.
    pub(crate) fresh: BTreeSet<NodeId>,
    /// Those it was to add and did not.
    missing: BTreeSet<NodeId>,
    /// Those it removes.
    removed: BTreeSet<NodeId>,
    /// What stops it, and what it wrote over or let fall.
    pub(crate) stops: Vec<News>,
    pub(crate) replaced: Vec<News>,
    /// What undoes it, piece by piece in the order they were done.
    pub(crate) pieces: Vec<Piece>,
    /// What undoes the piece that is being done.
    puts: Vec<Put>,
    /// The nodes it touched, whatever became of them.
    pub(crate) touched: BTreeSet<NodeId>,
    /// The models it gave an asset.
    pub(crate) results: BTreeSet<NodeId>,
    pub(crate) known: Known,
}

impl Draft {
    pub(crate) fn new(doc: Doc, by: By, since: Since, sources: ScopeSet) -> Self {
        Self {
            revision: doc.revision + 1,
            doc,
            by,
            since,
            sources,
            fresh: BTreeSet::new(),
            missing: BTreeSet::new(),
            removed: BTreeSet::new(),
            stops: Vec::new(),
            replaced: Vec::new(),
            pieces: Vec::new(),
            puts: Vec::new(),
            touched: BTreeSet::new(),
            results: BTreeSet::new(),
            known: Known::new(),
        }
    }

    /// The node `text` names. Its spelling was checked with the batch.
    pub(crate) fn id(text: &str) -> Step<NodeId> {
        NodeId::parse(text).map_err(|_| no::NAME.into())
    }

    /// Takes what a step came to: what is told is told with the rest, and a
    /// refusal is the whole batch's.
    pub(crate) fn settles(&mut self, step: Step<()>) -> Result<(), Refusal> {
        match step {
            Ok(()) => self.seals(),
            Err(stop) => {
                self.puts.clear();
                match stop {
                    Stop::News(news) => self.tells(news),
                    Stop::Follows => {}
                    Stop::Refused(why) => return Err(why),
                }
            }
        }
        Ok(())
    }

    fn tells(&mut self, news: News) {
        let same = |it: &News| it.node == news.node && it.what == news.what;
        if !self.stops.iter().any(same) {
            self.stops.push(news);
        }
    }

    /// What was done since the last of these is one piece of the batch.
    pub(crate) fn seals(&mut self) {
        let puts = std::mem::take(&mut self.puts);
        if !puts.is_empty() {
            self.pieces.push(Piece { puts });
        }
    }

    pub(crate) fn news(&self, node: &NodeId, what: &str, at: u64, by: By) -> News {
        News {
            node: node.clone(),
            what: what.to_owned(),
            at,
            by,
        }
    }

    /// That `id` is not there: when it went, as far as that is kept. One
    /// nobody remembers is told at revision 0, by whoever names it.
    pub(crate) fn is_gone(&self, id: &NodeId) -> News {
        let gone = self.doc.gone.get(id);
        let (at, by) = gone.map_or((0, self.by), |it| (it.at, it.by));
        self.news(id, "gone", at, by)
    }

    /// What `node` is told as when it is `what` and not what the batch takes
    /// it for.
    pub(crate) fn is_other(&self, node: &Node, what: &str) -> Stop {
        Stop::News(self.news(&node.id, what, node.changed, node.by))
    }

    /// Fails unless the batch may name `id`: it is there, and is the one its
    /// writer read, or the batch's own.
    pub(crate) fn named(&self, id: &NodeId) -> Step<&Node> {
        let Some(node) = self.doc.get(id) else {
            return Err(if self.missing.contains(id) {
                Stop::Follows
            } else if self.removed.contains(id) {
                Stop::Refused(no::REMOVED_HERE)
            } else {
                Stop::News(self.is_gone(id))
            });
        };
        match self.since {
            Since::Read(base) if node.made > base && !self.fresh.contains(id) => {
                Err(self.is_other(node, "there"))
            }
            _ => Ok(node),
        }
    }

    /// Whether `mark` is newer than what this is held against. What this very
    /// batch wrote is not.
    fn is_newer(&self, at: u64) -> bool {
        let (Since::Read(since) | Since::Undone(since)) = self.since;
        at > since && at != self.revision
    }

    /// Asks for the property `what` of the node `id`, which is there. A lock
    /// stops anyone, and so does what is newer for a turn and for an undo. A
    /// hand is told what it writes over.
    pub(crate) fn touches(&mut self, id: &NodeId, what: &str) -> Step<()> {
        self.touched.insert(id.clone());
        let Some(node) = self.doc.get(id) else {
            return Ok(());
        };
        if self.fresh.contains(id) {
            return Ok(());
        }
        // A hand unlocks what is locked. A turn does not.
        let unlocks = what == "locked" && self.by.is_hand();
        if node.is_locked() && !unlocks {
            let mark = node.mark("locked");
            let (at, by) = mark.map_or((node.changed, node.by), |it| (it.at, it.by));
            return Err(Stop::News(self.news(id, "locked", at, by)));
        }
        let newer = node.mark(what).filter(|mark| self.is_newer(mark.at));
        let newer = newer.map(|mark| self.news(id, what, mark.at, mark.by));
        self.is_told(newer)
    }

    fn is_told(&mut self, newer: Option<News>) -> Step<()> {
        let Some(news) = newer else {
            return Ok(());
        };
        if matches!(self.since, Since::Undone(_)) || !self.by.is_hand() {
            return Err(Stop::News(news));
        }
        if !self.replaced.contains(&news) {
            self.replaced.push(news);
        }
        Ok(())
    }

    /// Tells that `what` of the node `id` is let fall, whenever it was written:
    /// what it was of is there no more.
    fn falls(&mut self, id: &NodeId, what: &str) {
        let mark = self.doc.get(id).and_then(|node| node.mark(what)).copied();
        let news = mark.map(|it| self.news(id, what, it.at, it.by));
        if let Some(news) = news.filter(|it| !self.replaced.contains(it)) {
            self.replaced.push(news);
        }
    }

    /// The same for everything of the node `id`, and for what people did
    /// with it: it goes as a whole.
    pub(crate) fn touches_all(&mut self, id: &NodeId) -> Step<()> {
        let Some(node) = self.doc.get(id) else {
            return Ok(());
        };
        let marks: Vec<String> = node.bag.held().marks.keys().cloned().collect();
        let used = node.used.filter(|used| self.is_newer(used.last));
        let used = used.map(|used| self.news(id, "acted", used.last, By::hand(used.by)));
        // What a node lacks may still be locked.
        self.touches(id, "place")?;
        for what in marks {
            self.touches(id, &what)?;
        }
        if self.fresh.contains(id) {
            return Ok(());
        }
        self.is_told(used)
    }

    /// Writes down how to undo something of `id`. A node the batch itself
    /// adds is undone whole.
    pub(crate) fn records(&mut self, id: &NodeId, put: Put) {
        if !self.fresh.contains(id) {
            self.puts.push(put);
        }
    }

    /// The same whatever it is of: what puts back nodes that were there before
    /// this batch.
    pub(crate) fn records_alone(&mut self, put: Put) {
        self.puts.push(put);
    }

    /// Has the node `id` hold `value` as `what`, or nothing.
    pub(crate) fn puts(&mut self, id: &NodeId, what: &str, value: Option<Json>) -> Step<()> {
        let Some(node) = self.doc.get(id) else {
            return Ok(());
        };
        let mut node = node.clone();
        let was = node.value(what).cloned();
        let mark = node.mark(what).copied();
        let undoes = Put::Value {
            node: Was::of(&node),
            what: what.to_owned(),
            since: was.as_ref().and(mark).map(|mark| mark.made),
            holds: self.holds_of(what, was.as_ref()),
            place: place_of(&node, what),
            value: was.clone(),
        };
        self.records(id, undoes);
        let made = mark.filter(|_| was.is_some()).map(|mark| mark.made);
        let mark = Mark {
            at: self.revision,
            by: self.by,
            made: made.unwrap_or(self.revision),
        };
        self.writes(&mut node, what, value, mark, None);
        self.doc.put(node);
        Ok(())
    }

    /// Puts `value` as `what` into `node`, at `mark` and, for an entry that is
    /// new to its list, at `place` in it.
    pub(crate) fn writes(
        &self,
        node: &mut Node,
        what: &str,
        value: Option<Json>,
        mark: Mark,
        place: Option<usize>,
    ) {
        let forgotten = self.revision.saturating_sub(MARKS_KEPT);
        node.changes(|held| {
            write(&mut held.props, what, value, place);
            held.marks.insert(what.to_owned(), mark);
            let there: BTreeSet<String> = kinds::each(&held.props).map(|(it, _)| it).collect();
            held.marks.retain(|what, mark| {
                what == "place" || there.contains(what) || mark.at > forgotten
            });
        });
        self.signs(node);
    }

    /// The node was written by this batch.
    pub(crate) fn signs(&self, node: &mut Node) {
        node.changed = self.revision;
        node.by = self.by;
        node.sources.absorb(&self.sources);
    }

    /// Each node that `value`, as the property `what`, holds on to, and since
    /// when that one is there.
    pub(crate) fn holds_of(&self, what: &str, value: Option<&Json>) -> Vec<Was> {
        let held = value.and_then(|value| kinds::holding(what, value));
        let held = held.and_then(|it| self.doc.get(&NodeId::parse(it.node).ok()?));
        held.map(Was::of).into_iter().collect()
    }

    /// Fails unless everything the property `what` of `id` would name is
    /// there and is of the kind it is taken for.
    pub(crate) fn names(&self, id: &NodeId, what: &str, value: &Json) -> Step<()> {
        for asset in kinds::assets(what, value) {
            if !self.doc.assets.contains_key(asset) {
                return Err(Stop::News(self.news(id, what, 0, self.by)));
            }
        }
        let Some(holding) = kinds::holding(what, value) else {
            return Ok(());
        };
        let held = Self::id(holding.node)?;
        if held == *id {
            return Err(no::HOLDS_ITSELF.into());
        }
        let node = self.named(&held)?;
        if let Some(param) = holding.param {
            if node.kind != OutlinedKind::Model {
                return Err(self.is_other(node, "kind"));
            }
            let param = format!("params.{param}");
            if node.value(&param).is_none() {
                let mark = node.mark(&param).copied();
                let (at, by) = mark.map_or((node.changed, node.by), |it| (it.at, it.by));
                return Err(Stop::News(self.news(&held, &param, at, by)));
            }
        }
        if let Some(part) = holding.part {
            let asset = node.text("asset").and_then(|it| self.doc.assets.get(it));
            if asset.and_then(|it| it.part(part)).is_none() {
                return Err(self.is_other(node, &format!("parts.{part}")));
            }
        }
        if what == "opens_at" && node.kind != OutlinedKind::Camera {
            return Err(self.is_other(node, "kind"));
        }
        Ok(())
    }

    /// Where `at` puts something of `kind`: the container, and its place
    /// there.
    pub(crate) fn spot(
        &mut self,
        id: &NodeId,
        kind: OutlinedKind,
        at: Option<&Spot>,
    ) -> Step<(Option<NodeId>, i64)> {
        let inside = at.and_then(|it| it.inside.as_deref());
        let inside = inside.map(Self::id).transpose()?;
        self.holds_kind(inside.as_ref(), kind)?;
        let Some(spot) = at else {
            // Last, whatever that comes after: its writer names none of it.
            let last = self.doc.within(None).next_back();
            let last = last.map(|it| it.id.clone());
            return Ok((None, self.order_after(None, last.as_ref(), id)));
        };
        // One that names nothing before it is first.
        let after = spot.after.as_deref().map(Self::id).transpose()?;
        if let Some(after) = &after {
            if after == id {
                return Err(no::HOLDS_ITSELF.into());
            }
            let beside = self.named(after)?;
            if beside.inside != inside {
                let mark = beside.mark("place").copied();
                let (at, by) = mark.map_or((beside.changed, beside.by), |it| (it.at, it.by));
                return Err(Stop::News(self.news(after, "place", at, by)));
            }
        }
        let order = self.order_after(inside.as_ref(), after.as_ref(), id);
        Ok((inside, order))
    }

    /// Fails unless `container`, or the board itself, holds things of `kind`.
    pub(crate) fn holds_kind(&self, container: Option<&NodeId>, kind: OutlinedKind) -> Step<()> {
        let Some(container) = container else {
            return if kinds::is_of_boards(kind) {
                Ok(())
            } else {
                Err(no::NOT_HELD.into())
            };
        };
        let node = self.named(container)?;
        let in_scene = node.kind == OutlinedKind::Scene || self.doc.is_in_scene(container);
        let holds = kinds::is_container(node.kind)
            && if in_scene {
                kinds::is_of_scenes(kind)
            } else {
                kinds::is_of_boards(kind)
            };
        if holds {
            Ok(())
        } else if self.fresh.contains(container) {
            // Its writer made it so in this very batch.
            Err(no::NOT_HELD.into())
        } else {
            Err(self.is_other(node, "kind"))
        }
    }

    /// An order between `after` and what comes next in the container. Where
    /// nothing goes between the two any more, everything there is spread out
    /// again: that writes nothing of anyone's.
    fn order_after(&mut self, inside: Option<&NodeId>, after: Option<&NodeId>, id: &NodeId) -> i64 {
        for _ in 0..2 {
            let mut before = None;
            let mut next = None;
            let mut found = after.is_none();
            for node in self.doc.within(inside).filter(|it| it.id != *id) {
                if found {
                    next = Some(node.order);
                    break;
                }
                if Some(&node.id) == after {
                    before = Some(node.order);
                    found = true;
                }
            }
            let order = match (before, next) {
                (None, None) => Some(0),
                (Some(before), None) => before.checked_add(APART).filter(|it| *it <= FURTHEST),
                (None, Some(next)) => next.checked_sub(APART).filter(|it| *it >= -FURTHEST),
                (Some(before), Some(next)) => {
                    let between = before + (next - before) / 2;
                    (between > before && between < next).then_some(between)
                }
            };
            if let Some(order) = order {
                return order;
            }
            let beside: Vec<Node> = self.doc.within(inside).cloned().collect();
            for (nth, mut node) in (0..).zip(beside) {
                node.order = nth * APART;
                node.changed = self.revision;
                self.doc.put(node);
            }
        }
        // 500 beside each other are never as far as the last.
        0
    }

    /// Adds a node of `props`, which are its kind's and its own.
    pub(crate) fn adds(
        &mut self,
        id: &NodeId,
        kind: OutlinedKind,
        at: Option<&Spot>,
        props: Map<String, Json>,
    ) -> Step<()> {
        let added = self.is_added(id, kind, at, props);
        if added.is_err() {
            self.missing.insert(id.clone());
        }
        added
    }

    fn is_added(
        &mut self,
        id: &NodeId,
        kind: OutlinedKind,
        at: Option<&Spot>,
        props: Map<String, Json>,
    ) -> Step<()> {
        if let Some(node) = self.doc.get(id) {
            return Err(self.is_other(node, "there"));
        }
        let (inside, order) = self.spot(id, kind, at)?;
        for (what, value) in kinds::each(&props) {
            self.names(id, &what, value)?;
        }
        let mark = Mark {
            at: self.revision,
            by: self.by,
            made: self.revision,
        };
        let marks = kinds::each(&props).map(|(what, _)| (what, mark));
        let marks = marks.chain([("place".to_owned(), mark)]).collect();
        let mut node = Node {
            id: id.clone(),
            kind,
            inside,
            order,
            bag: Bag::of(Held { props, marks }),
            holds: BTreeSet::new(),
            assets: BTreeSet::new(),
            placed: None,
            made: self.revision,
            changed: self.revision,
            by: self.by,
            used: None,
            weight: Weight::default(),
            sources: self.sources.clone(),
        };
        node.changes(|_| {});
        self.records_alone(Put::Remove {
            nodes: vec![Was::of(&node)],
        });
        self.fresh.insert(id.clone());
        self.touched.insert(id.clone());
        self.doc.put(node);
        Ok(())
    }

    /// What undoes the batch, in its order. A node it added goes with what
    /// that was put inside, where the batch added that too.
    pub(crate) fn undoing(&mut self) -> Vec<Piece> {
        let goes_alone = |was: &Was| {
            let inside = self.doc.get(&was.id).map(|node| node.inside.as_ref());
            let within = inside.is_some_and(|it| it.is_some_and(|it| self.fresh.contains(it)));
            !within && self.fresh.contains(&was.id)
        };
        let mut pieces = std::mem::take(&mut self.pieces);
        for piece in &mut pieces {
            piece.puts.retain(|put| match put {
                Put::Remove { nodes } => nodes
                    .iter()
                    .all(|was| was.made != self.revision || goes_alone(was)),
                Put::Value { .. } | Put::Place { .. } | Put::Restore { .. } => true,
            });
        }
        pieces.retain(|piece| !piece.puts.is_empty());
        pieces
    }

    /// Puts the node `id` inside `inside` at `order`.
    pub(crate) fn moves(&mut self, id: &NodeId, inside: Option<NodeId>, order: i64) -> Step<()> {
        let Some(node) = self.doc.get(id) else {
            return Ok(());
        };
        let mut node = node.clone();
        let container = node.inside.as_ref().and_then(|it| self.doc.get(it));
        let undoes = Put::Place {
            node: Was::of(&node),
            inside: container.map(Was::of),
            order: node.order,
        };
        self.records(id, undoes);
        (node.inside, node.order) = (inside, order);
        let mark = Mark {
            at: self.revision,
            by: self.by,
            made: node.made,
        };
        node.changes(|held| {
            held.marks.insert("place".to_owned(), mark);
        });
        self.signs(&mut node);
        self.doc.put(node);
        Ok(())
    }

    /// Everything that goes when `ids` do, each after what it is inside, and
    /// everything that is cleared: a property and the node it is of.
    pub(crate) fn follows(&self, ids: &[NodeId]) -> (Vec<NodeId>, Vec<(NodeId, String)>) {
        let mut goes: Vec<NodeId> = Vec::new();
        let mut seen: BTreeSet<NodeId> = BTreeSet::new();
        let mut asked: Vec<NodeId> = ids.to_vec();
        let mut at = 0;
        while at < asked.len() {
            let id = asked[at].clone();
            at += 1;
            if !self.doc.has(&id) || !seen.insert(id.clone()) {
                continue;
            }
            goes.push(id.clone());
            asked.extend(self.doc.within(Some(&id)).map(|it| it.id.clone()));
            for holder in self.doc.holders(&id) {
                let firm = kinds::each(holder.props()).any(|(what, value)| {
                    kinds::holding(&what, value)
                        .is_some_and(|it| it.node == id.as_str() && it.grip == Grip::Firm)
                });
                if firm {
                    asked.push(holder.id.clone());
                }
            }
        }
        let mut cleared = Vec::new();
        for id in &goes {
            for holder in self.doc.holders(id).filter(|it| !seen.contains(&it.id)) {
                for (what, value) in kinds::each(holder.props()) {
                    let holds = kinds::holding(&what, value);
                    if holds.is_some_and(|it| it.node == id.as_str()) {
                        cleared.push((holder.id.clone(), what));
                    }
                }
            }
        }
        (goes, cleared)
    }

    /// Removes `ids`, with all inside them and all that holds on to any of
    /// it.
    pub(crate) fn removes(&mut self, ids: &[NodeId]) -> Step<()> {
        let (goes, cleared) = self.follows(ids);
        for id in &goes {
            self.touches_all(id)?;
        }
        for (id, what) in &cleared {
            self.touches(id, what)?;
        }
        for (id, what) in cleared {
            let value = self.doc.get(&id).and_then(|node| node.value(&what));
            let left = value.and_then(|value| kinds::let_go(&what, value));
            self.puts(&id, &what, left)?;
        }
        let snapshots: Vec<Snapshot> = goes
            .iter()
            .filter(|id| !self.fresh.contains(*id))
            .filter_map(|id| Snapshot::of(&self.doc, id))
            .collect();
        if !snapshots.is_empty() {
            self.records_alone(Put::Restore { nodes: snapshots });
        }
        for id in goes.iter().rev() {
            self.doc.take(id);
            self.fresh.remove(id);
            self.results.remove(id);
        }
        self.removed.extend(goes);
        Ok(())
    }

    /// Gives the model `id` another asset: each of its overrides and each hold
    /// on a part of it goes to the part of the new file that has its name, if
    /// that name is one part's alone in both, and is dropped otherwise, which
    /// is told.
    pub(crate) fn reassigns(&mut self, id: &NodeId, asset: &str) -> Step<()> {
        let old = self.doc.get(id).and_then(|node| node.text("asset"));
        let old = old.and_then(|old| self.doc.assets.get(old)).cloned();
        let new = self.doc.assets.get(asset).cloned();
        self.puts(id, "asset", Some(Json::from(asset)))?;
        if old.as_ref().map(|it| it.blob) == new.as_ref().map(|it| it.blob) {
            return Ok(());
        }
        let goes_to = |part: u64| -> Option<(u64, String)> {
            let (old, new): (&Asset, &Asset) = (old.as_ref()?, new.as_ref()?);
            let name = old.part(part)?.part_name.as_deref()?;
            let there = old.only(name).and(new.only(name))?;
            Some((there.node_index, name.to_owned()))
        };
        self.carries_parts(id, &goes_to)?;
        self.carries_holds(id, &goes_to)
    }

    fn carries_parts(
        &mut self,
        id: &NodeId,
        goes_to: &impl Fn(u64) -> Option<(u64, String)>,
    ) -> Step<()> {
        let parts = self.doc.get(id).and_then(|node| node.props().get("parts"));
        let parts: Vec<Json> = parts.and_then(Json::as_array).cloned().unwrap_or_default();
        let place = |part: &Json| part.get("node_index").and_then(Json::as_u64);
        for part in &parts {
            if let Some(at) = place(part) {
                self.touches(id, &format!("parts.{at}"))?;
            }
        }
        // All are let go of before any is put: one may go where another was.
        for part in &parts {
            if let Some(at) = place(part) {
                if goes_to(at).is_none() {
                    self.falls(id, &format!("parts.{at}"));
                }
                self.puts(id, &format!("parts.{at}"), None)?;
            }
        }
        for mut part in parts {
            let Some((to, name)) = place(&part).and_then(goes_to) else {
                continue;
            };
            if let Some(held) = part.as_object_mut() {
                held.insert("node_index".to_owned(), to.into());
                held.insert("part_name".to_owned(), name.into());
            }
            self.puts(id, &format!("parts.{to}"), Some(part))?;
        }
        Ok(())
    }

    /// Every hold on a part of the model `id`: whose it is, as what, and the
    /// part.
    pub(crate) fn holds_on_parts(&self, id: &NodeId) -> Vec<(NodeId, String, Json, u64)> {
        let mut holds = Vec::new();
        for holder in self.doc.holders(id) {
            for (what, value) in kinds::each(holder.props()) {
                let on = kinds::holding(&what, value).filter(|it| it.node == id.as_str());
                if let Some(part) = on.and_then(|it| it.part) {
                    holds.push((holder.id.clone(), what, value.clone(), part));
                }
            }
        }
        holds
    }

    fn carries_holds(
        &mut self,
        id: &NodeId,
        goes_to: &impl Fn(u64) -> Option<(u64, String)>,
    ) -> Step<()> {
        for (holder, what, mut value, part) in self.holds_on_parts(id) {
            self.touches(&holder, &what)?;
            if goes_to(part).is_none() {
                self.falls(&holder, &what);
            }
            let hold = if what.starts_with("rows.") {
                value.get_mut("about")
            } else {
                Some(&mut value)
            };
            if let Some(hold) = hold.and_then(Json::as_object_mut) {
                hold.remove("node_index");
                hold.remove("part_name");
                // The point is of the node's own space, and stays.
                if let Some((to, name)) = goes_to(part) {
                    hold.insert("node_index".to_owned(), to.into());
                    hold.insert("part_name".to_owned(), name.into());
                }
            }
            self.puts(&holder, &what, Some(value))?;
        }
        Ok(())
    }
}

/// Where the entry `what` is in its list, for one that is an entry.
fn place_of(node: &Node, what: &str) -> Option<usize> {
    let (list, key) = what.split_once('.')?;
    let entries = node.props().get(list)?.as_array()?;
    entries
        .iter()
        .position(|entry| kinds::key_of(list, entry).as_deref() == Some(key))
}

/// Has `props` hold `value` as `what`, or nothing. An entry stays where it
/// is in its list, and one that is new comes at `place`, or last.
fn write(props: &mut Map<String, Json>, what: &str, value: Option<Json>, place: Option<usize>) {
    let Some((list, key)) = what.split_once('.') else {
        match value {
            Some(value) => props.insert(what.to_owned(), value),
            None => props.remove(what),
        };
        return;
    };
    let entries = props.entry(list).or_insert_with(|| Json::Array(Vec::new()));
    let Some(entries) = entries.as_array_mut() else {
        return;
    };
    let at = entries
        .iter()
        .position(|entry| kinds::key_of(list, entry).as_deref() == Some(key));
    match (at, value) {
        (Some(at), Some(value)) => entries[at] = value,
        (Some(at), None) => {
            entries.remove(at);
        }
        (None, Some(value)) => {
            let place = place.unwrap_or(entries.len()).min(entries.len());
            entries.insert(place, value);
        }
        (None, None) => {}
    }
    // A list of nothing is no list: it is as if nobody had written one.
    if entries.is_empty() {
        props.remove(list);
    }
}
