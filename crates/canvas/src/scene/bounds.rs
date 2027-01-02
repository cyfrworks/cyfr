// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every bound of a canvas, held against the whole of it as a batch would
//! leave it. No caller raises one, and a batch that would pass one is refused
//! by its limit alone.

use std::collections::{BTreeMap, BTreeSet};

use prima::Refusal;
use prima::canvas::NodeId;

use crate::ops::canvas::{Kind, OutlinedKind, SolidForm};
use crate::scene::doc::{Asset, Doc, Node, Weight};
use crate::scene::kinds;
use crate::scene::refusals as no;
use crate::scene::view;
use crate::scene::voxels::{self, Standing};

const MIB: u64 = 1024 * 1024;

pub(crate) const MAX_NODES: usize = 5_000;
/// How much one batch changes: each node it adds, moves or removes, and each
/// property and each entry of a list that it writes or takes out, with all
/// that follows from that. Whoever else writes in the home waits for it.
pub(crate) const MAX_WRITES: usize = 20_000;
pub(crate) const MAX_BYTES: u64 = 4 * MIB;
/// One node as it is read, with the facts of every asset it names.
pub(crate) const MAX_NODE: usize = 24 * 1024;
/// How long the marks are, as they are stored, that one node keeps of what was
/// taken out of it: a twelfth of its room, beside which they are kept. They are
/// told to nobody, and count toward nothing that is refused.
pub(crate) const MAX_REMEMBERED: usize = MAX_NODE / 12;
pub(crate) const MAX_DEPTH: usize = 8;
pub(crate) const MAX_CHILDREN: usize = 500;
const MAX_SCENES: usize = 8;
const MAX_SCENE_NODES: usize = 1_000;
const MAX_LIGHTS: usize = 8;
const MAX_BLOCKS: u64 = 262_144;
/// How many rows of blocks all the fills of one batch go over, with those
/// there are at the end: as many as one shape of 300 fills ever does.
pub(crate) const MAX_FILL_ROWS: u64 = 20_000_000;
const MAX_COPIES: u64 = 10_000;
const MAX_SCENE_COPIES: u64 = 50_000;
pub(crate) const MAX_ASSETS: usize = 64;
pub(crate) const MAX_ASSET_BYTES: u64 = 200_000_000;
const MAX_SCENE_DRAWN: u64 = 3_000_000;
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

impl Weight {
    /// What the shape of a node weighs that leaves `standing`, and is `bytes`
    /// long.
    pub(crate) fn of(standing: Standing, bytes: u64) -> Self {
        Self {
            bytes,
            copies: 0,
            triangles: standing.faces * 2,
            memory: BLOCK_SHAPE_BYTES + standing.blocks * COPY_BYTES,
        }
    }
}

/// What the shape of `node` leaves standing, by what it weighed when that was
/// last worked out.
pub(crate) fn standing(node: &Node) -> Option<Standing> {
    let is_weighed = node.kind == OutlinedKind::Voxels && node.weight.memory > 0;
    is_weighed.then(|| Standing {
        blocks: node.weight.memory.saturating_sub(BLOCK_SHAPE_BYTES) / COPY_BYTES,
        faces: node.weight.triangles / 2,
    })
}

/// What `node` comes to. `was` is the same node before, whose shape may be
/// the same still, and `known` is what somebody worked out of it before.
pub(crate) fn weigh(
    node: &Node,
    was: Option<&Node>,
    known: impl Fn(&Node) -> Option<Standing>,
) -> Result<Weight, Refusal> {
    let inside = node.inside.as_ref().map_or(0, |it| it.as_str().len());
    let bytes = (view::bytes(node.props()) + node.id.as_str().len() + inside) as u64;
    let own = Weight {
        bytes,
        ..Weight::default()
    };
    if node.kind == OutlinedKind::Voxels {
        return blocks(node, was, known).map(|standing| Weight::of(standing, bytes));
    }
    // Nothing else has a shape of its own.
    let solid = Some(node).filter(|it| it.kind == OutlinedKind::Solid);
    match solid.and_then(Node::is) {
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
        _ => Ok(own),
    }
}

/// What the fills of `node` leave standing: as it was where they are the same,
/// or as somebody worked out before.
fn blocks(
    node: &Node,
    was: Option<&Node>,
    known: impl Fn(&Node) -> Option<Standing>,
) -> Result<Standing, Refusal> {
    let fills = node.props().get("fills");
    if fills.is_none() {
        return Ok(Standing::default());
    }
    let is_same = |was: &&Node| was.props().get("fills") == fills;
    let before = was.filter(is_same).and_then(standing);
    let works_out = || match node.is() {
        Some(Kind::Voxels(shape)) => voxels::standing(shape.fills.as_deref().unwrap_or_default()),
        _ => Standing::default(),
    };
    let standing = before.or_else(|| known(node)).unwrap_or_else(works_out);
    within(standing.blocks <= MAX_BLOCKS, no::VOXEL_BLOCKS)?;
    Ok(standing)
}

/// How much longer a node is ever told than what is stored of it, without the
/// assets it names: who wrote it last, where it is, and what the home works
/// out of it.
pub(crate) const TOLD_BESIDE: usize = 2 * 1024;

/// Fails if a node is more than whoever reads one is ever told at once: with
/// what the home works out of it at its longest, so that nothing that changes
/// around it makes it so.
pub(crate) fn fits(doc: &Doc, node: &Node) -> Result<(), Refusal> {
    // Most are far from it, and need no telling.
    if node.assets.is_empty() && node.weight.bytes as usize + TOLD_BESIDE <= MAX_NODE {
        return Ok(());
    }
    if view::longest(doc, node) > MAX_NODE {
        return Err(no::NODE);
    }
    Ok(())
}

fn within(all: bool, why: Refusal) -> Result<(), Refusal> {
    if all { Ok(()) } else { Err(why) }
}

/// Holds the whole canvas to its bounds, and each scene to its own where one of
/// `touched` is in it. Any other holds what it held before the batch, and so
/// does one that something was only taken out of. `brought` are assets this
/// batch brings in, whether or not a node names them yet.
pub(crate) fn hold(
    doc: &Doc,
    brought: &BTreeSet<String>,
    touched: &BTreeSet<NodeId>,
) -> Result<(), Refusal> {
    within(doc.len() <= MAX_NODES, no::NODES)?;
    let bytes: u64 = doc.nodes().map(|node| node.weight.bytes).sum();
    within(bytes <= MAX_BYTES, no::BYTES)?;
    within(doc.count_within(None) <= MAX_CHILDREN, no::CHILDREN)?;
    let around = |id: &NodeId| doc.above(id).find(|it| it.kind == OutlinedKind::Scene);
    let asked = touched.iter().filter_map(around);
    let mut asked: BTreeMap<&NodeId, Scene<'_>> =
        asked.map(|it| (&it.id, Scene::default())).collect();
    let mut scenes = 0;
    let mut named: BTreeSet<&str> = brought.iter().map(String::as_str).collect();
    for node in doc.nodes() {
        within(
            doc.count_within(Some(&node.id)) <= MAX_CHILDREN,
            no::CHILDREN,
        )?;
        within(doc.above(&node.id).count() <= MAX_DEPTH, no::DEPTH)?;
        named.extend(node.assets.iter().map(String::as_str));
        scenes += usize::from(node.kind == OutlinedKind::Scene);
        if asked.is_empty() {
            continue;
        }
        if let Some(scene) = around(&node.id).and_then(|it| asked.get_mut(&it.id)) {
            scene.adds(doc, node);
        }
    }
    within(scenes <= MAX_SCENES, no::SCENES)?;
    asked.values().try_for_each(|it| it.holds(doc))?;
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
    drawn: u64,
    memory: u64,
    /// Each file once, however often it is shown.
    files: BTreeMap<[u8; 32], &'d Asset>,
    /// Those of its nodes that name one.
    showing: Vec<&'d Node>,
}

impl<'d> Scene<'d> {
    fn adds(&mut self, doc: &'d Doc, node: &'d Node) {
        self.nodes += 1;
        self.lights += usize::from(node.kind == OutlinedKind::Light);
        self.copies += node.weight.copies;
        self.drawn += node.weight.triangles * 2;
        self.memory += node.weight.memory;
        if !node.assets.is_empty() {
            self.showing.push(node);
        }
        for asset in node.assets.iter().filter_map(|it| doc.assets.get(it)) {
            // Every use of a model is drawn.
            self.drawn += asset.model.as_ref().map_or(0, |it| it.drawn);
            self.files.insert(*asset.blob.as_bytes(), asset);
        }
    }

    fn holds(&self, doc: &Doc) -> Result<(), Refusal> {
        within(self.nodes <= MAX_SCENE_NODES, no::SCENE_NODES)?;
        within(self.lights <= MAX_LIGHTS, no::LIGHTS)?;
        within(self.copies <= MAX_SCENE_COPIES, no::SCENE_COPIES)?;
        within(self.drawn <= MAX_SCENE_DRAWN, no::SCENE_DRAWN)?;
        within(self.fits_textures(doc), no::SCENE_TEXTURES)?;
        let geometry = self.files.values().filter_map(|it| it.model.as_ref());
        let geometry: u64 = geometry.map(|it| it.geometry_bytes).sum();
        within(
            geometry + self.memory <= MAX_SCENE_GEOMETRY,
            no::SCENE_GEOMETRY,
        )
    }

    /// Whether what a desk holds of its pictures is no more than one takes: a
    /// model's as its file has them, and that of a material once for each way
    /// it is read, blocky and smooth.
    fn fits_textures(&self, doc: &Doc) -> bool {
        let (models, pictures): (Vec<&Asset>, Vec<&Asset>) =
            self.files.values().partition(|it| it.model.is_some());
        let sum = |all: Vec<&Asset>| all.iter().map(|it| it.texture_bytes).sum::<u64>();
        let (models, pictures) = (sum(models), sum(pictures));
        // Most fit however they are read, and no node of theirs is.
        if models + 2 * pictures <= MAX_SCENE_TEXTURES {
            return true;
        }
        let named = self
            .showing
            .iter()
            .flat_map(|node| kinds::values(node.props()));
        let read = named.filter_map(|(what, value)| {
            let (asset, is_blocky) = kinds::pictured(what, value)?;
            let asset = doc.assets.get(asset)?;
            Some(((asset.blob.as_bytes(), is_blocky), asset.texture_bytes))
        });
        let ways: BTreeMap<_, u64> = read.collect();
        models + ways.values().sum::<u64>() <= MAX_SCENE_TEXTURES
    }
}

/// `canvas_bounds.json`: what the page that draws a canvas holds it to as well.
#[cfg(test)]
mod tests {
    use prima::op::Bounded;
    use prima::testkit::own_vectors;
    use serde_json::{Value as Json, json};

    use super::*;
    use crate::ops::canvas::{StrokePen, Voxels};
    use crate::scene::layout::{MARKER_WIDTH, PEN_WIDTH};

    #[test]
    fn a_page_is_told_the_bounds_a_canvas_is_held_to() {
        let vectors = own_vectors("canvas_bounds");
        vectors.assert_sections(
            &["canvas", "solid_triangles", "stroke_width"],
            // Those of one file are the inspector's.
            &["asset"],
        );
        // The catalog holds voxels to these two: so many are taken, and no more.
        let takes = |voxels: Json| {
            let voxels: Voxels = serde_json::from_value(voxels).unwrap();
            voxels.check().is_ok()
        };
        let cell = json!({ "x": 0, "y": 0, "z": 0 });
        let filled = |most: &u64| {
            let fill = json!({ "from": cell, "to": cell });
            takes(json!({ "fills": vec![fill; usize::try_from(*most).unwrap()] }))
        };
        let wide = |most: &u64| {
            let last = json!({ "x": most - 1, "y": 0, "z": 0 });
            takes(json!({ "fills": [{ "from": cell, "to": last }] }))
        };
        let most_fills = (1..1_000).take_while(filled).last();
        let most_wide = (1..1_000).take_while(wide).last();
        let bounds = json!({
            "assets": MAX_ASSETS,
            "assets_bytes": MAX_ASSET_BYTES,
            "scenes": MAX_SCENES,
            "scene_nodes": MAX_SCENE_NODES,
            "scene_lights": MAX_LIGHTS,
            "again_copies": MAX_COPIES,
            "scene_copies": MAX_SCENE_COPIES,
            "voxel_fills": most_fills,
            "voxel_edge": most_wide,
            "voxel_blocks": MAX_BLOCKS,
            "scene_drawn": MAX_SCENE_DRAWN,
            "scene_texture_bytes": MAX_SCENE_TEXTURES,
            "scene_geometry_bytes": MAX_SCENE_GEOMETRY,
        });
        assert_eq!(*vectors.section("canvas"), bounds);
        for (form, most) in vectors.section("solid_triangles").as_object().unwrap() {
            let form: SolidForm = serde_json::from_value(Json::from(form.as_str())).unwrap();
            assert_eq!(*most, triangles(form), "{form:?}");
        }
        for (pen, wide) in vectors.section("stroke_width").as_object().unwrap() {
            let width = match serde_json::from_value(Json::from(pen.as_str())).unwrap() {
                StrokePen::Pen => PEN_WIDTH,
                StrokePen::Marker => MARKER_WIDTH,
            };
            assert_eq!(*wide, width, "{pen}");
        }
    }
}
