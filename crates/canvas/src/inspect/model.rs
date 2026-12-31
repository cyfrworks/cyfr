// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A `.glb` or a `.vrm`, held to the form of glTF 2.0 and to the bounds of
//! a canvas.
//!
//! What a list may hold is asked of its length before anything in it is
//! read, and what all of it takes in memory before a number of it is. So
//! what a file costs to inspect goes by the bounds, and never by a number
//! the file writes.

use std::collections::HashMap;
use std::collections::hash_map::Entry;

use super::json::Json;
use prima::Refusal;
use prima::canvas::PartName;

use super::accessor::{self, Accessor, Number, Shape, View, floats, is_place};
use super::avatar::{self, Rest};
use super::form::{
    ANY, Read, as_named, as_place, extension, list, member, members, named, needed, numbers,
    object, objects, place, text, whole, word,
};
use super::material::{self, EXTENSIONS};
use super::ops::canvas::{Media, ModelFacts, Part};
use super::picture::{self, Picture};
use super::place::{Corners, Placing, Point, plus, times};
use super::refuse::{
    ACCESSORS, Bound, CHANNELS, DRAW, ELSEWHERE, EXTENSION, GEOMETRY_BYTES, INDEX, JOINTS,
    KEYFRAMES, MALFORMED, MATERIALS, MESHES, MORPH_WORK, MORPHS, NAMES, NEEDS, NODES, PICTURE,
    PICTURES, PLAYS, PRIMITIVES, SKINS, TEXTURE_BYTES, TEXTURES, TREE, VERSION, VERTICES, many,
    total,
};
use super::{Inspected, Model, container, tags, tags_are_whole};

pub(super) fn inspect(bytes: &[u8]) -> Result<Inspected, Refusal> {
    let (json, beside) = container::open(bytes)?;
    let json = &json;
    let asset = needed(object(json, "asset")?)?;
    if text(asset, "version")? != Some("2.0") {
        return Err(VERSION);
    }
    extensions(json)?;

    let views = accessor::views(json, beside)?;
    let accessors = accessors(json, &views)?;
    let pictures = pictures(json, &views)?;
    let textures = textures(json, &pictures)?;
    let materials = counted(json, "materials", MATERIALS)?;
    for material in materials {
        material::check(material, textures)?;
    }
    let samplers = list(json, "samplers")?;
    let uploads = material::uploads(materials, textures, samplers, &pictures)?;
    let each = pictures.iter().zip(uploads);
    let texture_bytes = total(each.map(|(it, times)| it.bytes.saturating_mul(times)));
    TEXTURE_BYTES.holds(texture_bytes)?;
    let meshes = meshes(json, &accessors, materials.len())?;
    let geometry_bytes = geometry(json, &accessors, &meshes)?;
    GEOMETRY_BYTES.holds(geometry_bytes)?;
    let skeletons = counted(json, "skins", SKINS)?;
    let nodes = nodes(json, &meshes, skeletons.len())?;
    let tree = Tree::of(&nodes)?;
    let skins = skins(skeletons, &accessors, &nodes)?;
    let plays = plays(json, &accessors, &meshes, &nodes)?;
    scenes(json, nodes.len())?;
    let rest = Rest {
        nodes: &nodes,
        below: &tree.below,
        meshes: &meshes,
        materials,
        textures,
        images: list(json, "images")?,
    };
    avatar::check(json, &rest)?;

    let drawn = || nodes.iter().filter_map(|node| meshes.get(node.mesh?));
    // What the screens hold, or what they draw where that is more: a mesh is
    // held once whether or not a part draws it, and drawn by each that does.
    let held = total(meshes.iter().map(|mesh| mesh.vertices));
    let vertices = total(drawn().map(|mesh| mesh.vertices)).max(held);
    VERTICES.holds(vertices)?;
    let [triangles, points, lines] =
        drawn().fold([0_u64; 3], |[triangles, points, lines], mesh| {
            let [mesh_triangles, mesh_points, mesh_lines] = mesh.drawn;
            [
                triangles.saturating_add(mesh_triangles),
                points.saturating_add(mesh_points),
                lines.saturating_add(mesh_lines),
            ]
        });
    let triangles = triangles.saturating_mul(2);
    let draw_cost = total([triangles, points, lines]);
    DRAW.holds(draw_cost).map_err(|why| {
        let message = match (triangles, points, lines) {
            (_, 0, 0) => "A model can draw at most 500,000 triangles.",
            (0, _, 0) => {
                "A model can draw at most 1,000,000 points, including repeated point indices."
            }
            (0, 0, _) => "A model can draw at most 1,000,000 line indices.",
            _ => return why,
        };
        Refusal::new(why.class, why.reason, message)
    })?;

    for accessor in &accessors {
        accessor.check()?;
    }
    for mesh in &meshes {
        mesh.check()?;
    }
    let corners = corners(&nodes, &tree.placed, &meshes, &skins)?;
    let (low, high) = corners.micrometres()?;

    let edges = pictures.iter().map(|it| it.edges.0.max(it.edges.1));
    let is_drawn = nodes
        .iter()
        .enumerate()
        .filter(|(_, node)| node.mesh.is_some());
    let parts: Vec<Part> = is_drawn
        .map(|(index, node)| Part {
            node_index: index as u64,
            part_name: node.name.map(str::to_owned),
        })
        .collect();
    let called = nodes.iter().filter(|it| it.mesh.is_some());
    let called = called.filter_map(|it| it.name);
    let called = called.chain(plays.iter().copied().flatten());
    NAMES.holds(total(called.map(|name| many(name.as_bytes()))))?;
    let facts = ModelFacts {
        drawn: draw_cost,
        vertices,
        geometry_bytes,
        max_texture_edge: edges.max().unwrap_or(0).into(),
        nodes: many(&nodes),
        parts: many(&parts),
        plays: many(&plays),
        joints: skins.iter().map(|it| many(&it.joints)).max().unwrap_or(0),
        morphs: meshes.iter().map(|it| it.morphs as u64).max().unwrap_or(0),
        surfaces: surfaces(&meshes),
        low,
        high,
    };
    Ok(Inspected {
        media: if avatar::is_one(json)? {
            Media::Vrm
        } else {
            Media::Glb
        },
        edges: None,
        texture_bytes,
        model: Some(Model {
            facts,
            parts,
            plays: plays.into_iter().flatten().map(str::to_owned).collect(),
        }),
    })
}

/// The objects of the list `name`, no more than `bound` of them.
fn counted<'a>(json: &'a Json<'a>, name: &str, bound: Bound) -> Read<&'a [Json<'a>]> {
    let list = objects(json, name)?;
    bound.holds(many(list))?;
    Ok(list)
}

/// A name people can be shown, of a part or of a movement, or none where it
/// is empty or too long.
fn name<'a>(of: &'a Json<'a>) -> Read<Option<&'a str>> {
    let name = text(of, "name")?;
    Ok(name.filter(|name| PartName::parse(name).is_ok()))
}

/// Refuses a file that cannot be drawn without an extension there is none
/// of. One it only uses has no effect, and nothing reads what it says.
fn extensions(json: &Json<'_>) -> Read<()> {
    for name in list(json, "extensionsUsed")? {
        needed(name.as_text())?;
    }
    for name in list(json, "extensionsRequired")? {
        if !EXTENSIONS.contains(&needed(name.as_text())?) {
            return Err(NEEDS);
        }
    }
    Ok(())
}

fn accessors<'a>(json: &Json<'_>, views: &[View<'a>]) -> Read<Vec<Accessor<'a>>> {
    let said = counted(json, "accessors", ACCESSORS)?;
    let read = said.iter().map(|said| Accessor::read(said, views));
    let accessors = read.collect::<Read<Vec<_>>>()?;
    GEOMETRY_BYTES.holds(total(accessors.iter().map(Accessor::memory)))?;
    Ok(accessors)
}

/// What of a shape a screen draws by, and what one point of either takes there:
/// a texel of four numbers.
const OF_SHAPES: [&str; 2] = ["POSITION", "NORMAL"];
const TEXEL_BYTES: u64 = 16;

/// What a desk holds of the geometry of a file, which is what every screen
/// holds it to as well. No desk that draws the file holds more, but for the
/// rows of a texture of shapes that its graphics card fills up, which are of
/// each card and are charged where it is.
///
/// Each accessor counts once, `count` times the size of its element, however
/// many parts of the file name it and whether or not one does. What only
/// shapes name does not count by itself: the shapes a primitive morphs to are
/// laid out for it alone, whichever share an accessor. The order a strip or a
/// fan is written out to counts beside the one its file has.
fn geometry(json: &Json<'_>, accessors: &[Accessor<'_>], meshes: &[Mesh<'_, '_>]) -> Read<u64> {
    let mut of_shapes = vec![false; accessors.len()];
    let mut of_others = vec![false; accessors.len()];
    let is_named = |named: &mut Vec<bool>, value: &Json<'_>| {
        let place = as_place(value, accessors.len());
        if let Some(it) = place.and_then(|place| named.get_mut(place)) {
            *it = true;
        }
    };
    let primitives = meshes.iter().map(|mesh| objects(mesh.json, "primitives"));
    for primitive in primitives.collect::<Read<Vec<_>>>()?.into_iter().flatten() {
        let attributes = members(primitive, "attributes")?.map(|(_, value)| value);
        let others = attributes.chain(primitive.get("indices"));
        others.for_each(|it| is_named(&mut of_others, it));
        for target in objects(primitive, "targets")? {
            let said = OF_SHAPES.into_iter().filter_map(|name| target.get(name));
            said.for_each(|it| is_named(&mut of_shapes, it));
        }
    }
    for skin in objects(json, "skins")? {
        let inverses = skin.get("inverseBindMatrices").into_iter();
        inverses.for_each(|it| is_named(&mut of_others, it));
    }
    for animation in objects(json, "animations")? {
        for sampler in objects(animation, "samplers")? {
            let both = ["input", "output"].into_iter();
            let both = both.filter_map(|name| sampler.get(name));
            both.for_each(|it| is_named(&mut of_others, it));
        }
    }
    let alone = of_shapes.into_iter().zip(of_others);
    let alone = alone.map(|(shapes, others)| shapes && !others);
    let once = accessors.iter().zip(alone).filter(|(_, alone)| !alone);
    let made = meshes.iter().flat_map(|mesh| &mesh.primitives);
    let made = made.map(|it| it.made_bytes);
    Ok(total(once.map(|(it, _)| it.memory()).chain(made)))
}

/// The pictures of a file, each by its own first bytes. What the file calls
/// their kind decides nothing.
fn pictures(json: &Json<'_>, views: &[View<'_>]) -> Read<Vec<Picture>> {
    let said = counted(json, "images", PICTURES)?;
    let read = said.iter().map(|image| {
        if image.get("uri").is_some() {
            return Err(ELSEWHERE);
        }
        let view = needed(named(image, "bufferView", views)?)?;
        picture::read(view.bytes).ok_or(PICTURE)?
    });
    read.collect()
}

fn textures<'a>(json: &'a Json<'a>, pictures: &[Picture]) -> Read<&'a [Json<'a>]> {
    let samplers = objects(json, "samplers")?;
    for sampler in samplers {
        for how in ["magFilter", "minFilter", "wrapS", "wrapT"] {
            whole(sampler, how)?;
        }
    }
    let textures = counted(json, "textures", TEXTURES)?;
    for texture in textures {
        named(texture, "source", pictures)?;
        named(texture, "sampler", samplers)?;
        // What this extension names is a KTX2 picture, and no other.
        let basis = || {
            let Some(basis) = extension(texture, "KHR_texture_basisu")? else {
                return Ok(());
            };
            let named = named(basis, "source", pictures)?;
            let is_one = named.is_none_or(|it| it.media == Media::Ktx2);
            needed(is_one.then_some(()))
        };
        basis().map_err(|_| EXTENSION)?;
    }
    Ok(textures)
}

pub(super) struct Mesh<'b, 'a> {
    json: &'b Json<'b>,
    primitives: Vec<Primitive<'b, 'a>>,
    /// How many shapes it morphs between.
    pub(super) morphs: usize,
    /// Actual triangles, point indices and line indices, respectively.
    drawn: [u64; 3],
    vertices: u64,
    /// How much of each it is drawn with, where a node does not say.
    weights: Vec<f64>,
}

struct Primitive<'b, 'a> {
    points: &'b Accessor<'a>,
    /// The order its points are drawn in, where it has one.
    order: Option<&'b Accessor<'a>>,
    triangles: u64,
    points_drawn: u64,
    line_indices: u64,
    /// What each shape adds to its points, where it moves them.
    shapes: Vec<Option<&'b Accessor<'a>>>,
    /// What a screen makes for it alone: its shapes, and its triangles where
    /// it is a strip or a fan.
    made_bytes: u64,
    /// The four joints that hold each point, and how much each does. A file
    /// may say more sets of four, and a screen draws by the first alone.
    held: Option<(&'b Accessor<'a>, &'b Accessor<'a>)>,
    /// The last joint any set of them names.
    last_joint: Option<u32>,
}

impl Mesh<'_, '_> {
    /// Every index of it names a point there is.
    fn check(&self) -> Read<()> {
        for primitive in &self.primitives {
            let Some(order) = primitive.order else {
                continue;
            };
            // The most an index can be names no point: it begins a strip
            // anew, on every graphics card there is.
            let points = u32::try_from(primitive.points.count).unwrap_or(u32::MAX);
            let end = points.min(order.number.most());
            if order.greatest().is_some_and(|index| index >= end) {
                return Err(INDEX);
            }
        }
        Ok(())
    }

    /// Every point of it is held by joints, of which there are `joints`.
    fn hangs(&self, joints: usize) -> Read<()> {
        for primitive in &self.primitives {
            needed(primitive.held)?;
            if primitive
                .last_joint
                .is_some_and(|last| last as usize >= joints)
            {
                return Err(INDEX);
            }
        }
        Ok(())
    }
}

fn meshes<'b, 'a>(
    json: &'b Json<'b>,
    accessors: &'b [Accessor<'a>],
    materials: usize,
) -> Read<Vec<Mesh<'b, 'a>>> {
    let said = counted(json, "meshes", MESHES)?;
    let mut primitives = 0;
    let mut meshes = Vec::with_capacity(said.len());
    for json in said {
        let said = objects(json, "primitives")?;
        if said.is_empty() {
            return Err(MALFORMED);
        }
        primitives = total([primitives, many(said)]);
        PRIMITIVES.holds(primitives)?;
        let read = said.iter().map(|it| primitive(it, accessors, materials));
        let primitives = read.collect::<Read<Vec<_>>>()?;
        // All of them morph between as many shapes, or none does.
        let mut counts = primitives.iter().map(|it| it.shapes.len());
        let morphs = counts.clone().next().unwrap_or(0);
        if !counts.all(|count| count == morphs) {
            return Err(MALFORMED);
        }
        meshes.push(Mesh {
            json,
            drawn: [
                total(primitives.iter().map(|it| it.triangles)),
                total(primitives.iter().map(|it| it.points_drawn)),
                total(primitives.iter().map(|it| it.line_indices)),
            ],
            vertices: total(primitives.iter().map(|it| it.points.count as u64)),
            primitives,
            morphs,
            weights: weights(json, morphs)?.unwrap_or_default(),
        });
    }
    Ok(meshes)
}

/// How much of each of `morphs` shapes there is, where `of` says so.
fn weights(of: &Json<'_>, morphs: usize) -> Read<Option<Vec<f64>>> {
    member(of, "weights", |said| {
        let said = said.as_list()?;
        let weights: Option<Vec<f64>> = said.iter().map(Json::as_number).collect();
        weights.filter(|weights| weights.len() == morphs)
    })
}

/// Whether `accessor` is laid as one of `shapes`, of one of `numbers`. An
/// integer is a share of a whole, and is said to be.
fn fits(accessor: &Accessor<'_>, shapes: &[Shape], numbers: &[Number]) -> bool {
    shapes.contains(&accessor.shape)
        && numbers.contains(&accessor.number)
        && (accessor.number == Number::F32 || accessor.normalized)
}

/// What a share of a whole that may be less than none is written as.
const EITHER_WAY: &[Number] = &[
    Number::F32,
    Number::I8,
    Number::U8,
    Number::I16,
    Number::U16,
];

/// What `name` says of a point, whichever set of it that is.
fn kind_of(name: &str) -> &str {
    name.split_once('_').map_or(name, |(kind, _)| kind)
}

/// Which set of joints or of weights `name` is of. It says one, as the number
/// that is and nothing before it.
fn set_of(name: &str) -> Option<&str> {
    let (_, set) = name.split_once('_')?;
    let is_number = !set.is_empty() && set.bytes().all(|it| it.is_ascii_digit());
    (is_number && (set == "0" || !set.starts_with('0'))).then_some(set)
}

fn is_attribute(name: &str, accessor: &Accessor<'_>) -> bool {
    const SHARES: &[Number] = &[Number::F32, Number::U8, Number::U16];
    match kind_of(name) {
        "POSITION" | "NORMAL" => fits(accessor, &[Shape::Vec3], &[Number::F32]),
        "TANGENT" => fits(accessor, &[Shape::Vec4], &[Number::F32]),
        "TEXCOORD" => fits(accessor, &[Shape::Vec2], SHARES),
        "COLOR" => fits(accessor, &[Shape::Vec3, Shape::Vec4], SHARES),
        "WEIGHTS" => fits(accessor, &[Shape::Vec4], SHARES),
        "JOINTS" => {
            accessor.shape == Shape::Vec4 && matches!(accessor.number, Number::U8 | Number::U16)
        }
        // One of the file's own, which nothing draws by.
        _ => true,
    }
}

/// Whether `accessor` is laid as what a shape adds to `name`.
fn is_moved(name: &str, accessor: &Accessor<'_>) -> bool {
    match kind_of(name) {
        "POSITION" | "NORMAL" | "TANGENT" => fits(accessor, &[Shape::Vec3], &[Number::F32]),
        "TEXCOORD" => fits(accessor, &[Shape::Vec2], EITHER_WAY),
        "COLOR" => fits(accessor, &[Shape::Vec3, Shape::Vec4], EITHER_WAY),
        _ => true,
    }
}

fn primitive<'b, 'a>(
    said: &Json<'_>,
    accessors: &'b [Accessor<'a>],
    materials: usize,
) -> Read<Primitive<'b, 'a>> {
    let attributes = needed(object(said, "attributes")?)?;
    let points = needed(named(attributes, "POSITION", accessors)?)?;
    let mut last_joint = None;
    for (name, index) in members(said, "attributes")? {
        let attribute = needed(as_named(index, accessors))?;
        // What is said of one point is said of every one.
        if !is_attribute(name, attribute) || attribute.count != points.count {
            return Err(MALFORMED);
        }
        // Which joints hold a point is nothing without how much, nor that
        // without which.
        let beside = match kind_of(name) {
            "JOINTS" => {
                last_joint = last_joint.max(attribute.greatest());
                format!("WEIGHTS_{}", needed(set_of(name))?)
            }
            "WEIGHTS" => format!("JOINTS_{}", needed(set_of(name))?),
            _ => continue,
        };
        needed(attributes.get(&beside))?;
    }
    let held = named(attributes, "JOINTS_0", accessors)?;
    let held = held.zip(named(attributes, "WEIGHTS_0", accessors)?);

    let order = named(said, "indices", accessors)?;
    if order.is_some_and(|order| order.shape != Shape::Scalar || !is_place(order.number)) {
        return Err(MALFORMED);
    }
    place(said, "material", materials)?;
    let mode = whole(said, "mode")?.unwrap_or(4);
    let drawn = order.unwrap_or(points).count as u64;
    let triangles = match mode {
        // Points and lines.
        0..=3 => 0,
        4 => drawn / 3,
        // A strip and a fan, whose every point but two ends a triangle.
        5 | 6 => drawn.saturating_sub(2),
        _ => return Err(MALFORMED),
    };

    let targets = objects(said, "targets")?;
    MORPHS.holds(many(targets))?;
    let [goes, turns] =
        OF_SHAPES.map(|name| targets.iter().any(|target| target.get(name).is_some()));
    // A card draws no shape without places, and is given zeros for them.
    let texels = match (goes, turns) {
        (_, true) => 2,
        (true, false) => 1,
        (false, false) => 0,
    };
    let shapes_bytes = [texels, TEXEL_BYTES, many(targets), points.count as u64]
        .into_iter()
        .fold(1, u64::saturating_mul);
    // Three places for each triangle, in numbers as wide as its points need.
    let place_bytes = if points.count > 65_535 { 4 } else { 2 };
    let written = if matches!(mode, 5 | 6) { triangles } else { 0 };
    let written_bytes = written.saturating_mul(3).saturating_mul(place_bytes);
    let mut shapes = Vec::with_capacity(targets.len());
    for target in targets {
        for (name, moved) in needed(target.as_object())? {
            let moved = needed(as_named(moved, accessors))?;
            if !is_moved(name, moved) || moved.count != points.count {
                return Err(MALFORMED);
            }
        }
        shapes.push(named(target, "POSITION", accessors)?);
    }
    Ok(Primitive {
        points,
        order,
        triangles,
        points_drawn: if mode == 0 { drawn } else { 0 },
        line_indices: if (1..=3).contains(&mode) { drawn } else { 0 },
        shapes,
        made_bytes: total([shapes_bytes, written_bytes]),
        held,
        last_joint,
    })
}

pub(super) struct Node<'a> {
    name: Option<&'a str>,
    children: Vec<usize>,
    pub(super) mesh: Option<usize>,
    skin: Option<usize>,
    placing: Placing,
    weights: Option<Vec<f64>>,
}

fn nodes<'a>(json: &'a Json<'a>, meshes: &[Mesh<'_, '_>], skins: usize) -> Read<Vec<Node<'a>>> {
    let said = counted(json, "nodes", NODES)?;
    let read = said.iter().map(|it| {
        avatar::follows(it, said.len())?;
        let children = list(it, "children")?;
        let children = children.iter().map(|it| needed(as_place(it, said.len())));
        let mesh = place(it, "mesh", meshes.len())?;
        let morphs = mesh.and_then(|mesh| meshes.get(mesh));
        Ok(Node {
            name: name(it)?,
            children: children.collect::<Read<_>>()?,
            mesh,
            skin: place(it, "skin", skins)?,
            placing: placing(it)?,
            weights: weights(it, morphs.map_or(0, |mesh| mesh.morphs))?,
        })
    });
    read.collect()
}

fn placing(node: &Json<'_>) -> Read<Placing> {
    let translation = numbers(node, "translation", &ANY)?;
    let rotation = numbers(node, "rotation", &(-1.0..=1.0))?;
    let scale = numbers(node, "scale", &ANY)?;
    Ok(match numbers(node, "matrix", &ANY)? {
        Some(matrix) => Placing::of_matrix(matrix),
        None => Placing::of_steps(
            translation.unwrap_or([0.0; 3]),
            rotation.unwrap_or([0.0, 0.0, 0.0, 1.0]),
            scale.unwrap_or([1.0; 3]),
        ),
    })
}

/// The nodes of a file as the tree they are.
struct Tree {
    /// Of each node, how many there are from it down, itself among them.
    below: Vec<u64>,
    /// What each does to what is under it, and all above it after that.
    placed: Vec<Placing>,
}

impl Tree {
    /// Refuses a node that is under two others, or under itself.
    fn of(nodes: &[Node<'_>]) -> Read<Self> {
        let mut above = vec![None; nodes.len()];
        for (index, node) in nodes.iter().enumerate() {
            for child in &node.children {
                let above = above.get_mut(*child).ok_or(TREE)?;
                if above.replace(index).is_some() {
                    return Err(TREE);
                }
            }
        }
        // From the roots down, each after the one it is under. What goes
        // round in a ring is under no root, and is not reached.
        let roots = above
            .iter()
            .enumerate()
            .filter(|(_, above)| above.is_none());
        let mut order: Vec<usize> = roots.map(|(index, _)| index).collect();
        let mut placed = vec![Placing::NONE; nodes.len()];
        let mut next = 0;
        while let Some(index) = order.get(next).copied() {
            next = next.saturating_add(1);
            let node = nodes.get(index).ok_or(TREE)?;
            let over = above.get(index).copied().flatten();
            let over = over.and_then(|over| placed.get(over));
            let here = over.unwrap_or(&Placing::NONE).after(&node.placing);
            *placed.get_mut(index).ok_or(TREE)? = here;
            order.extend(&node.children);
        }
        if order.len() != nodes.len() {
            return Err(TREE);
        }
        let mut below = vec![1_u64; nodes.len()];
        for index in order.iter().rev() {
            let Some(over) = above.get(*index).copied().flatten() else {
                continue;
            };
            let count = below.get(*index).copied().unwrap_or(0);
            let over = below.get_mut(over).ok_or(TREE)?;
            *over = total([*over, count]);
        }
        Ok(Self { below, placed })
    }
}

struct Skin<'b, 'a> {
    /// The nodes its joints are.
    joints: Vec<usize>,
    /// What brings a point into each joint's own space.
    inverses: Option<&'b Accessor<'a>>,
}

fn skins<'b, 'a>(
    said: &[Json<'_>],
    accessors: &'b [Accessor<'a>],
    nodes: &[Node<'_>],
) -> Read<Vec<Skin<'b, 'a>>> {
    let read = said.iter().map(|it| {
        let joints = list(it, "joints")?;
        JOINTS.holds(many(joints))?;
        let inverses = named(it, "inverseBindMatrices", accessors)?;
        let is_one = inverses.is_none_or(|inverses| {
            inverses.shape == Shape::Mat4
                && inverses.number == Number::F32
                && inverses.count >= joints.len()
        });
        if joints.is_empty() || !is_one {
            return Err(MALFORMED);
        }
        place(it, "skeleton", nodes.len())?;
        let joints = joints.iter().map(|it| needed(as_place(it, nodes.len())));
        Ok(Skin {
            joints: joints.collect::<Read<_>>()?,
            inverses,
        })
    });
    read.collect()
}

/// The movements of a file, each by its name where it has one people can be
/// shown.
fn plays<'a>(
    json: &'a Json<'a>,
    accessors: &[Accessor<'_>],
    meshes: &[Mesh<'_, '_>],
    nodes: &[Node<'_>],
) -> Read<Vec<Option<&'a str>>> {
    let said = counted(json, "animations", PLAYS)?;
    let (mut channels, mut keyframes) = (0, 0);
    let mut plays = Vec::with_capacity(said.len());
    for it in said {
        let moved = objects(it, "channels")?;
        let samplers = objects(it, "samplers")?;
        if moved.is_empty() {
            return Err(MALFORMED);
        }
        channels = total([channels, many(moved)]);
        CHANNELS.holds(channels)?;
        let read = samplers.iter().map(|it| Course::read(it, accessors));
        let courses = read.collect::<Read<Vec<_>>>()?;
        let times = courses.iter().map(|it| it.times.count as u64);
        keyframes = total(times.chain([keyframes]));
        KEYFRAMES.holds(keyframes)?;
        for channel in moved {
            let course = needed(named(channel, "sampler", &courses)?)?;
            let target = needed(object(channel, "target")?)?;
            let path = needed(text(target, "path")?)?;
            // One that names no node is of an extension there is none of,
            // and moves nothing.
            let Some(node) = named(target, "node", nodes)? else {
                continue;
            };
            let mesh = node.mesh.and_then(|mesh| meshes.get(mesh));
            course.moves(path, mesh.map_or(0, |mesh| mesh.morphs))?;
        }
        plays.push(name(it)?);
    }
    Ok(plays)
}

/// How something moves: what it is at each of a list of times.
struct Course<'b, 'a> {
    times: &'b Accessor<'a>,
    values: &'b Accessor<'a>,
    /// How many values there are for each time: on a curve, one before it
    /// and one after it as well.
    each: usize,
}

impl<'b, 'a> Course<'b, 'a> {
    fn read(said: &Json<'_>, accessors: &'b [Accessor<'a>]) -> Read<Self> {
        let times = needed(named(said, "input", accessors)?)?;
        if !fits(times, &[Shape::Scalar], &[Number::F32]) {
            return Err(MALFORMED);
        }
        let ways = ["LINEAR", "STEP", "CUBICSPLINE"];
        let way = word(said, "interpolation", &ways)?;
        Ok(Self {
            times,
            values: needed(named(said, "output", accessors)?)?,
            each: if way == Some("CUBICSPLINE") { 3 } else { 1 },
        })
    }

    /// Its values are such as move `path` of a node whose mesh has `morphs`
    /// shapes, and there is one for every time.
    fn moves(&self, path: &str, morphs: usize) -> Read<()> {
        let (is_one, each) = match path {
            "translation" | "scale" => (fits(self.values, &[Shape::Vec3], &[Number::F32]), 1),
            "rotation" => (fits(self.values, &[Shape::Vec4], EITHER_WAY), 1),
            "weights" => (fits(self.values, &[Shape::Scalar], EITHER_WAY), morphs),
            _ => return Err(MALFORMED),
        };
        let each = self.each.checked_mul(each);
        let values = each.and_then(|each| self.times.count.checked_mul(each));
        needed((is_one && values == Some(self.values.count)).then_some(()))
    }
}

/// What a file shows first names nodes there are. A canvas draws every node.
fn scenes(json: &Json<'_>, nodes: usize) -> Read<()> {
    let scenes = objects(json, "scenes")?;
    for scene in scenes {
        for node in list(scene, "nodes")? {
            needed(as_place(node, nodes))?;
        }
    }
    named(json, "scene", scenes).map(|_| ())
}

/// Whether a file's faces are tagged, and every tag of it is whole.
fn surfaces(meshes: &[Mesh<'_, '_>]) -> bool {
    let mut tagged = meshes
        .iter()
        .filter(|it| tags::is_tagged(it.json))
        .peekable();
    tagged.peek().is_some()
        && tagged.all(|mesh| {
            let triangles: Vec<u64> = mesh.primitives.iter().map(|it| it.triangles).collect();
            tags_are_whole(mesh.json, &triangles)
        })
}

/// The exact corners of the morphed points placed by each node or held by its joints.
fn corners(
    nodes: &[Node<'_>],
    placed: &[Placing],
    meshes: &[Mesh<'_, '_>],
    skins: &[Skin<'_, '_>],
) -> Read<Corners> {
    let mut corners = Corners::NONE;
    let mut shapes = HashMap::new();
    let mut joint_places = HashMap::new();
    let mut morph_work = 0;
    for (node, placing) in nodes.iter().zip(placed) {
        let Some(index) = node.mesh else {
            // Only a mesh hangs on a skeleton.
            if node.skin.is_some() {
                return Err(MALFORMED);
            }
            continue;
        };
        let mesh = meshes.get(index).ok_or(INDEX)?;
        let weights = node.weights.as_deref().unwrap_or(&mesh.weights);
        // Missing weights and either sign of zero all leave a point where it was.
        let mut key: Vec<_> = weights
            .iter()
            .map(|weight| if *weight == 0.0 { 0 } else { weight.to_bits() })
            .collect();
        while key.last() == Some(&0) {
            key.pop();
        }
        let shape = match shapes.entry((index, key)) {
            Entry::Occupied(it) => it.into_mut(),
            Entry::Vacant(it) => {
                let morphed = mesh.primitives.iter().map(|primitive| {
                    Ok(primitive
                        .morphed(weights, &mut morph_work)?
                        .collect::<Vec<Point>>())
                });
                it.insert(morphed.collect::<Read<Vec<_>>>()?)
            }
        };
        if let Some(index) = node.skin {
            let skin = skins.get(index).ok_or(INDEX)?;
            mesh.hangs(skin.joints.len())?;
            let joints = match joint_places.entry(index) {
                Entry::Occupied(it) => it.into_mut(),
                Entry::Vacant(it) => it.insert(skin.placings(placed)?),
            };
            for (primitive, points) in mesh.primitives.iter().zip(shape) {
                primitive.hang(joints, points.iter().copied(), &mut corners)?;
            }
        } else {
            for point in shape.iter().flatten() {
                corners.take(placing.place(*point))?;
            }
        }
    }
    Ok(corners)
}

impl Skin<'_, '_> {
    /// What each of its joints does to a point of a mesh that hangs on it.
    fn placings(&self, placed: &[Placing]) -> Read<Vec<Placing>> {
        let mut inverses = self.inverses.map(Accessor::elements);
        let each = self.joints.iter().map(|joint| {
            let joint = placed.get(*joint).ok_or(INDEX)?;
            let inverse = inverses.as_mut().and_then(Iterator::next);
            let inverse = inverse.map_or(Placing::NONE, |it| Placing::of_matrix(floats(it)));
            Ok(joint.after(&inverse))
        });
        each.collect()
    }
}

impl Primitive<'_, '_> {
    /// Its points, each moved by as much of every shape as `weights` say.
    fn morphed(&self, weights: &[f64], work: &mut u64) -> Read<impl Iterator<Item = [f64; 3]>> {
        let mut shapes = Vec::with_capacity(self.shapes.len());
        for (shape, weight) in self.shapes.iter().zip(weights) {
            if let Some(shape) = shape.filter(|_| *weight != 0.0) {
                shapes.push((shape.elements(), *weight));
            }
        }
        *work = work.saturating_add((self.points.count as u64).saturating_mul(many(&shapes)));
        MORPH_WORK.holds(*work)?;
        Ok(self.points.elements().map(move |point| {
            let mut at = floats(point);
            for (shape, weight) in &mut shapes {
                let moved = shape.next().map_or([0.0; 3], floats);
                at = plus(at, times(moved, *weight));
            }
            at
        }))
    }

    /// Takes its points in where `joints` hold them. The node that draws it
    /// has no say in where they are.
    fn hang(
        &self,
        joints: &[Placing],
        points: impl Iterator<Item = [f64; 3]>,
        corners: &mut Corners,
    ) -> Read<()> {
        let (by, how_much) = self.held.ok_or(MALFORMED)?;
        let holds = by.elements().zip(how_much.elements());
        for (point, (which, much)) in points.zip(holds) {
            let which: [u32; 4] = by.places(which);
            let much: [f64; 4] = how_much.shares(much);
            let mut at = [0.0; 3];
            for (joint, much) in which.into_iter().zip(much) {
                let joint = joints.get(joint as usize).ok_or(INDEX)?;
                at = plus(at, times(joint.place(point), much));
            }
            corners.take(at)?;
        }
        Ok(())
    }
}
