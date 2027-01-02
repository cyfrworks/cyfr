// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A canvas as one batch would leave it. Everything the batch writes, moves,
//! clears, drops or removes is asked of `touches` first, whichever operation
//! it follows from: that set, and not the list of operations, is what is
//! held against what was written since, and against locks.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::json::MAX_SAFE_INTEGER;
use prima::{Refusal, ScopeSet};
use serde_json::{Map, Value as Json};

use crate::ops::canvas::{Newer, OutlinedKind, Spot};
use crate::scene::bounds::{self, Known};
use crate::scene::doc::{Bag, By, Doc, Held, Mark, Node, Weight};
use crate::scene::kinds::{self, Grip};
use crate::scene::refusals as no;
use crate::scene::undo::{Grasp, Of, Piece, Put, Snapshot, Was};
use crate::scene::voxels::Standing;

/// How far apart two neighbours are put, so that much goes between them
/// before anything beside them moves.
const APART: i64 = 1 << 32;
/// The furthest an order is from the middle: every language here holds it.
const FURTHEST: i64 = MAX_SAFE_INTEGER.cast_signed();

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

/// What is told of nodes, each thing of each once, in the order it came.
#[derive(Debug, Default)]
pub(crate) struct Heard {
    pub(crate) news: Vec<News>,
    said: BTreeSet<(NodeId, String)>,
}

impl Heard {
    pub(crate) fn is_empty(&self) -> bool {
        self.news.is_empty()
    }

    pub(crate) fn hears(&mut self, news: News) {
        if self.said.insert((news.node.clone(), news.what.clone())) {
            self.news.push(news);
        }
    }
}

impl Extend<News> for Heard {
    fn extend<I: IntoIterator<Item = News>>(&mut self, all: I) {
        all.into_iter().for_each(|news| self.hears(news));
    }
}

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
    /// Those it brings back, for one that undoes.
    pub(crate) restored: BTreeSet<NodeId>,
    /// Those it takes out again, for one that undoes, and which revision had
    /// removed each before, or 0 where none had.
    pub(crate) again: BTreeMap<NodeId, u64>,
    /// Those it was to add and did not.
    missing: BTreeSet<NodeId>,
    /// Those it says it removes. What else goes with them it does not say.
    pub(crate) removed: BTreeSet<NodeId>,
    /// What stops it, and what it wrote over or let fall.
    pub(crate) stops: Heard,
    pub(crate) replaced: Heard,
    /// What undoes it, piece by piece in the order they were done.
    pub(crate) pieces: Vec<Piece>,
    /// What undoes the piece that is being done.
    puts: Vec<Put>,
    /// How much it changed, as `bounds::MAX_WRITES` counts it.
    writes: usize,
    /// The file each model showed before that piece gave it another, which is
    /// the one that what is written down of its parts is of.
    showed: BTreeMap<NodeId, Option<Digest>>,
    /// The nodes it touched, whatever became of them.
    pub(crate) touched: BTreeSet<NodeId>,
    /// The models it gave an asset, and the assets it brings in.
    pub(crate) results: BTreeSet<NodeId>,
    pub(crate) brings: BTreeSet<String>,
    /// What was worked out of the shapes it gives, and of each whose fills it
    /// puts back.
    pub(crate) known: Known,
    pub(crate) stood: BTreeMap<NodeId, Standing>,
    /// Whether what is there now was held to all of a canvas's rules.
    pub(crate) is_held: bool,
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
            restored: BTreeSet::new(),
            again: BTreeMap::new(),
            missing: BTreeSet::new(),
            removed: BTreeSet::new(),
            stops: Heard::default(),
            replaced: Heard::default(),
            pieces: Vec::new(),
            puts: Vec::new(),
            writes: 0,
            showed: BTreeMap::new(),
            touched: BTreeSet::new(),
            results: BTreeSet::new(),
            brings: BTreeSet::new(),
            known: Known::new(),
            stood: BTreeMap::new(),
            is_held: false,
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
            Ok(()) if self.writes > bounds::MAX_WRITES => return Err(no::WRITES),
            Ok(()) => self.seals(),
            Err(stop) => {
                self.unseals();
                match stop {
                    Stop::News(news) => self.stops.hears(news),
                    Stop::Follows => {}
                    Stop::Refused(why) => return Err(why),
                }
            }
        }
        Ok(())
    }

    /// What was done since the last of these is one piece of the batch.
    pub(crate) fn seals(&mut self) {
        self.showed.clear();
        let puts = std::mem::take(&mut self.puts);
        if !puts.is_empty() {
            self.pieces.push(Piece { puts });
        }
    }

    /// What was done since then was taken back.
    pub(crate) fn unseals(&mut self) {
        self.puts.clear();
        self.showed.clear();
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
    pub(crate) fn is_newer(&self, at: u64) -> bool {
        let (Since::Read(since) | Since::Undone(since)) = self.since;
        at > since && at != self.revision
    }

    /// What is newer of the property `what` of `node` than what this is held
    /// against. Nobody knows of one that may have been taken out since and has
    /// no mark any more: it is told at revision 0, by whoever names it.
    pub(crate) fn newer(&self, node: &Node, what: &str) -> Option<News> {
        let Some(mark) = node.mark(what) else {
            let is_unknown = self.is_newer(node.bag.held().folded);
            return is_unknown.then(|| self.news(&node.id, what, 0, self.by));
        };
        let is_newer = self.is_newer(mark.at);
        is_newer.then(|| self.news(&node.id, what, mark.at, mark.by))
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
        let newer = self.newer(node, what);
        self.is_told(newer)
    }

    fn is_told(&mut self, newer: Option<News>) -> Step<()> {
        let Some(news) = newer else {
            return Ok(());
        };
        if matches!(self.since, Since::Undone(_)) || !self.by.is_hand() {
            return Err(Stop::News(news));
        }
        self.replaced.hears(news);
        Ok(())
    }

    /// Tells that `what` of the node `id` is let fall, whenever it was written:
    /// what it was of is there no more.
    fn falls(&mut self, id: &NodeId, what: &str) {
        let mark = self.doc.get(id).and_then(|node| node.mark(what)).copied();
        let news = mark.map(|it| self.news(id, what, it.at, it.by));
        self.replaced.extend(news);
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

    /// Writes down what puts back nodes that were there before this batch, or
    /// takes out those it adds. Whatever else is done to one it adds is undone
    /// with that.
    pub(crate) fn records_alone(&mut self, put: Put) {
        self.puts.push(put);
    }

    /// Whether the node `id` was not there before the batch. What is done to it
    /// is undone with the whole of it, and is written down nowhere else.
    fn is_new_here(&self, id: &NodeId) -> bool {
        self.fresh.contains(id) || self.restored.contains(id)
    }

    /// Has the node `id` hold `value` as `what`, or nothing.
    pub(crate) fn puts(&mut self, id: &NodeId, what: &str, value: Option<Json>) {
        let made = self.records(id, what);
        let mark = self.mark_since(made);
        self.writes(id, what, value, mark, None);
    }

    /// That something is there since now, or again, which was made at `since`.
    pub(crate) fn mark_since(&self, since: Option<u64>) -> Mark {
        Mark {
            at: self.revision,
            by: self.by,
            made: since.unwrap_or(self.revision),
            shaped: None,
            back: None,
        }
    }

    /// The mark of what an undo puts back, which the revision `wrote` had
    /// written.
    pub(crate) fn mark_back(&self, since: Option<u64>, wrote: Option<u64>) -> Mark {
        Mark {
            back: wrote,
            ..self.mark_since(since)
        }
    }

    /// Which revision wrote what is there as the property `what` of `node`,
    /// or took it out. What has no mark of that went no later than any that is
    /// folded.
    fn wrote(node: &Node, what: &str) -> u64 {
        node.mark(what)
            .map_or(node.bag.held().folded, |mark| mark.wrote())
    }

    /// Counts that the property `what` of the node `id` is about to change,
    /// and writes down what it is. Answers since when that is there.
    pub(crate) fn records(&mut self, id: &NodeId, what: &str) -> Option<u64> {
        self.writes += 1;
        let node = self.doc.get(id)?;
        let mark = node.mark(what).copied();
        let was = node.value(what).cloned();
        let made = mark.filter(|_| was.is_some()).map(|mark| mark.made);
        if !self.is_new_here(id) {
            let grasp = was.as_ref().and_then(|it| self.grasp(id, what, it));
            self.puts.push(Put::Value {
                node: Was::of(node),
                what: what.to_owned(),
                since: made,
                wrote: Some(Self::wrote(node, what)),
                left: None,
                holds: grasp.into_iter().collect(),
                place: node.place_of(what),
                stands: (what == "fills").then(|| self.standing(node)).flatten(),
                value: was,
            });
        }
        if what == "asset" && !self.showed.contains_key(id) {
            let shows = self.shows(id);
            self.showed.insert(id.clone(), shows);
        }
        made
    }

    /// Puts `value` as `what` into the node `id`, at `mark` and, for an entry
    /// of a list, at `place` in it.
    pub(crate) fn writes(
        &mut self,
        id: &NodeId,
        what: &str,
        value: Option<Json>,
        mark: Mark,
        place: Option<usize>,
    ) {
        let mark = Mark {
            shaped: self.shaped(id, what, value.as_ref()),
            ..mark
        };
        self.doc.writes(id, what, value, mark, place);
        self.signs(id);
    }

    /// Who made the parameter `what` of `id` what it is, where `value` leaves it
    /// that and only stands elsewhere: whoever moves it has not drawn it.
    fn shaped(&self, id: &NodeId, what: &str, value: Option<&Json>) -> Option<(u64, By)> {
        if kinds::list_of(what) != "params" {
            return None;
        }
        let node = self.doc.get(id)?;
        let is_same = kinds::shown_of(node.value(what)?) == kinds::shown_of(value?);
        node.mark(what).filter(|_| is_same).map(Mark::shaped)
    }

    /// The node `id` was written by this batch.
    fn signs(&mut self, id: &NodeId) {
        let (revision, by, sources) = (self.revision, self.by, &self.sources);
        self.doc.change(id, |node| {
            (node.changed, node.by) = (revision, by);
            node.sources.absorb(sources);
        });
    }

    /// The file that the model `id` shows.
    pub(crate) fn shows(&self, id: &NodeId) -> Option<Digest> {
        let asset = self.doc.get(id).and_then(|node| node.text("asset"));
        Some(self.doc.assets.get(asset?)?.blob)
    }

    /// What the shape of `node` leaves standing, where that was worked out
    /// before.
    pub(crate) fn standing(&self, node: &Node) -> Option<Standing> {
        let is_new = |mark: &Mark| mark.at == self.revision;
        if node.mark("fills").is_some_and(is_new) {
            return self.knows(node);
        }
        bounds::standing(node)
    }

    /// What the fills that `node` was given leave standing, where somebody
    /// worked that out.
    pub(crate) fn knows(&self, node: &Node) -> Option<Standing> {
        let worked_out = || self.known.get(&node.value("fills")?.to_string());
        self.stood.get(&node.id).or_else(worked_out).copied()
    }

    /// What `value`, as the property `what` of `id`, names of the canvas: the
    /// very node, and the very parameter or the very file whose part it is.
    /// What is said of a part of a model is of the file it shows.
    pub(crate) fn grasp(&self, id: &NodeId, what: &str, value: &Json) -> Option<Grasp> {
        let part = |of: &NodeId, place: u64| {
            let showed = self.showed.get(of).copied();
            let blob = showed.unwrap_or_else(|| self.shows(of))?;
            Some(Of::Part { place, blob })
        };
        if what.starts_with("parts.") {
            let of = part(id, value.get("node_index")?.as_u64()?);
            let node = Was::of(self.doc.get(id)?);
            return Some(Grasp { node, of });
        }
        let holding = kinds::holding(what, value)?;
        let held = self.doc.get(&NodeId::parse(holding.node).ok()?)?;
        let param = holding.param.and_then(|key| {
            let mark = held.mark(&format!("params.{key}"))?;
            Some(Of::Param {
                key: key.to_owned(),
                made: mark.made,
            })
        });
        let part = holding.part.and_then(|place| part(&held.id, place));
        Some(Grasp {
            node: Was::of(held),
            of: param.or(part),
        })
    }

    /// Fails unless everything that `value`, as the property `what` of `id`,
    /// would name is there and is of the kind it is taken for.
    pub(crate) fn names(
        &self,
        (id, kind): (&NodeId, OutlinedKind),
        what: &str,
        value: &Json,
    ) -> Step<()> {
        for asset in kinds::assets(what, value) {
            let held = self.doc.assets.get(asset);
            if held.is_some_and(|it| kinds::shows(kind, what != "asset", it.media)) {
                continue;
            }
            if held.is_some() && self.brings.contains(asset) {
                return Err(no::NOT_ITS_KIND.into());
            }
            return Err(Stop::News(self.news(id, what, 0, self.by)));
        }
        let Some(holding) = kinds::holding(what, value) else {
            return Ok(());
        };
        let held = Self::id(holding.node)?;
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
            if asset.is_none_or(|it| !it.parts.has(part)) {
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
        self.holds_kind(inside.as_ref(), (id, kind))?;
        let Some(spot) = at else {
            // Last, whatever that comes after: its writer names none of it.
            let last = self.doc.within(None).next_back();
            let last = last.map(|it| it.id.clone());
            return Ok((None, self.order_after(None, last.as_ref(), id)));
        };
        // One that names nothing before it is first.
        let after = spot.after.as_deref().map(Self::id).transpose()?;
        if let Some(after) = &after {
            let beside = self.named(after)?;
            if beside.inside != inside {
                return Err(Stop::News(self.is_elsewhere(beside)));
            }
        }
        let order = self.order_after(inside.as_ref(), after.as_ref(), id);
        Ok((inside, order))
    }

    /// `node` as it is told for being where it is.
    pub(crate) fn is_elsewhere(&self, node: &Node) -> News {
        let mark = node.mark("place").copied();
        let (at, by) = mark.map_or((node.changed, node.by), |it| (it.at, it.by));
        self.news(&node.id, "place", at, by)
    }

    /// Whether the batch itself put the node `id` there.
    pub(crate) fn is_own(&self, id: &NodeId) -> bool {
        self.fresh.contains(id)
    }

    /// Fails unless `container`, or the board itself, holds things of `kind`,
    /// which `id` is one of. It is refused where the batch alone says all that
    /// this goes by. What somebody drew before is told.
    pub(crate) fn holds_kind(
        &self,
        container: Option<&NodeId>,
        (id, kind): (&NodeId, OutlinedKind),
    ) -> Step<()> {
        let stored = |node: &NodeId| self.doc.get(node).filter(|_| !self.is_own(node));
        let Some(container) = container else {
            if kinds::is_of_boards(kind) {
                return Ok(());
            }
            return Err(stored(id).map_or(no::NOT_HELD.into(), |it| self.is_other(it, "kind")));
        };
        let node = self.named(container)?;
        let in_scene = node.kind == OutlinedKind::Scene || self.doc.is_in_scene(container);
        let holds = if in_scene {
            kinds::is_of_scenes(kind)
        } else {
            kinds::is_of_boards(kind)
        };
        if holds && kinds::is_container(node.kind) {
            return Ok(());
        }
        if self.is_own(container) && !kinds::is_container(node.kind) {
            return Err(no::NOT_HELD.into());
        }
        // Whether it is in a scene is for what it is in to say.
        let above = self.doc.above(container).map(|it| &it.id);
        let mut says = [container].into_iter().chain(above);
        let told = says.find_map(stored).or_else(|| stored(id));
        Err(told.map_or(no::NOT_HELD.into(), |it| self.is_other(it, "kind")))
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
            let beside = self.doc.within(inside).map(|it| it.id.clone());
            let beside: Vec<NodeId> = beside.collect();
            for (nth, id) in (0..).zip(beside) {
                self.doc.moves(&id, inside.cloned(), nth * APART);
                self.is_seen_anew(&id);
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
            self.names((id, kind), &what, value)?;
        }
        let mark = Mark {
            at: self.revision,
            by: self.by,
            made: self.revision,
            shaped: None,
            back: None,
        };
        let marks = kinds::each(&props).map(|(what, _)| (what, mark));
        let marks = marks.chain([("place".to_owned(), mark)]).collect();
        let node = Node {
            id: id.clone(),
            kind,
            inside,
            order,
            bag: Bag::of(Held {
                props: Arc::new(props),
                marks,
                folded: 0,
            }),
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
        let node = node.naming();
        self.records_alone(Put::Remove {
            nodes: vec![Was::of(&node)],
            wrote: BTreeMap::new(),
            left: BTreeMap::new(),
        });
        self.writes += 1;
        self.fresh.insert(id.clone());
        self.touched.insert(id.clone());
        self.doc.put(node);
        Ok(())
    }

    /// What undoes the batch, in its order. A node it added is one with all it
    /// added inside it, and goes after whatever was done once the first of them
    /// was there.
    pub(crate) fn undoing(&mut self) -> Vec<Piece> {
        let mut pieces = std::mem::take(&mut self.pieces);
        let mut told = BTreeSet::new();
        for piece in &mut pieces {
            piece.puts.retain_mut(|put| match put {
                Put::Remove { nodes, .. } => {
                    // Those that an undo brought back are told all together.
                    let [node] = &nodes[..] else {
                        return true;
                    };
                    if node.made == self.revision {
                        let top = self.top_of(&node.id);
                        let top = top.filter(|it| told.insert(it.id.clone()));
                        *nodes = top.map_or_else(Vec::new, |it| self.added_with(it));
                    }
                    !nodes.is_empty()
                }
                Put::Value { .. } | Put::Place { .. } | Put::Restore { .. } => true,
            });
        }
        pieces.retain(|piece| !piece.puts.is_empty());
        for put in pieces.iter_mut().flat_map(|piece| &mut piece.puts) {
            self.leaves(put);
        }
        pieces
    }

    /// Writes down of what `put` is about which revision wrote what the batch
    /// leaves there: itself, or for what an undo put back the one that had.
    fn leaves(&self, put: &mut Put) {
        let wrote = |was: &Was, what: &str| {
            let node = self.doc.get(&was.id)?;
            Some(Self::wrote(node, what))
        };
        match put {
            Put::Value {
                node, what, left, ..
            } => *left = wrote(node, what),
            Put::Place { node, left, .. } => *left = wrote(node, "place"),
            Put::Restore { nodes, left } => {
                let again = nodes.iter().filter_map(|it| {
                    let id = &it.node.id;
                    Some((id.clone(), *self.again.get(id)?))
                });
                *left = again.collect();
            }
            Put::Remove { nodes, wrote, left } => {
                let back = || nodes.iter().filter(|it| self.restored.contains(&it.id));
                let went = |it: &Was| {
                    let went = self.doc.went_by(&it.id, it.made)?;
                    Some((it.id.clone(), went))
                };
                *wrote = back().filter_map(went).collect();
                let written =
                    back().filter_map(|it| Some((it.id.clone(), self.doc.get(&it.id)?.written())));
                *left = written.collect();
            }
        }
    }

    /// The outermost of those that the batch added and that the node `id`, one
    /// of them, is in or is itself. None if that is gone again.
    fn top_of(&self, id: &NodeId) -> Option<&Node> {
        let is_own = |node: &&Node| self.fresh.contains(&node.id);
        let node = self.doc.get(id).filter(is_own)?;
        let above = self.doc.above(id).take_while(is_own);
        Some(above.last().unwrap_or(node))
    }

    /// The node `top` that the batch added, with all it added inside it.
    fn added_with(&self, top: &Node) -> Vec<Was> {
        let is_own = |node: &&Node| self.fresh.contains(&node.id);
        let mut found = vec![top];
        let mut at = 0;
        while at < found.len() {
            found.extend(self.doc.within(Some(&found[at].id)).filter(is_own));
            at += 1;
        }
        found.into_iter().map(Was::of).collect()
    }

    /// Puts the node `id` inside `inside` at `order`, at `mark`.
    pub(crate) fn moves(&mut self, id: &NodeId, inside: Option<NodeId>, order: i64, mark: Mark) {
        self.writes += 1;
        let Some(node) = self.doc.get(id) else {
            return;
        };
        if !self.is_new_here(id) {
            let container = node.inside.as_ref().and_then(|it| self.doc.get(it));
            self.puts.push(Put::Place {
                node: Was::of(node),
                inside: container.map(Was::of),
                order: node.order,
                wrote: Some(Self::wrote(node, "place")),
                left: None,
            });
        }
        let made = node.made;
        let mark = Mark { made, ..mark };
        self.doc.moves(id, inside, order);
        self.doc.change(id, |node| node.placed_at(mark));
        self.signs(id);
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
        self.goes(goes, cleared);
        Ok(())
    }

    /// Takes out all that `follows` says goes, and clears what it says is
    /// cleared.
    pub(crate) fn goes(&mut self, goes: Vec<NodeId>, cleared: Vec<(NodeId, String)>) {
        for (id, what) in cleared {
            let value = self.doc.get(&id).and_then(|node| node.value(&what));
            let left = value.and_then(|value| kinds::let_go(&what, value));
            self.puts(&id, &what, left);
        }
        let snapshots: Vec<Snapshot> = goes
            .iter()
            .filter(|id| !self.fresh.contains(*id))
            .filter_map(|id| Snapshot::of(self, id))
            .collect();
        if !snapshots.is_empty() {
            let left = BTreeMap::new();
            self.records_alone(Put::Restore {
                nodes: snapshots,
                left,
            });
        }
        self.writes += goes.len();
        for id in goes.iter().rev() {
            self.doc.take(id);
            self.fresh.remove(id);
            self.results.remove(id);
        }
    }

    /// Gives the model `id` another asset, or none: each of its overrides and
    /// each hold on a part of it goes to the part of the new file that has its
    /// name, if that name is one part's alone in both, and is dropped
    /// otherwise, which is told. Either says what both files call a part, or
    /// that one of them calls none so: whatever node has it, or had it, is from
    /// what both were made from too.
    pub(crate) fn reassigns(&mut self, id: &NodeId, asset: Option<&str>) -> Step<()> {
        let node = self.doc.get(id);
        let has_parts = node.is_some_and(|node| node.props().contains_key("parts"));
        let holds = self.holds_on_parts(id);
        let old = node.and_then(|node| node.text("asset"));
        let old = old.and_then(|old| self.doc.assets.get(old));
        let new = asset.and_then(|new| self.doc.assets.get(new));
        let mut from = ScopeSet::new();
        for file in old.into_iter().chain(new) {
            from.absorb(&file.sources);
        }
        let is_same = old.map(|it| it.blob) == new.map(|it| it.blob);
        let carries = !is_same && (has_parts || !holds.is_empty());
        // Where each part that anything is said of goes.
        let mut goes_to = BTreeMap::new();
        if let (Some(old), Some(new), true) = (old, new, carries) {
            let parts = node.and_then(|node| node.props().get("parts"));
            let parts = parts.and_then(Json::as_array).into_iter().flatten();
            let said = parts.filter_map(|part| part.get("node_index")?.as_u64());
            for part in said.chain(holds.iter().map(|(.., part)| *part)) {
                goes_to.entry(part).or_insert_with(|| {
                    let to = old.carries(part, new);
                    to.map(|(to, name)| (to, name.to_owned()))
                });
            }
        }
        self.puts(id, "asset", asset.map(Json::from));
        if !carries {
            return Ok(());
        }
        let goes_to = |part: u64| goes_to.get(&part).cloned().flatten();
        let holders: BTreeSet<NodeId> = holds.iter().map(|(it, ..)| it.clone()).collect();
        for said in has_parts.then_some(id).into_iter().chain(&holders) {
            self.doc.change(said, |node| node.sources.absorb(&from));
        }
        self.carries_parts(id, &goes_to)?;
        self.carries_holds(holds, &goes_to)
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
                self.puts(id, &format!("parts.{at}"), None);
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
            self.puts(id, &format!("parts.{to}"), Some(part));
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
        holds: Vec<(NodeId, String, Json, u64)>,
        goes_to: &impl Fn(u64) -> Option<(u64, String)>,
    ) -> Step<()> {
        for (holder, what, mut value, part) in holds {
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
            self.puts(&holder, &what, Some(value));
        }
        Ok(())
    }
}
