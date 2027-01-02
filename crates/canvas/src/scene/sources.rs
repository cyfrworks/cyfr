// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an answer was worked out from. Whoever is told of a node has read
//! every write it ever took, and every write of whatever its place, its size
//! or its look follows from.

use std::collections::BTreeSet;

use prima::ScopeSet;
use prima::canvas::NodeId;

use crate::ops::canvas::{LayoutFlow, OutlinedKind};
use crate::scene::doc::{Doc, Node};

/// Every scope that what is told of `told` draws on.
pub(crate) fn of<'a>(doc: &Doc, told: impl IntoIterator<Item = &'a NodeId>) -> ScopeSet {
    let mut asked = Asked {
        doc,
        nodes: BTreeSet::new(),
        placed: BTreeSet::new(),
        gone_into: BTreeSet::new(),
    };
    for id in told {
        if let Some(node) = doc.get(id) {
            asked.tells(node);
        }
    }
    let mut sources = ScopeSet::new();
    for node in asked.nodes.iter().filter_map(|id| doc.get(id)) {
        sources.absorb(&alone(doc, node));
    }
    sources
}

/// Every scope that anything on the canvas draws on.
pub(crate) fn all(doc: &Doc) -> ScopeSet {
    let mut sources = ScopeSet::new();
    let assets = doc.assets.values().map(|it| &it.sources);
    for from in doc.nodes().map(|it| &it.sources).chain(assets) {
        sources.absorb(from);
    }
    sources
}

/// What `node` draws on by itself, as it stands or as it stood: every write
/// it took, and every asset it shows.
pub(crate) fn alone(doc: &Doc, node: &Node) -> ScopeSet {
    let mut sources = node.sources.clone();
    for asset in node.assets.iter().filter_map(|it| doc.assets.get(it)) {
        sources.absorb(&asset.sources);
    }
    sources
}

struct Asked<'d> {
    doc: &'d Doc,
    nodes: BTreeSet<NodeId>,
    /// Those whose place was followed already, and those of which everything
    /// inside was added.
    placed: BTreeSet<NodeId>,
    gone_into: BTreeSet<NodeId>,
}

impl<'d> Asked<'d> {
    fn adds(&mut self, node: &Node) {
        self.nodes.insert(node.id.clone());
    }

    /// The same for everything inside `node`.
    fn adds_below(&mut self, node: &'d Node) {
        let mut next = vec![node];
        while let Some(node) = next.pop() {
            if self.gone_into.insert(node.id.clone()) {
                next.extend(self.doc.within(Some(&node.id)));
                self.adds(node);
            }
        }
    }

    /// Whatever `node` as it is told follows from.
    fn tells(&mut self, node: &'d Node) {
        self.places(node);
        for held in &node.holds {
            let Some(held) = self.doc.get(held) else {
                continue;
            };
            self.adds(held);
            match node.kind {
                // Where its ends are is where it is.
                OutlinedKind::Connector => self.places(held),
                // How long it is follows from every pose above its ends.
                OutlinedKind::Measure => {
                    let above: Vec<_> = self.doc.above(&held.id).collect();
                    above.into_iter().for_each(|it| self.adds(it));
                }
                _ => {}
            }
        }
    }

    /// Whatever the rectangle of `node` follows from: what is inside it, its
    /// containers, everything laid out beside it or beside one of them, and
    /// what any of these is aligned to.
    fn places(&mut self, node: &'d Node) {
        let mut next = vec![node];
        while let Some(node) = next.pop() {
            if !self.placed.insert(node.id.clone()) {
                continue;
            }
            if node.kind == OutlinedKind::Connector {
                next.extend(node.holds.iter().filter_map(|it| self.doc.get(it)));
            }
            self.adds_below(node);
            let align = node.value("align_to").and_then(|it| it.get("node"));
            let align = align.and_then(|it| NodeId::parse(it.as_str()?).ok());
            next.extend(align.and_then(|it| self.doc.get(&it)));
            let Some(container) = node.inside.as_ref().and_then(|it| self.doc.get(it)) else {
                continue;
            };
            if flows(container) {
                self.adds_below(container);
            }
            next.push(container);
        }
    }
}

/// Whether what is inside `node` is where the others leave it room.
fn flows(node: &Node) -> bool {
    let flow = node.value("layout").and_then(|it| it.get("flow"));
    flow.is_some_and(|flow| *flow != serde_json::json!(LayoutFlow::Free))
}
