// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules, over a canvas that is drawn on batch by batch.

mod acts;
mod batches;
mod bounds;
mod consequences;
mod disclosure;
mod layout;
mod pointing;
mod properties;
mod speed;
mod undo;
mod vectors;

use std::collections::BTreeMap;

use prima::canvas::{NodeId, Pointing};
use prima::digest::Digest;
use prima::{AthanorId, PersonId, ScopeId, ScopeSet};
use serde_json::{Value as Json, json};

use crate::inspect::Model;
use crate::ops::canvas::{Media, ModelFacts, NodeView, Part, Vector};
use crate::scene::batch::{self, Done, Kept, Outcome, Writing};
use crate::scene::check::{self, Checked};
use crate::scene::doc::{Asset, Bag, By, Called, Doc, Gone, Places};
use crate::scene::draft::News;
use crate::scene::undo::Piece;
use crate::scene::{pointing as pointed, view};

const THREAD: &str = "thr_01a09fee-045b-770b-b745-a62792bb8798";

pub(super) fn person(nth: u8) -> PersonId {
    PersonId::mint(1, [nth; 10])
}

pub(super) fn scope(nth: u8) -> ScopeId {
    ScopeId::Athanor(AthanorId::mint(1, [nth; 10]))
}

pub(super) fn id(text: &str) -> NodeId {
    NodeId::parse(text).unwrap()
}

/// A canvas, and what is kept of how it came to be.
#[derive(Clone, Default)]
pub(super) struct Board {
    pub(super) doc: Doc,
    pub(super) kept: BTreeMap<u64, (By, Vec<Piece>)>,
    /// The files a batch may bring in, by their paths.
    pub(super) files: BTreeMap<String, Asset>,
    pub(super) sources: ScopeSet,
    /// What the file of each model of the canvas calls things, which a home
    /// keeps beside it.
    pub(super) names: BTreeMap<String, String>,
}

/// What a batch came to, for a test to look at.
#[derive(Debug)]
pub(super) enum Came {
    Applied(Vec<News>),
    Changed(Vec<News>),
    Refused(String),
}

impl Came {
    pub(super) fn applied(self) -> Vec<(String, String)> {
        match self {
            Self::Applied(replaced) => named(&replaced),
            other => panic!("{other:?}"),
        }
    }

    pub(super) fn changed(self) -> Vec<(String, String)> {
        match self {
            Self::Changed(newer) => named(&newer),
            other => panic!("{other:?}"),
        }
    }

    /// What is told, whether or not anything was done.
    pub(super) fn changed_or_applied(self) -> Vec<(String, String)> {
        match self {
            Self::Changed(news) | Self::Applied(news) => named(&news),
            other => panic!("{other:?}"),
        }
    }

    pub(super) fn refused(self) -> String {
        match self {
            Self::Refused(why) => why,
            other => panic!("{other:?}"),
        }
    }
}

fn named(news: &[News]) -> Vec<(String, String)> {
    let named = news.iter().map(|it| (it.node.to_string(), it.what.clone()));
    named.collect()
}

/// What `named` answers, written short.
pub(super) fn told(all: &[(&str, &str)]) -> Vec<(String, String)> {
    let all = all.iter();
    all.map(|(node, what)| ((*node).to_owned(), (*what).to_owned()))
        .collect()
}

pub(super) fn checked(base: u64, ops: &Json) -> Result<Checked, prima::Refusal> {
    let args = json!({ "thread": THREAD, "base": base, "ops": ops });
    let args = prima::op::read(&args.to_string()).expect("a call that reads");
    check::check(&args).map(check::Stated::works_out)
}

impl Board {
    pub(super) fn revision(&self) -> u64 {
        self.doc.revision
    }

    /// Does `ops` as `by`, who had read `base`, without keeping anything.
    pub(super) fn tries(&self, by: By, base: u64, ops: &Json) -> Result<Outcome, prima::Refusal> {
        let batch = checked(base, ops)?;
        let brought = batch.brings().map(|bring| Asset {
            id: bring.asset.clone(),
            ..self.files[&bring.file].clone()
        });
        let undone = ops[0].get("undo").and_then(Json::as_u64);
        let kept = undone.map_or(Kept::Unasked, |at| {
            self.kept
                .get(&at)
                .map_or(Kept::Gone, |(by, pieces)| Kept::There {
                    by: *by,
                    pieces: pieces.clone(),
                })
        });
        let writing = Writing {
            by,
            sources: self.sources.clone(),
        };
        let mut doc = self.doc.clone();
        self.reads_names(&mut doc, batch::asks_names(&self.doc, &batch, &kept));
        let brought: Vec<Asset> = brought.collect();
        // It goes by nothing that went but what it said it would.
        let asked = batch::asks_gone(&self.doc, &batch, &kept);
        let mut read = doc.clone();
        read.gone.retain(|id, _| asked.contains(id));
        read.went.retain(|(id, _), _| asked.contains(id));
        let whole = batch::apply(doc, &batch, writing.clone(), brought.clone(), kept.clone());
        let came = batch::apply(read, &batch, writing, brought, kept);
        let told = |came: &Result<Outcome, _>| match came {
            Ok(Outcome::Done(done)) => Ok((done.replaced.clone(), done.pieces.clone())),
            Ok(Outcome::Changed { newer, .. }) => Ok((newer.clone(), Vec::new())),
            Err(why) => Err(format!("{why:?}")),
        };
        assert_eq!(told(&came), told(&whole), "{ops}");
        let came = whole?;
        // It asked for no name that it did not say it would.
        let after = match &came {
            Outcome::Done(done) => &done.doc,
            Outcome::Changed { doc, .. } => doc,
        };
        assert!(!after.is_corrupt(), "{ops}");
        Ok(came)
    }

    fn reads_names(&self, doc: &mut Doc, asked: impl IntoIterator<Item = String>) {
        for id in asked {
            if let Some((asset, names)) = doc.assets.get_mut(&id).zip(self.names.get(&id)) {
                asset.called = Called::stored(names.clone());
            }
        }
    }

    /// The canvas as it is read for `pointing`.
    pub(super) fn read_for(&self, pointing: &Pointing) -> Doc {
        let mut doc = self.doc.clone();
        self.reads_names(&mut doc, pointed::asks_names(&self.doc, pointing));
        doc
    }

    pub(super) fn does(&mut self, by: By, base: u64, ops: Json) -> Came {
        match self.tries(by, base, &ops) {
            Err(why) => Came::Refused(why.reason.as_str().to_owned()),
            Ok(Outcome::Changed { newer, .. }) => Came::Changed(newer),
            Ok(Outcome::Done(done)) => {
                let replaced = done.replaced.clone();
                self.keeps(*done);
                Came::Applied(replaced)
            }
        }
    }

    /// Commits what a batch leaves, as the home's rows would have it.
    pub(super) fn keeps(&mut self, done: Done) {
        // What is kept of undoing is read back as it was written.
        let pieces = crate::scene::undo::written(&done.pieces).unwrap();
        let pieces = crate::scene::undo::read(&pieces).expect("what was written");
        assert_eq!(pieces, done.pieces);
        self.kept.insert(done.revision, (done.by, pieces));
        let nodes: Vec<_> = done.doc.nodes().cloned().collect();
        for asset in done.doc.assets.values() {
            let names = || serde_json::to_string(asset.names()).unwrap();
            self.names.entry(asset.id.clone()).or_insert_with(names);
        }
        let assets = done.doc.assets.values().cloned().map(|asset| Asset {
            called: Called::default(),
            ..asset
        });
        let mut doc = Doc::new(done.revision, nodes, assets);
        done.keeps_gone(&mut doc);
        self.doc = doc;
        assert!(!self.doc.is_corrupt());
    }

    /// The canvas as its rows are read, of which nobody asked for any
    /// property yet, each node with the properties that `keeps` has of it.
    pub(super) fn stored(&mut self, keeps: impl Fn(&NodeId, String) -> String) {
        let nodes = self.doc.nodes().cloned().map(|mut node| {
            let (props, marks, folded) = node.bag.written().unwrap();
            node.bag = Bag::stored(keeps(&node.id, props), marks, folded);
            node
        });
        let nodes: Vec<_> = nodes.collect();
        let assets: Vec<_> = self.doc.assets.values().cloned().collect();
        let gone = std::mem::take(&mut self.doc.gone);
        let went = std::mem::take(&mut self.doc.went);
        self.doc = Doc::new(self.revision(), nodes, assets);
        (self.doc.gone, self.doc.went) = (gone, went);
    }

    /// A person's own hand, on the canvas as it is now.
    pub(super) fn hand(&mut self, ops: Json) -> Came {
        self.does(By::hand(person(1)), self.revision(), ops)
    }

    pub(super) fn aqua(&mut self, base: u64, ops: Json) -> Came {
        self.does(By::aqua(person(1)), base, ops)
    }

    pub(super) fn view(&self, node: &str) -> NodeView {
        view::view(&self.doc, self.doc.get(&id(node)).unwrap()).unwrap()
    }

    pub(super) fn has(&self, node: &str) -> bool {
        self.doc.has(&id(node))
    }

    /// `[x, y, w, h]` of `node`.
    pub(super) fn rect(&self, node: &str) -> [i64; 4] {
        let placed = self.doc.get(&id(node)).unwrap().placed.clone().unwrap();
        [placed.x, placed.y, placed.w as i64, placed.h as i64]
    }

    /// The whole of the document as every reader is told it, without when
    /// anything of it was.
    pub(super) fn timeless(&self) -> Json {
        let nodes = self.doc.nodes().map(|node| {
            let mut told = serde_json::to_value(view::view(&self.doc, node).unwrap()).unwrap();
            for when in ["changed", "by"] {
                told.as_object_mut().unwrap().remove(when);
            }
            told
        });
        nodes.collect()
    }

    /// Lets the batches bring in a model of these parts from `path`, which has
    /// one movement.
    pub(super) fn has_model(&mut self, path: &str, parts: &[(u64, Option<&str>)]) {
        self.has_moving(path, parts, &["walk"]);
    }

    /// The same for a model of the movements `plays`.
    pub(super) fn has_moving(&mut self, path: &str, parts: &[(u64, Option<&str>)], plays: &[&str]) {
        let corner = |at| Vector {
            x: at,
            y: at,
            z: at,
        };
        let model = ModelFacts {
            geometry_bytes: 1_000,
            high: corner(1_000_000),
            joints: 0,
            low: corner(0),
            max_texture_edge: 0,
            morphs: 0,
            nodes: parts.len() as u64,
            parts: parts.len() as u64,
            plays: plays.len() as u64,
            surfaces: true,
            drawn: 24,
            vertices: 24,
        };
        let parts = parts.iter().map(|(node_index, name)| Part {
            node_index: *node_index,
            part_name: name.map(str::to_owned),
        });
        let asset = Asset {
            id: String::new(),
            blob: Digest::of(path.as_bytes()),
            media: Media::Glb,
            size: 1_000,
            texture_bytes: 0,
            edges: None,
            model: None,
            parts: Places::default(),
            called: Called::default(),
            sources: ScopeSet::new(),
        };
        let asset = asset.inspected(Model {
            facts: model,
            parts: parts.collect(),
            plays: plays.iter().map(|it| (*it).to_owned()).collect(),
        });
        self.files.insert(path.to_owned(), asset);
    }

    pub(super) fn has_picture(&mut self, path: &str, width: u64, height: u64) {
        let asset = Asset {
            id: String::new(),
            blob: Digest::of(path.as_bytes()),
            media: Media::Png,
            size: 1_000,
            texture_bytes: (width * height * 16).div_ceil(3),
            edges: Some((width, height)),
            model: None,
            parts: Places::default(),
            called: Called::default(),
            sources: ScopeSet::new(),
        };
        self.files.insert(path.to_owned(), asset);
    }
}

pub(super) fn note(node: &str) -> Json {
    json!({ "add": { "node": node, "is": { "note": { "text": node } } } })
}

pub(super) fn inside(container: &str, mut op: Json) -> Json {
    op["add"]["at"] = json!({ "inside": container });
    op
}

pub(super) fn cube(node: &str, scene: &str) -> Json {
    inside(
        scene,
        json!({ "add": { "node": node, "is": { "solid": {
            "form": "cuboid", "size": { "x": 1_000, "y": 1_000, "z": 1_000 } } } } }),
    )
}

pub(super) fn scene(node: &str) -> Json {
    json!({ "add": { "node": node, "is": { "scene": {} } } })
}

pub(super) fn connector(node: &str, from: &str, to: &str) -> Json {
    json!({ "add": { "node": node, "is": { "connector": {
        "from": { "node": from }, "to": { "node": to } } } } })
}

pub(super) fn text(node: &str, text: &str) -> Json {
    json!({ "set": { "node": node, "to": { "note": { "text": text } } } })
}
