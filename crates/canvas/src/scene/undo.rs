// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What undoes a batch, as it is kept, and how it is put back: piece by
//! piece, the last first, and each piece whole or not at all.
//!
//! A piece is held against what happened since the batch it undoes. Whatever
//! was written, attached or used since stays, and everything it would take
//! with it stays too.

use std::collections::BTreeSet;

use prima::ScopeSet;
use prima::canvas::NodeId;
use serde_json::{Map, Value as Json, json};

use crate::ops::canvas::OutlinedKind;
use crate::scene::doc::{Bag, Doc, Held, Mark, Node, Used, Weight, mark_as, mark_of};
use crate::scene::draft::{Draft, News, Since, Step, Stop};
use crate::scene::kinds;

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

impl Draft {
    /// Puts back what `pieces` say, as far as nothing was done there since.
    /// What is left as it is is told in `replaced`.
    pub(crate) fn undoes(&mut self, pieces: &[Piece]) -> Result<(), prima::Refusal> {
        for piece in pieces.iter().rev() {
            let mark = self.doc.mark();
            let done = piece.puts.iter().rev().try_for_each(|put| self.undo(put));
            match done {
                Ok(()) => self.seals(),
                Err(stop) => {
                    self.doc.back_to(mark);
                    self.settles(Err(stop))?;
                }
            }
        }
        // For an undo, what stops a piece stops no other.
        self.replaced = std::mem::take(&mut self.stops);
        let doc = &self.doc;
        self.touched.retain(|id| doc.has(id));
        Ok(())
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
        let mark = Mark {
            at: self.revision,
            by: self.by,
            made: since.unwrap_or(self.revision),
        };
        if place.is_some() {
            // An entry comes back where it was among the others.
            self.writes(&mut node, what, None, mark, None);
        }
        self.writes(&mut node, what, value, mark, place);
        self.doc.put(node);
        Ok(())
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
