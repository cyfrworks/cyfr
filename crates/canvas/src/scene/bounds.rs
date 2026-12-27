// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every bound of a canvas, held against the whole of it as a batch would
//! leave it. No caller raises one, and a batch that would pass one is refused
//! by its limit alone.

use std::collections::{BTreeMap, BTreeSet};

use prima::Refusal;
use prima::canvas::NodeId;
use serde_json::Value as Json;

use crate::ops::canvas::{Kind, OutlinedKind, SolidForm};
use crate::scene::doc::{Asset, Doc, Node, Weight};
use crate::scene::refusals as no;
use crate::scene::view;
use crate::scene::voxels::{self, Standing};

const MIB: u64 = 1024 * 1024;

pub(crate) const MAX_NODES: usize = 5_000;
pub(crate) const MAX_BYTES: u64 = 4 * MIB;
/// One node as it is read, with the facts of every asset it names.
pub(crate) const MAX_NODE: usize = 24 * 1024;
pub(crate) const MAX_DEPTH: usize = 8;
pub(crate) const MAX_CHILDREN: usize = 500;
const MAX_SCENES: usize = 8;
const MAX_SCENE_NODES: usize = 1_000;
const MAX_LIGHTS: usize = 8;
const MAX_BLOCKS: u64 = 262_144;
const MAX_COPIES: u64 = 10_000;
const MAX_SCENE_COPIES: u64 = 50_000;
pub(crate) const MAX_ASSETS: usize = 64;
pub(crate) const MAX_ASSET_BYTES: u64 = 200_000_000;
const MAX_SCENE_TRIANGLES: u64 = 1_500_000;
const MAX_SCENE_TEXTURES: u64 = 256 * MIB;
const MAX_SCENE_GEOMETRY: u64 = 256 * MIB;

/// What a triangle of a shape, and a copy of one or a block, take on a
/// graphics card, as the renderer counts them before it draws.
const TRIANGLE_BYTES: u64 = 96;
const COPY_BYTES: u64 = 64;
const BLOCK_SHAPE_BYTES: u64 = 1_152;

/// How many triangles a solid is drawn with, at most.
const fn triangles(form: SolidForm) -> u64 {
    match form {
        SolidForm::Cuboid => 12,
        SolidForm::Sphere => 960,
        SolidForm::Cylinder => 128,
        SolidForm::Cone => 96,
        SolidForm::Capsule => 640,
        SolidForm::Torus => 1_536,
        SolidForm::Plane => 2,
        SolidForm::Wedge => 8,
    }
}

/// What each list of fills leaves standing, by the JSON of the list: worked
/// out before anything is written, since it takes longer than a write may.
pub(crate) type Known = BTreeMap<String, Standing>;

fn fills_of(node: &Node) -> String {
    let fills = node.props().get("fills");
    fills.map_or_else(String::new, Json::to_string)
}

/// What `node` comes to. `was` is the same node before, whose shape may be
/// the same still.
pub(crate) fn weigh(node: &Node, was: Option<&Node>, known: &Known) -> Result<Weight, Refusal> {
    let (props, _) = node.bag.written();
    let inside = node.inside.as_ref().map_or(0, |it| it.as_str().len());
    let bytes = (props.len() + node.id.as_str().len() + inside) as u64;
    let own = Weight {
        bytes,
        ..Weight::default()
    };
    match node.is() {
        Some(Kind::Solid(solid)) => {
            let copies = solid
                .again
                .as_ref()
                .map_or(1, |it| it.x.saturating_mul(it.y).saturating_mul(it.z));
            if copies > MAX_COPIES {
                return Err(no::COPIES);
            }
            let each = solid.form.map_or(0, triangles);
            Ok(Weight {
                copies: if solid.again.is_some() { copies } else { 0 },
                triangles: each * copies,
                memory: each * TRIANGLE_BYTES + copies * COPY_BYTES,
                ..own
            })
        }
        Some(Kind::Voxels(shape)) => {
            let fills = fills_of(node);
            if let Some(was) = was.filter(|was| was.weight.memory > 0 && fills_of(was) == fills) {
                return Ok(Weight {
                    bytes,
                    ..was.weight
                });
            }
            let standing = known
                .get(&fills)
                .copied()
                .unwrap_or_else(|| voxels::standing(shape.fills.as_deref().unwrap_or_default()));
            if standing.blocks > MAX_BLOCKS {
                return Err(no::VOXEL_BLOCKS);
            }
            Ok(Weight {
                copies: 0,
                triangles: standing.faces * 2,
                memory: BLOCK_SHAPE_BYTES + standing.blocks * COPY_BYTES,
                ..own
            })
        }
        _ => Ok(own),
    }
}

/// Fails if a node is more than whoever reads one is ever told at once: with
/// what the home works out of it at its longest, so that nothing that changes
/// around it makes it so.
pub(crate) fn fits(doc: &Doc, node: &Node) -> Result<(), Refusal> {
    if view::longest(doc, node) > MAX_NODE {
        return Err(no::NODE);
    }
    Ok(())
}

fn within(all: bool, why: Refusal) -> Result<(), Refusal> {
    if all { Ok(()) } else { Err(why) }
}

/// Holds the whole canvas to its bounds. `brought` are assets this batch
/// brings in, whether or not a node names them yet.
pub(crate) fn hold(doc: &Doc, brought: &BTreeSet<String>) -> Result<(), Refusal> {
    within(doc.len() <= MAX_NODES, no::NODES)?;
    let bytes: u64 = doc.nodes().map(|node| node.weight.bytes).sum();
    within(bytes <= MAX_BYTES, no::BYTES)?;
    within(doc.count_within(None) <= MAX_CHILDREN, no::CHILDREN)?;
    let mut scenes: BTreeMap<&NodeId, Scene<'_>> = BTreeMap::new();
    let mut named: BTreeSet<&str> = brought.iter().map(String::as_str).collect();
    for node in doc.nodes() {
        within(
            doc.count_within(Some(&node.id)) <= MAX_CHILDREN,
            no::CHILDREN,
        )?;
        within(doc.above(&node.id).count() <= MAX_DEPTH, no::DEPTH)?;
        named.extend(node.assets.iter().map(String::as_str));
        if let Some(scene) = doc.scene_of(&node.id) {
            let scene = scenes.entry(&scene.id).or_default();
            if node.kind != OutlinedKind::Scene {
                scene.adds(doc, node);
            }
        }
    }
    within(scenes.len() <= MAX_SCENES, no::SCENES)?;
    scenes.values().try_for_each(Scene::holds)?;
    let assets = named.iter().filter_map(|it| doc.assets.get(*it));
    let size: u64 = assets.map(|it| it.size).sum();
    within(named.len() <= MAX_ASSETS, no::ASSETS)?;
    within(size <= MAX_ASSET_BYTES, no::ASSET_BYTES)
}

/// What the things of one scene come to together.
#[derive(Default)]
struct Scene<'d> {
    nodes: usize,
    lights: usize,
    copies: u64,
    triangles: u64,
    memory: u64,
    /// Each file once, however often it is shown.
    files: BTreeMap<[u8; 32], &'d Asset>,
}

impl<'d> Scene<'d> {
    fn adds(&mut self, doc: &'d Doc, node: &Node) {
        self.nodes += 1;
        self.lights += usize::from(node.kind == OutlinedKind::Light);
        self.copies += node.weight.copies;
        self.triangles += node.weight.triangles;
        self.memory += node.weight.memory;
        for asset in node.assets.iter().filter_map(|it| doc.assets.get(it)) {
            // Every use of a model is drawn.
            self.triangles += asset.model.as_ref().map_or(0, |it| it.triangles);
            self.files.insert(*asset.blob.as_bytes(), asset);
        }
    }

    fn holds(&self) -> Result<(), Refusal> {
        within(self.nodes <= MAX_SCENE_NODES, no::SCENE_NODES)?;
        within(self.lights <= MAX_LIGHTS, no::LIGHTS)?;
        within(self.copies <= MAX_SCENE_COPIES, no::SCENE_COPIES)?;
        within(self.triangles <= MAX_SCENE_TRIANGLES, no::SCENE_TRIANGLES)?;
        let textures: u64 = self.files.values().map(|it| it.texture_bytes).sum();
        within(textures <= MAX_SCENE_TEXTURES, no::SCENE_TEXTURES)?;
        let geometry = self.files.values().filter_map(|it| it.model.as_ref());
        let geometry: u64 = geometry.map(|it| it.geometry_bytes).sum();
        within(
            geometry + self.memory <= MAX_SCENE_GEOMETRY,
            no::SCENE_GEOMETRY,
        )
    }
}
