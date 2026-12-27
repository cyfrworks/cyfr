// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What undoes a batch, as it is kept, and how it is put back: piece by
//! piece, the last first, and each piece whole or not at all.
//!
//! A piece is held against what happened since the batch it undoes. Whatever
//! was written, attached or used since stays, and everything it would take
//! with it stays too. So does a piece that needs one that stays: the canvas
//! holds to its rules with whatever is put back, and nothing is put back that
//! only went together with what is not.

use std::collections::BTreeSet;

use prima::ScopeSet;
use prima::canvas::NodeId;
use serde_json::{Map, Value as Json, json};

use crate::ops::canvas::OutlinedKind;
use crate::scene::doc::{Bag, Doc, Held, Mark, Node, Used, Weight, mark_as, mark_of};
use crate::scene::draft::{Draft, News, Since, Step, Stop};
use crate::scene::{kinds, layout, needs};

/// One node, and which of those that have had its id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Was {
    pub(crate) id: NodeId,
    pub(crate) made: u64,
}

impl Was {
    pub(crate) fn of(node: &Node) -> Self {
        Self {
            id: node.id.clone(),
            made: node.made,
        }
    }

    fn wire(&self) -> Json {
        json!([self.id.as_str(), self.made])
    }

    fn read(value: &Json) -> Option<Self> {
        let [id, made] = value.as_array()?.as_slice() else {
            return None;
        };
        Some(Self {
            id: NodeId::parse(id.as_str()?).ok()?,
            made: made.as_u64()?,
        })
    }
}

/// A node that was removed, as it stood.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Snapshot {
    pub(crate) node: Was,
    kind: OutlinedKind,
    inside: Option<Was>,
    order: i64,
    held: Held,
    /// What it held on to, each as it was then.
    holds: Vec<Was>,
    used: Option<Used>,
    weight: Weight,
    sources: ScopeSet,
}

impl Snapshot {
    pub(crate) fn of(doc: &Doc, id: &NodeId) -> Option<Self> {
        let node = doc.get(id)?;
        let inside = node.inside.as_ref().and_then(|it| doc.get(it));
        let holds = node.holds.iter().filter_map(|it| doc.get(it));
        Some(Self {
            node: Was::of(node),
            kind: node.kind,
            inside: inside.map(Was::of),
            order: node.order,
            held: node.bag.held().clone(),
            holds: holds.map(Was::of).collect(),
            used: node.used,
            weight: node.weight,
            sources: node.sources.clone(),
        })
    }
}

/// One thing that is put back.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Put {
    /// The value a property had, or that it had none.
    Value {
        node: Was,
        what: String,
        value: Option<Json>,
        /// Since when that value's entry had been there.
        since: Option<u64>,
        /// What it held on to.
        holds: Vec<Was>,
        /// Where in its list the entry was.
        place: Option<usize>,
    },
    Place {
        node: Was,
        inside: Option<Was>,
        order: i64,
    },
    /// Nodes that were removed together, each after what it was inside.
    Restore { nodes: Vec<Snapshot> },
    /// Nodes that were added, with whatever is inside them.
    Remove { nodes: Vec<Was> },
}

/// What is put back whole or not at all. Its last is put back first.
#[derive(Debug, Clone, PartialEq, Default)]
pub(crate) struct Piece {
    pub(crate) puts: Vec<Put>,
}

impl Piece {
    /// The properties it writes, the last first.
    fn values(&self) -> impl Iterator<Item = Written<'_>> {
        self.puts.iter().rev().filter_map(|put| match put {
            Put::Value {
                node,
                what,
                value,
                since,
                place,
                ..
            } => Some(Written {
                id: &node.id,
                what,
                value: value.as_ref(),
                since: *since,
                place: *place,
            }),
            Put::Place { .. } | Put::Restore { .. } | Put::Remove { .. } => None,
        })
    }

    /// Whether it puts one of `ids` somewhere, or back.
    fn places(&self, ids: &BTreeSet<&NodeId>) -> bool {
        self.puts.iter().any(|put| match put {
            Put::Place { node, .. } => ids.contains(&node.id),
            Put::Restore { nodes } => nodes.iter().any(|it| ids.contains(&it.node.id)),
            Put::Value { .. } | Put::Remove { .. } => false,
        })
    }
}

/// One property as a piece puts it back.
struct Written<'p> {
    id: &'p NodeId,
    what: &'p str,
    value: Option<&'p Json>,
    since: Option<u64>,
    place: Option<usize>,
}

impl Draft {
    /// Puts back what `pieces` say, as far as nothing was done there since and
    /// nothing of it needs what is left. What is left as it is is told in
    /// `replaced`.
    pub(crate) fn undoes(&mut self, pieces: &[Piece]) -> Result<(), prima::Refusal> {
        let mut left: BTreeSet<usize> = BTreeSet::new();
        loop {
            let back = self.goes_back(pieces, &left)?;
            let needing = self.needing(pieces, &back);
            if needing.is_empty() {
                break;
            }
            // With these left too, another may need one of them.
            left.extend(needing);
            let mut doc = std::mem::take(&mut self.doc);
            doc.back_to(0);
            *self = Self::new(doc, self.by, self.since, std::mem::take(&mut self.sources));
        }
        // For an undo, what stops a piece stops no other.
        self.replaced = std::mem::take(&mut self.stops);
        let doc = &self.doc;
        self.touched.retain(|id| doc.has(id));
        Ok(())
    }

    /// Puts back each of `pieces` that nothing stops and that is none of
    /// `left`, and answers which those are.
    fn goes_back(
        &mut self,
        pieces: &[Piece],
        left: &BTreeSet<usize>,
    ) -> Result<BTreeSet<usize>, prima::Refusal> {
        let mut back = BTreeSet::new();
        for (nth, piece) in pieces.iter().enumerate().rev() {
            if left.contains(&nth) {
                self.leaves(piece)?;
                continue;
            }
            let mark = self.doc.mark();
            let done = piece.puts.iter().rev().try_for_each(|put| self.undo(put));
            match done {
                Ok(()) => {
                    self.seals();
                    back.insert(nth);
                }
                Err(Stop::Follows) => {
                    self.doc.back_to(mark);
                    self.leaves(piece)?;
                }
                Err(stop) => {
                    self.doc.back_to(mark);
                    self.settles(Err(stop))?;
                }
            }
        }
        Ok(back)
    }

    /// Tells that `piece` is left as it is, by whoever wrote that last.
    fn leaves(&mut self, piece: &Piece) -> Result<(), prima::Refusal> {
        for put in &piece.puts {
            let (id, what) = match put {
                Put::Value { node, what, .. } => (&node.id, what.as_str()),
                Put::Place { node, .. } => (&node.id, "place"),
                Put::Restore { nodes } => {
                    for id in nodes.iter().map(|it| &it.node.id) {
                        let gone = self.is_gone(id);
                        self.settles(Err(Stop::News(gone)))?;
                    }
                    continue;
                }
                Put::Remove { nodes } => {
                    for id in nodes.iter().map(|it| &it.id) {
                        let there = self.stands(id, "place");
                        self.settles(Err(Stop::News(there)))?;
                    }
                    continue;
                }
            };
            let stands = self.stands(id, what);
            self.settles(Err(Stop::News(stands)))?;
        }
        Ok(())
    }

    /// `what` of the node `id` as somebody wrote it last.
    fn stands(&self, id: &NodeId, what: &str) -> News {
        let node = self.doc.get(id);
        let mark = node.and_then(|node| node.mark(what)).copied();
        let (at, by) = mark.map_or((0, self.by), |it| (it.at, it.by));
        self.news(id, what, at, by)
    }

    /// Which of the pieces that went `back` only went together with one that
    /// did not: with them, what the canvas holds does not hold together.
    fn needing(&self, pieces: &[Piece], back: &BTreeSet<usize>) -> BTreeSet<usize> {
        let mut needing = BTreeSet::new();
        let back = || back.iter().rev().map(|nth| (*nth, &pieces[*nth]));
        let writes = |id: &NodeId, is_it: &dyn Fn(&str) -> bool| {
            let writes = |(nth, piece): (usize, &Piece)| {
                let mut values = piece.values();
                values
                    .any(|it| it.id == id && is_it(it.what))
                    .then_some(nth)
            };
            back().filter_map(writes).collect::<Vec<_>>()
        };
        let before = self.doc.before();
        for id in &self.touched {
            let node = self.doc.get(id);
            if node.is_none_or(|node| needs::hold(&self.doc, node).is_ok()) {
                continue;
            }
            // Each that holds with those before it goes back all the same.
            let Some(mut held) = before.get(id).copied().flatten().cloned() else {
                continue;
            };
            for (nth, piece) in back() {
                let mut tried = held.clone();
                for it in piece.values().filter(|it| it.id == id) {
                    self.has_back(&mut tried, &it);
                }
                if needs::hold(&self.doc, &tried).is_ok() {
                    held = tried;
                } else {
                    needing.insert(nth);
                }
            }
        }
        for (id, what) in self.without_parts() {
            needing.extend(writes(&id, &|it| it == what));
        }
        for id in self
            .touched
            .iter()
            .filter(|it| layout::comes_back(&self.doc, it))
        {
            needing.extend(writes(id, &|it| matches!(it, "align_to" | "from" | "to")));
        }
        for wrong in needs::misnamed(&self.doc, &self.touched) {
            needing.extend(writes(&wrong.node, &|it| it == wrong.what));
            let mut ends = vec![&wrong.node];
            if let Some(held) = &wrong.held {
                needing.extend(writes(held, &|it| {
                    it == "asset" || it.starts_with("params.")
                }));
                ends.push(held);
            }
            // Either may be somewhere else, by itself or with what it is in.
            let above = ends
                .iter()
                .flat_map(|id| self.doc.above(id))
                .map(|it| &it.id);
            let ends: BTreeSet<&NodeId> = above.chain(ends.iter().copied()).collect();
            let placed = back().filter(|(_, piece)| piece.places(&ends));
            needing.extend(placed.map(|(nth, _)| nth));
        }
        needing
    }

    /// The node that is the one `was`, or why it is not there.
    fn still(&self, was: &Was) -> Step<&Node> {
        match self.doc.get(&was.id) {
            Some(node) if node.made == was.made => Ok(node),
            Some(node) => Err(self.is_other(node, "there")),
            None => Err(Stop::News(self.is_gone(&was.id))),
        }
    }

    fn undo(&mut self, put: &Put) -> Step<()> {
        match put {
            Put::Value {
                node,
                what,
                value,
                since,
                holds,
                place,
            } => {
                let at = self.still(node)?;
                // One that somebody took out since has no mark to say so once
                // that is forgotten, and is not put back either.
                let there = at.value(what).is_some();
                let forgotten = !there && at.mark(what).is_none();
                if forgotten && since.is_none() && value.is_none() {
                    return Ok(());
                }
                self.touches(&node.id, what)?;
                self.touches_what_it_shows(&node.id, what, value.as_ref())?;
                holds.iter().try_for_each(|it| self.still(it).map(drop))?;
                if let Some(value) = value {
                    self.names(&node.id, what, value)?;
                }
                self.puts_back(&node.id, what, value.clone(), *since, *place)
            }
            Put::Place {
                node,
                inside,
                order,
            } => {
                self.still(node)?;
                self.touches(&node.id, "place")?;
                if let Some(inside) = inside {
                    self.still(inside)?;
                    let within = self.doc.below(&node.id);
                    if inside.id == node.id || within.iter().any(|it| it.id == inside.id) {
                        return Err(self.is_moved(&inside.id));
                    }
                }
                let inside = inside.as_ref().map(|it| it.id.clone());
                self.moves(&node.id, inside, *order)
            }
            Put::Restore { nodes } => self.restores(nodes),
            Put::Remove { nodes } => {
                let mut ids = Vec::new();
                for node in nodes {
                    self.still(node)?;
                    ids.push(node.id.clone());
                }
                self.removes(&ids)
            }
        }
    }

    /// Asks for what goes with the property `what` of `id` as that becomes
    /// `value`: with another file, all that is said of the parts of the one it
    /// shows, and what that was made from; with no parameter, every control
    /// that moves it.
    fn touches_what_it_shows(&mut self, id: &NodeId, what: &str, value: Option<&Json>) -> Step<()> {
        let shows = |asset: Option<&str>| Some(self.doc.assets.get(asset?)?.blob);
        let now = self.doc.get(id).and_then(|node| node.text(what));
        if what == "asset" && shows(now) != shows(value.and_then(Json::as_str)) {
            let parts = self.doc.get(id).map(|node| node.bag.held().marks.keys());
            let parts = parts.into_iter().flatten();
            let parts = parts.filter(|it| it.starts_with("parts.") || *it == "made_from");
            for part in parts.cloned().collect::<Vec<_>>() {
                self.touches(id, &part)?;
            }
            for (holder, what, ..) in self.holds_on_parts(id) {
                self.touches(&holder, &what)?;
            }
        }
        if value.is_none()
            && let Some(moves) = self.controls_of(id, what).first()
        {
            self.touches_all(moves)?;
            // It is of the batch itself, and was left.
            return Err(Stop::Follows);
        }
        Ok(())
    }

    /// That `id` is somewhere else than it was.
    fn is_moved(&self, id: &NodeId) -> Stop {
        let node = self.doc.get(id);
        let mark = node.and_then(|node| node.mark("place")).copied();
        let (at, by) = mark.map_or((0, self.by), |it| (it.at, it.by));
        Stop::News(News {
            node: id.clone(),
            what: "place".to_owned(),
            at,
            by,
        })
    }

    fn puts_back(
        &mut self,
        id: &NodeId,
        what: &str,
        value: Option<Json>,
        since: Option<u64>,
        place: Option<usize>,
    ) -> Step<()> {
        // What it was is what `puts` writes down, so an undo is undone alike.
        self.puts(id, what, value.clone())?;
        let Some(node) = self.doc.get(id) else {
            return Ok(());
        };
        let mut node = node.clone();
        let written = Written {
            id,
            what,
            value: value.as_ref(),
            since,
            place,
        };
        self.has_back(&mut node, &written);
        self.doc.put(node);
        Ok(())
    }

    /// Has `node` hold again what `written` says that it did.
    fn has_back(&self, node: &mut Node, written: &Written<'_>) {
        let Written {
            what, value, place, ..
        } = *written;
        let mark = Mark {
            at: self.revision,
            by: self.by,
            made: written.since.unwrap_or(self.revision),
        };
        if place.is_some() {
            // An entry comes back where it was among the others.
            self.writes(node, what, None, mark, None);
        }
        self.writes(node, what, value.cloned(), mark, place);
    }

    fn restores(&mut self, nodes: &[Snapshot]) -> Step<()> {
        let back: BTreeSet<&NodeId> = nodes.iter().map(|it| &it.node.id).collect();
        for snapshot in nodes {
            let id = &snapshot.node.id;
            self.touched.insert(id.clone());
            if let Some(node) = self.doc.get(id) {
                return Err(self.is_other(node, "there"));
            }
            let held = snapshot.inside.iter().chain(&snapshot.holds);
            for was in held.filter(|it| !back.contains(&it.id)) {
                self.still(was)?;
            }
        }
        for snapshot in nodes {
            let mut held = snapshot.held.clone();
            // It is there again since now, whatever it holds is as old as it
            // was.
            if let Some(place) = held.marks.get_mut("place") {
                (place.at, place.by) = (self.revision, self.by);
            }
            let mut node = Node {
                id: snapshot.node.id.clone(),
                kind: snapshot.kind,
                inside: snapshot.inside.as_ref().map(|it| it.id.clone()),
                order: snapshot.order,
                bag: Bag::of(held),
                holds: BTreeSet::new(),
                assets: BTreeSet::new(),
                placed: None,
                made: snapshot.node.made,
                changed: self.revision,
                by: self.by,
                used: snapshot.used,
                weight: snapshot.weight,
                sources: snapshot.sources.clone(),
            };
            node.changes(|_| {});
            node.sources.absorb(&self.sources);
            self.doc.put(node);
        }
        for snapshot in nodes {
            let id = &snapshot.node.id;
            for (what, value) in kinds::each(&snapshot.held.props) {
                self.names(id, &what, value)?;
            }
        }
        let nodes = nodes.iter().map(|it| it.node.clone()).collect();
        self.records_alone(Put::Remove { nodes });
        Ok(())
    }
}

// How it is kept: arrays and objects of short names, read by nobody else.

fn sources_as(sources: &ScopeSet) -> Json {
    serde_json::to_value(sources).unwrap_or(Json::Null)
}

fn sources_of(value: &Json) -> Option<ScopeSet> {
    serde_json::from_value(value.clone()).ok()
}

impl Snapshot {
    fn wire(&self) -> Json {
        let marks = self.held.marks.iter();
        let marks: Map<String, Json> = marks
            .map(|(it, mark)| (it.clone(), mark_as(mark)))
            .collect();
        let Weight {
            bytes,
            copies,
            triangles,
            memory,
        } = self.weight;
        json!({
            "node": self.node.wire(),
            "kind": kinds::word(self.kind),
            "inside": self.inside.as_ref().map(Was::wire),
            "order": self.order,
            "props": self.held.props,
            "marks": marks,
            "holds": self.holds.iter().map(Was::wire).collect::<Vec<_>>(),
            "used": self.used.map(|it| json!([it.people, it.last, it.by.to_string()])),
            "weight": [bytes, copies, triangles, memory],
            "sources": sources_as(&self.sources),
        })
    }

    fn read(value: &Json) -> Option<Self> {
        let marks = value["marks"].as_object()?.iter();
        let marks = marks.map(|(it, mark)| Some((it.clone(), mark_of(mark)?)));
        let weight = value["weight"].as_array()?.iter().map(Json::as_u64);
        let weight: Vec<u64> = weight.collect::<Option<_>>()?;
        let [bytes, copies, triangles, memory] = weight[..] else {
            return None;
        };
        let used = unless_null(&value["used"], |used| {
            let [people, last, by] = used.as_array()?.as_slice() else {
                return None;
            };
            Some(Used {
                people: people.as_u64()?,
                last: last.as_u64()?,
                by: by.as_str()?.parse().ok()?,
            })
        })?;
        Some(Self {
            node: Was::read(&value["node"])?,
            kind: kinds::of_word(value["kind"].as_str()?)?,
            inside: unless_null(&value["inside"], Was::read)?,
            order: value["order"].as_i64()?,
            held: Held {
                props: value["props"].as_object()?.clone(),
                marks: marks.collect::<Option<_>>()?,
            },
            holds: list(&value["holds"], Was::read)?,
            used,
            weight: Weight {
                bytes,
                copies,
                triangles,
                memory,
            },
            sources: sources_of(&value["sources"])?,
        })
    }
}

/// None for what does not read, and none inside for what is not there.
fn unless_null<T>(value: &Json, read: impl FnOnce(&Json) -> Option<T>) -> Option<Option<T>> {
    if value.is_null() {
        Some(None)
    } else {
        read(value).map(Some)
    }
}

fn list<T>(value: &Json, read: impl Fn(&Json) -> Option<T>) -> Option<Vec<T>> {
    value.as_array()?.iter().map(read).collect()
}

impl Put {
    fn wire(&self) -> Json {
        let all = |of: &[Was]| of.iter().map(Was::wire).collect::<Vec<_>>();
        match self {
            Self::Value {
                node,
                what,
                value,
                since,
                holds,
                place,
            } => json!({ "value": {
                "node": node.wire(), "what": what, "value": value, "since": since,
                "holds": all(holds), "place": place,
            } }),
            Self::Place {
                node,
                inside,
                order,
            } => json!({ "place": {
                "node": node.wire(), "inside": inside.as_ref().map(Was::wire), "order": order,
            } }),
            Self::Restore { nodes } => {
                json!({ "restore": nodes.iter().map(Snapshot::wire).collect::<Vec<_>>() })
            }
            Self::Remove { nodes } => json!({ "remove": all(nodes) }),
        }
    }

    fn read(value: &Json) -> Option<Self> {
        let (case, held) = value.as_object()?.iter().next()?;
        match case.as_str() {
            "value" => Some(Self::Value {
                node: Was::read(&held["node"])?,
                what: held["what"].as_str()?.to_owned(),
                value: unless_null(&held["value"], |it| Some(it.clone()))?,
                since: unless_null(&held["since"], Json::as_u64)?,
                holds: list(&held["holds"], Was::read)?,
                place: unless_null(&held["place"], |it| usize::try_from(it.as_u64()?).ok())?,
            }),
            "place" => Some(Self::Place {
                node: Was::read(&held["node"])?,
                inside: unless_null(&held["inside"], Was::read)?,
                order: held["order"].as_i64()?,
            }),
            "restore" => Some(Self::Restore {
                nodes: list(held, Snapshot::read)?,
            }),
            "remove" => Some(Self::Remove {
                nodes: list(held, Was::read)?,
            }),
            _ => None,
        }
    }
}

/// `pieces` as they are kept.
pub(crate) fn written(pieces: &[Piece]) -> String {
    let piece = |piece: &Piece| Json::Array(piece.puts.iter().map(Put::wire).collect());
    Json::Array(pieces.iter().map(piece).collect()).to_string()
}

/// None for what is not as `written` writes it.
pub(crate) fn read(text: &str) -> Option<Vec<Piece>> {
    let pieces: Json = serde_json::from_str(text).ok()?;
    list(&pieces, |piece| {
        Some(Piece {
            puts: list(piece, Put::read)?,
        })
    })
}

/// Every asset that putting `pieces` back would name.
pub(crate) fn assets(pieces: &[Piece]) -> BTreeSet<String> {
    let mut named = BTreeSet::new();
    let mut adds = |what: &str, value: &Json| {
        let assets = kinds::assets(what, value).into_iter();
        named.extend(assets.map(str::to_owned));
    };
    for put in pieces.iter().flat_map(|piece| &piece.puts) {
        match put {
            Put::Value {
                what,
                value: Some(value),
                ..
            } => adds(what, value),
            Put::Restore { nodes } => {
                for snapshot in nodes {
                    kinds::each(&snapshot.held.props).for_each(|(what, value)| adds(&what, value));
                }
            }
            Put::Value { value: None, .. } | Put::Place { .. } | Put::Remove { .. } => {}
        }
    }
    named
}

/// What an undo of the revision `undone` is held against.
pub(crate) const fn since(undone: u64) -> Since {
    Since::Undone(undone)
}
