// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What undoes a batch, as it is kept. How it is put back is `back.rs`'s.

use std::collections::{BTreeMap, BTreeSet};

use prima::ScopeSet;
use prima::canvas::NodeId;
use prima::digest::Digest;
use serde::{Deserialize, Serialize};
use serde_json::Value as Json;

use crate::ops::canvas::OutlinedKind;
use crate::scene::doc::{Held, Node, Used};
use crate::scene::draft::{Draft, Since};
use crate::scene::voxels::Standing;
use crate::scene::{bounds, kinds};

/// One node, and which of those that have had its id.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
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
}

/// What a value named of the canvas, as it was then: a node, and of that the
/// very parameter or the very file whose part it is. Another of the same name
/// is not what was meant.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Grasp {
    pub(crate) node: Was,
    pub(crate) of: Option<Of>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "snake_case")]
pub(crate) enum Of {
    /// The parameter `key`, by when it was made.
    Param { key: String, made: u64 },
    /// The part at `place` of the file `blob`.
    Part { place: u64, blob: Digest },
}

/// A node that was removed, as it stood.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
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
    /// The node `id` as it stands in `draft`, with no more of what was taken
    /// out of it than a node keeps: what undoes a batch is kept as long as
    /// there is room for all of it, and goes with whatever is before it.
    pub(crate) fn of(draft: &Draft, id: &NodeId) -> Option<Self> {
        let node = draft.doc.get(id)?;
        let inside = node.inside.as_ref().and_then(|it| draft.doc.get(it));
        // Its parts are of the file it shows itself.
        let holds = kinds::each(node.props()).filter(|(what, _)| !what.starts_with("parts."));
        let holds = holds.filter_map(|(what, value)| {
            let grasp = draft.grasp(id, &what, value)?;
            Some((what, grasp))
        });
        let mut held = node.bag.held().clone();
        held.folds(bounds::MAX_REMEMBERED);
        Some(Self {
            node: Was::of(node),
            kind: node.kind,
            inside: inside.map(Was::of),
            order: node.order,
            held,
            holds: holds.collect(),
            used: node.used,
            stands: draft.standing(node),
            sources: node.sources.clone(),
        })
    }
}

/// One thing that is put back.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "snake_case")]
pub(crate) enum Put {
    /// The value a property had, or that it had none.
    Value {
        node: Was,
        what: String,
        value: Option<Json>,
        /// Since when that value's entry had been there.
        since: Option<u64>,
        /// Which revision had written that, or taken it out.
        #[serde(default)]
        wrote: Option<u64>,
        /// Which one wrote what the batch left there.
        #[serde(default)]
        left: Option<u64>,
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
        #[serde(default)]
        wrote: Option<u64>,
        #[serde(default)]
        left: Option<u64>,
    },
    /// Nodes that were removed together, each after what it was inside.
    Restore {
        nodes: Vec<Snapshot>,
        /// Which revision had removed each that it was an undo to remove, or 0
        /// for one that had not been there. The others went by the batch.
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        left: BTreeMap<NodeId, u64>,
    },
    /// Nodes that were added, with whatever is inside them.
    Remove {
        nodes: Vec<Was>,
        /// Which revision had removed each that an undo brought back.
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        wrote: BTreeMap<NodeId, u64>,
        /// What `Node::written` said of each of those. All of the others is the
        /// batch's own.
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        left: BTreeMap<NodeId, Digest>,
    },
}

/// What is put back whole or not at all. Its last is put back first.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(transparent)]
pub(crate) struct Piece {
    pub(crate) puts: Vec<Put>,
}

impl Put {
    /// Every node it is about.
    pub(crate) fn of(&self) -> Vec<NodeId> {
        match self {
            Self::Value { node, .. } | Self::Place { node, .. } => vec![node.id.clone()],
            Self::Restore { nodes, .. } => nodes.iter().map(|it| it.node.id.clone()).collect(),
            Self::Remove { nodes, .. } => nodes.iter().map(|it| it.id.clone()).collect(),
        }
    }
}

/// `pieces` as they are kept. Nobody else reads it.
pub(crate) fn written(pieces: &[Piece]) -> Result<String, serde_json::Error> {
    serde_json::to_string(pieces)
}

/// None for what is not as `written` writes it.
pub(crate) fn read(text: &str) -> Option<Vec<Piece>> {
    serde_json::from_str(text).ok()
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
            Put::Restore { nodes, .. } => {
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
