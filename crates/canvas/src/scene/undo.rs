// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What undoes a batch, as it is kept. How it is put back is `back.rs`'s.

use std::collections::BTreeSet;

use prima::ScopeSet;
use prima::canvas::NodeId;
use prima::digest::Digest;
use serde_json::{Map, Value as Json, json};

use crate::ops::canvas::OutlinedKind;
use crate::scene::doc::{Held, Node, Used, mark_as, mark_of};
use crate::scene::draft::{Draft, Since};
use crate::scene::kinds;
use crate::scene::voxels::Standing;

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

/// What a value named of the canvas, as it was then: a node, and of that the
/// very parameter or the very file whose part it is. Another of the same name
/// is not what was meant.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Grasp {
    pub(crate) node: Was,
    pub(crate) of: Option<Of>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Of {
    /// The parameter `key`, by when it was made.
    Param { key: String, made: u64 },
    /// The part at `place` of the file `blob`.
    Part { place: u64, blob: Digest },
}

impl Grasp {
    fn wire(&self) -> Json {
        let of = self.of.as_ref().map(|of| match of {
            Of::Param { key, made } => json!({ "param": [key, made] }),
            Of::Part { place, blob } => json!({ "part": [place, blob.to_string()] }),
        });
        json!([self.node.wire(), of])
    }

    fn read(value: &Json) -> Option<Self> {
        let [node, of] = value.as_array()?.as_slice() else {
            return None;
        };
        let of = unless_null(of, |of| {
            let (case, held) = of.as_object()?.iter().next()?;
            let [first, second] = held.as_array()?.as_slice() else {
                return None;
            };
            match case.as_str() {
                "param" => Some(Of::Param {
                    key: first.as_str()?.to_owned(),
                    made: second.as_u64()?,
                }),
                "part" => Some(Of::Part {
                    place: first.as_u64()?,
                    blob: Digest::parse(second.as_str()?).ok()?,
                }),
                _ => None,
            }
        })?;
        let node = Was::read(node)?;
        Some(Self { node, of })
    }
}

/// A node that was removed, as it stood.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Snapshot {
    pub(crate) node: Was,
    pub(crate) kind: OutlinedKind,
    pub(crate) inside: Option<Was>,
    pub(crate) order: i64,
    pub(crate) held: Held,
    /// What each value of it named, by the property that is.
    pub(crate) holds: Vec<(String, Grasp)>,
    pub(crate) used: Option<Used>,
    /// What its shape left standing, where it has one of blocks.
    pub(crate) stands: Option<Standing>,
    pub(crate) sources: ScopeSet,
}

impl Snapshot {
    /// The node `id` as it stands in `draft`.
    pub(crate) fn of(draft: &Draft, id: &NodeId) -> Option<Self> {
        let node = draft.doc.get(id)?;
        let inside = node.inside.as_ref().and_then(|it| draft.doc.get(it));
        // Its parts are of the file it shows itself.
        let holds = kinds::each(node.props()).filter(|(what, _)| !what.starts_with("parts."));
        let holds = holds.filter_map(|(what, value)| {
            let grasp = draft.grasp(id, &what, value)?;
            Some((what, grasp))
        });
        Some(Self {
            node: Was::of(node),
            kind: node.kind,
            inside: inside.map(Was::of),
            order: node.order,
            held: node.bag.held().clone(),
            holds: holds.collect(),
            used: node.used,
            stands: draft.standing(node),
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
        /// What it named.
        holds: Vec<Grasp>,
        /// Where in its list the entry was.
        place: Option<usize>,
        /// What it left standing, where it is what a shape is filled with.
        stands: Option<Standing>,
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
        let holds = self.holds.iter();
        let holds = holds.map(|(what, grasp)| json!([what, grasp.wire()]));
        json!({
            "node": self.node.wire(),
            "kind": kinds::word(self.kind),
            "inside": self.inside.as_ref().map(Was::wire),
            "order": self.order,
            "props": self.held.props,
            "marks": marks,
            "holds": holds.collect::<Vec<_>>(),
            "used": self.used.map(|it| json!([it.people, it.last, it.by.to_string()])),
            "stands": self.stands.map(stands_as),
            "sources": sources_as(&self.sources),
        })
    }

    fn read(value: &Json) -> Option<Self> {
        let marks = value["marks"].as_object()?.iter();
        let marks = marks.map(|(it, mark)| Some((it.clone(), mark_of(mark)?)));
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
            holds: list(&value["holds"], |it| {
                let [what, grasp] = it.as_array()?.as_slice() else {
                    return None;
                };
                Some((what.as_str()?.to_owned(), Grasp::read(grasp)?))
            })?,
            used,
            stands: unless_null(&value["stands"], stands_of)?,
            sources: sources_of(&value["sources"])?,
        })
    }
}

fn stands_as(standing: Standing) -> Json {
    json!([standing.blocks, standing.faces])
}

fn stands_of(value: &Json) -> Option<Standing> {
    let [blocks, faces] = value.as_array()?.as_slice() else {
        return None;
    };
    Some(Standing {
        blocks: blocks.as_u64()?,
        faces: faces.as_u64()?,
    })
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
    /// Every node it is about.
    pub(crate) fn of(&self) -> Vec<NodeId> {
        match self {
            Self::Value { node, .. } | Self::Place { node, .. } => vec![node.id.clone()],
            Self::Restore { nodes } => nodes.iter().map(|it| it.node.id.clone()).collect(),
            Self::Remove { nodes } => nodes.iter().map(|it| it.id.clone()).collect(),
        }
    }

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
                stands,
            } => json!({ "value": {
                "node": node.wire(), "what": what, "value": value, "since": since,
                "holds": holds.iter().map(Grasp::wire).collect::<Vec<_>>(), "place": place,
                "stands": stands.map(stands_as),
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
                holds: list(&held["holds"], Grasp::read)?,
                place: unless_null(&held["place"], |it| usize::try_from(it.as_u64()?).ok())?,
                stands: unless_null(&held["stands"], stands_of)?,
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
