// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a file says of itself as an avatar: which of its nodes are bones,
//! which faces it makes, and what of it swings. `VRM` is the older form, and
//! `VRMC_vrm` with `VRMC_springBone` and `VRMC_node_constraint` the newer.
//! Whatever either names, the file has.

use super::form::{
    ANY, NOT_NEGATIVE, Read, SHARE, as_named, as_place, extension, list, member, members, named,
    needed, number, numbers, object, objects, place, word,
};
use super::json::Json;
use super::model::{Mesh, Node};
use super::refuse::{COLLIDERS, EXTENSION, SPRING_JOINTS, SPRINGS, many, total};

/// The rest of a file, which an avatar names by its places.
pub(super) struct Rest<'b, 'a> {
    pub(super) nodes: &'b [Node<'a>],
    /// Of each node, how many there are from it down, itself among them.
    pub(super) below: &'b [u64],
    pub(super) meshes: &'b [Mesh<'b, 'a>],
    pub(super) materials: &'b [Json<'b>],
    pub(super) textures: &'b [Json<'b>],
    pub(super) images: &'b [Json<'b>],
}

/// Whether a file is an avatar's, by what its description carries.
pub(super) fn is_one(json: &Json<'_>) -> Read<bool> {
    let older = extension(json, "VRM")?;
    let newer = extension(json, "VRMC_vrm")?;
    Ok(older.is_some() || newer.is_some())
}

/// Holds all a file says of its avatar to the rules of the extensions it
/// says it in, and to how much may swing.
pub(super) fn check(json: &Json<'_>, rest: &Rest<'_, '_>) -> Read<()> {
    let broken = |_| EXTENSION;
    let mut swings = Swings::default();
    if let Some(older) = extension(json, "VRM").map_err(broken)? {
        older_avatar(older, rest, &mut swings).map_err(broken)?;
    }
    if let Some(newer) = extension(json, "VRMC_vrm").map_err(broken)? {
        newer_avatar(newer, rest).map_err(broken)?;
    }
    if let Some(springs) = extension(json, "VRMC_springBone").map_err(broken)? {
        newer_springs(springs, rest, &mut swings).map_err(broken)?;
    }
    SPRINGS.holds(swings.springs)?;
    SPRING_JOINTS.holds(swings.joints)?;
    COLLIDERS.holds(swings.colliders)
}

/// How much of an avatar is worked out anew for every frame.
#[derive(Default)]
struct Swings {
    springs: u64,
    joints: u64,
    colliders: u64,
}

/// A place among `among`, or -1, which is how the older form says none.
fn place_or_none(of: &Json<'_>, name: &str, among: usize) -> Read<()> {
    let is_one =
        |value: &Json<'_>| value.as_number() == Some(-1.0) || as_place(value, among).is_some();
    member(of, name, |value| is_one(value).then_some(())).map(Option::unwrap_or_default)
}

/// Three numbers as the older form writes them, each by its axis.
fn axes(of: &Json<'_>, name: &str) -> Read<()> {
    if let Some(vector) = object(of, name)? {
        for axis in ["x", "y", "z"] {
            number(vector, axis, &ANY)?;
        }
    }
    Ok(())
}

fn older_avatar(vrm: &Json<'_>, rest: &Rest<'_, '_>, swings: &mut Swings) -> Read<()> {
    let nodes = rest.nodes.len();
    let meshes = rest.meshes.len();
    if let Some(meta) = object(vrm, "meta")? {
        place_or_none(meta, "texture", rest.textures.len())?;
    }
    if let Some(humanoid) = object(vrm, "humanoid")? {
        for bone in objects(humanoid, "humanBones")? {
            needed(place(bone, "node", nodes)?)?;
        }
    }
    if let Some(seen) = object(vrm, "firstPerson")? {
        place_or_none(seen, "firstPersonBone", nodes)?;
        axes(seen, "firstPersonBoneOffset")?;
        for of in objects(seen, "meshAnnotations")? {
            place_or_none(of, "mesh", meshes)?;
        }
    }
    if let Some(faces) = object(vrm, "blendShapeMaster")? {
        for face in objects(faces, "blendShapeGroups")? {
            for bind in objects(face, "binds")? {
                place_or_none(bind, "mesh", meshes)?;
                // Avatars are about that name a shape their mesh has lost,
                // and are drawn without it.
                number(bind, "index", &ANY)?;
                number(bind, "weight", &(0.0..=100.0))?;
            }
        }
    }
    for material in objects(vrm, "materialProperties")? {
        for (_, texture) in members(material, "textureProperties")? {
            needed(as_named(texture, rest.textures))?;
        }
        for (_, factor) in members(material, "floatProperties")? {
            needed(factor.as_number())?;
        }
        for (_, vector) in members(material, "vectorProperties")? {
            let numbers = needed(vector.as_list())?;
            needed(
                numbers
                    .iter()
                    .all(|it| it.as_number().is_some())
                    .then_some(()),
            )?;
        }
    }
    let Some(moving) = object(vrm, "secondaryAnimation")? else {
        return Ok(());
    };
    let groups = objects(moving, "colliderGroups")?;
    for group in groups {
        needed(place(group, "node", nodes)?)?;
        let colliders = objects(group, "colliders")?;
        for collider in colliders {
            axes(collider, "offset")?;
            number(collider, "radius", &ANY)?;
        }
        swings.colliders = total([swings.colliders, many(colliders)]);
    }
    let springs = objects(moving, "boneGroups")?;
    for spring in springs {
        place_or_none(spring, "center", nodes)?;
        // `stiffiness` is how the older form spells it.
        for factor in ["stiffiness", "gravityPower", "dragForce", "hitRadius"] {
            number(spring, factor, &ANY)?;
        }
        axes(spring, "gravityDir")?;
        for group in list(spring, "colliderGroups")? {
            needed(as_named(group, groups))?;
        }
        // It names where each chain begins, and all that hangs from there
        // swings with it.
        for bone in list(spring, "bones")? {
            let below = needed(as_named(bone, rest.below))?;
            swings.joints = total([swings.joints, *below]);
        }
    }
    swings.springs = total([swings.springs, many(springs)]);
    Ok(())
}

fn newer_avatar(vrm: &Json<'_>, rest: &Rest<'_, '_>) -> Read<()> {
    let nodes = rest.nodes;
    if let Some(meta) = object(vrm, "meta")? {
        named(meta, "thumbnailImage", rest.images)?;
    }
    if let Some(humanoid) = object(vrm, "humanoid")? {
        for (_, bone) in members(humanoid, "humanBones")? {
            needed(named(bone, "node", nodes)?)?;
        }
    }
    if let Some(seen) = object(vrm, "firstPerson")? {
        for of in objects(seen, "meshAnnotations")? {
            needed(named(of, "node", nodes)?)?;
        }
    }
    if let Some(gaze) = object(vrm, "lookAt")? {
        numbers::<3>(gaze, "offsetFromHeadBone", &ANY)?;
        for range in [
            "rangeMapHorizontalInner",
            "rangeMapHorizontalOuter",
            "rangeMapVerticalDown",
            "rangeMapVerticalUp",
        ] {
            if let Some(range) = object(gaze, range)? {
                number(range, "inputMaxValue", &(0.0..=180.0))?;
                number(range, "outputScale", &ANY)?;
            }
        }
    }
    if let Some(faces) = object(vrm, "expressions")? {
        for (_, face) in members(faces, "preset")?.chain(members(faces, "custom")?) {
            expression(face, rest)?;
        }
    }
    Ok(())
}

/// Holds one face an avatar makes to what the file has to make it of.
fn expression(face: &Json<'_>, rest: &Rest<'_, '_>) -> Read<()> {
    for bind in objects(face, "morphTargetBinds")? {
        let node = needed(named(bind, "node", rest.nodes)?)?;
        let mesh = needed(node.mesh.and_then(|mesh| rest.meshes.get(mesh)))?;
        needed(place(bind, "index", mesh.morphs)?)?;
        number(bind, "weight", &ANY)?;
    }
    for bind in objects(face, "materialColorBinds")? {
        needed(named(bind, "material", rest.materials)?)?;
        numbers::<4>(bind, "targetValue", &ANY)?;
    }
    for bind in objects(face, "textureTransformBinds")? {
        needed(named(bind, "material", rest.materials)?)?;
        numbers::<2>(bind, "scale", &ANY)?;
        numbers::<2>(bind, "offset", &ANY)?;
    }
    Ok(())
}

fn newer_springs(said: &Json<'_>, rest: &Rest<'_, '_>, swings: &mut Swings) -> Read<()> {
    let nodes = rest.nodes;
    let colliders = objects(said, "colliders")?;
    for collider in colliders {
        needed(named(collider, "node", nodes)?)?;
        if let Some(shape) = object(collider, "shape")? {
            for form in ["sphere", "capsule"] {
                if let Some(form) = object(shape, form)? {
                    numbers::<3>(form, "offset", &ANY)?;
                    numbers::<3>(form, "tail", &ANY)?;
                    number(form, "radius", &NOT_NEGATIVE)?;
                }
            }
        }
    }
    let groups = objects(said, "colliderGroups")?;
    for group in groups {
        for collider in list(group, "colliders")? {
            needed(as_named(collider, colliders))?;
        }
    }
    let springs = objects(said, "springs")?;
    for spring in springs {
        named(spring, "center", nodes)?;
        for group in list(spring, "colliderGroups")? {
            needed(as_named(group, groups))?;
        }
        let joints = objects(spring, "joints")?;
        for joint in joints {
            needed(named(joint, "node", nodes)?)?;
            for factor in ["hitRadius", "stiffness", "gravityPower"] {
                number(joint, factor, &NOT_NEGATIVE)?;
            }
            numbers::<3>(joint, "gravityDir", &ANY)?;
            number(joint, "dragForce", &SHARE)?;
        }
        swings.joints = total([swings.joints, many(joints)]);
    }
    swings.springs = total([swings.springs, many(springs)]);
    swings.colliders = total([swings.colliders, many(colliders)]);
    Ok(())
}

/// Holds what one node says of following another, among `nodes` of them.
pub(super) fn follows(node: &Json<'_>, nodes: usize) -> Read<()> {
    constraint(node, nodes).map_err(|_| EXTENSION)
}

fn constraint(node: &Json<'_>, nodes: usize) -> Read<()> {
    let Some(said) = extension(node, "VRMC_node_constraint")? else {
        return Ok(());
    };
    let Some(constraint) = object(said, "constraint")? else {
        return Ok(());
    };
    for (kind, axis) in [
        ("roll", Some(("rollAxis", ROLL_AXES))),
        ("aim", Some(("aimAxis", AIM_AXES))),
        ("rotation", None),
    ] {
        let Some(follows) = object(constraint, kind)? else {
            continue;
        };
        needed(place(follows, "source", nodes)?)?;
        number(follows, "weight", &SHARE)?;
        if let Some((name, axes)) = axis {
            word(follows, name, axes)?;
        }
    }
    Ok(())
}

const ROLL_AXES: &[&str] = &["X", "Y", "Z"];
const AIM_AXES: &[&str] = &[
    "PositiveX",
    "NegativeX",
    "PositiveY",
    "NegativeY",
    "PositiveZ",
    "NegativeZ",
];
