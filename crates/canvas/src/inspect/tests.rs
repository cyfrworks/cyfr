// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the inspector takes and what it finds, every other way a file is
//! refused than the one `fixtures` keeps, and that no bytes end it.

use std::sync::OnceLock;
use std::time::{Duration, Instant};

use proptest::prelude::*;
use serde_json::{Value, json};

use super::files::{Glb, Ktx2, container, jpeg, png, png_header, webp};
use super::fixtures::{avatar, moving, older_avatar, skinned, tagged, whole};
use super::ops::canvas::{Media, ModelFacts};
use super::refuse::{BOUNDS, REFUSALS};
use super::{Inspected, Json, Model, inspect, tags_are_whole};

fn taken(bytes: &[u8]) -> Inspected {
    inspect(bytes).unwrap_or_else(|why| panic!("{}", why.reason.as_str()))
}

fn model(bytes: &[u8]) -> Model {
    taken(bytes).model.unwrap()
}

fn facts(file: &Glb) -> ModelFacts {
    model(&file.done()).facts
}

/// `canvas_bounds.json`: a page draws what a home took by the same bounds.
#[test]
fn a_page_is_told_the_bounds_a_file_is_held_to() {
    let vectors = prima::testkit::own_vectors("canvas_bounds");
    let told = vectors.section("asset").as_object().unwrap();
    let bounds = BOUNDS
        .iter()
        .map(|it| (it.refusal.reason.as_str(), it.most));
    let bounds: std::collections::BTreeMap<_, _> = bounds.collect();
    let told = told
        .iter()
        .map(|(why, most)| (why.as_str(), most.as_u64().unwrap()));
    assert_eq!(told.collect::<std::collections::BTreeMap<_, _>>(), bounds);
}

#[test]
fn a_model_refusal_states_the_triangle_limit() {
    let fault = super::fixtures::FAULTS
        .iter()
        .find(|fault| fault.reason == "asset_drawn")
        .unwrap();
    let refusal = inspect(&(fault.made)(true)).err().unwrap();
    assert!(refusal.message.contains("at most 500,000 triangles"));
}

fn reason(bytes: &[u8]) -> String {
    let refused = inspect(bytes).map(|_| ());
    refused.map_or_else(|why| why.reason.as_str().to_owned(), |()| "none".to_owned())
}

/// `file`, with `value` where `at` points.
fn with(file: &Glb, at: &str, value: Value) -> Glb {
    let mut file = file.clone();
    let (within, name) = at.rsplit_once('/').unwrap();
    let held = file.json.pointer_mut(within).unwrap();
    match held {
        Value::Array(items) => items[name.parse::<usize>().unwrap()] = value,
        held => held[name] = value,
    }
    file
}

/// Each of `cases` is refused for `why`, and `file` without them is not.
fn each_refused(why: &str, file: &Glb, cases: &[(&str, Value)]) {
    assert_eq!(reason(&file.done()), "none");
    for (at, value) in cases {
        let refused = reason(&with(file, at, value.clone()).done());
        assert_eq!(refused, why, "{at} as {value}");
    }
}

fn each_taken(file: &Glb, cases: &[(&str, Value)]) {
    for (at, value) in cases {
        let refused = reason(&with(file, at, value.clone()).done());
        assert_eq!(refused, "none", "{at} as {value}");
    }
}

fn axes(facts: &ModelFacts) -> [[i64; 3]; 2] {
    [&facts.low, &facts.high].map(|it| [it.x, it.y, it.z])
}

#[test]
fn a_refusal_is_a_sentence_and_a_bound_says_how_much_there_may_be() {
    let bounds = BOUNDS.iter().map(|it| &it.refusal);
    for refusal in REFUSALS.iter().chain(bounds) {
        assert!(refusal.reason.as_str().starts_with("asset_"));
        assert!(refusal.message.ends_with('.'), "{}", refusal.message);
        assert_eq!(refusal.class, prima::Class::InvalidArgument);
    }
    for bound in BOUNDS {
        let units = [(1_000_000, " MB"), (1_024 * 1_024, " MiB"), (1_024, " KiB")];
        let says = [units.as_slice(), &[(1, "")]]
            .concat()
            .into_iter()
            .filter(|(unit, _)| bound.most.is_multiple_of(*unit))
            .map(|(unit, name)| {
                let digits = (bound.most / unit).to_string();
                let mut grouped = String::new();
                for (place, digit) in digits.char_indices() {
                    if place > 0 && (digits.len() - place).is_multiple_of(3) {
                        grouped.push(',');
                    }
                    grouped.push(digit);
                }
                grouped + name
            })
            .any(|says| bound.refusal.message.contains(&says));
        assert!(says, "{} of {}", bound.most, bound.refusal.message);
    }
}

#[test]
fn bytes_decide_what_a_file_is() {
    let vrm = |name: &str| {
        let mut file = Glb::plate();
        file.json["extensions"] = json!({ name: {} });
        file.done()
    };
    let cases = [
        (Glb::plate().done(), Media::Glb, None, 0),
        (vrm("VRM"), Media::Vrm, None, 0),
        (vrm("VRMC_vrm"), Media::Vrm, None, 0),
        // What swings is no avatar by itself.
        (vrm("VRMC_springBone"), Media::Glb, None, 0),
        (png(640, 1, [9; 3]), Media::Png, Some((640, 1)), 3_414),
        (jpeg(), Media::Jpeg, Some((16, 8)), 683),
        (webp(), Media::Webp, Some((1, 1)), 6),
        (Ktx2::basis().done(), Media::Ktx2, Some((4, 4)), 16),
        (
            Ktx2::uastc(16, 8, 1).done(),
            Media::Ktx2,
            Some((16, 8)),
            128,
        ),
        (Ktx2::zstd(16, 8, 5).done(), Media::Ktx2, Some((16, 8)), 208),
    ];
    for (bytes, media, edges, texture_bytes) in cases {
        let found = taken(&bytes);
        assert_eq!((found.media, found.edges), (media, edges));
        assert_eq!(found.texture_bytes, texture_bytes);
        assert_eq!(found.model.is_some(), edges.is_none());
    }
    for bytes in [b"".as_slice(), b"glT", b"RIFF\x04\0\0\0WAVE", b"\xffFORM"] {
        assert_eq!(reason(bytes), "asset_unknown");
    }
}

#[test]
fn the_corners_are_of_everything_that_is_drawn_where_it_is_drawn() {
    assert_eq!(
        axes(&facts(&Glb::plate())),
        [[0; 3], [1_000_000, 1_000_000, 0]]
    );
    // A tenth is no fraction of two. It is told as it was written.
    let small = with(&Glb::plate(), "/nodes/0/scale", json!([0.1, 0.1, 0.1]));
    assert_eq!(axes(&facts(&small)), [[0; 3], [100_000, 100_000, 0]]);
    // Made larger, then turned a quarter about Z, then moved, by a node and
    // by the one above it.
    let half = 0.5_f64.sqrt();
    let mut turned = Glb::plate();
    turned.json["nodes"][0] = json!({
        "mesh": 0, "scale": [2, 1, 1], "rotation": [0, 0, half, half], "translation": [0, 0, 3],
    });
    turned.add(
        "nodes",
        json!({ "children": [0], "translation": [10, 0, 0] }),
    );
    let corners = [
        [9_000_000, 0, 3_000_000],
        [10_000_000, 2_000_000, 3_000_000],
    ];
    assert_eq!(axes(&facts(&turned)), corners);
    // The same as a matrix, which is what counts where there are both.
    let matrix = json!([0, 2, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 3, 1]);
    let turned = with(&turned, "/nodes/0/matrix", matrix);
    assert_eq!(axes(&facts(&turned)), corners);
    // What nothing draws is nowhere, and a file may draw nothing.
    assert_eq!(
        axes(&facts(&with(&turned, "/nodes/0", json!({})))),
        [[0; 3]; 2]
    );
    assert_eq!(axes(&facts(&Glb::empty())), [[0; 3]; 2]);
}

#[test]
fn a_mesh_that_hangs_on_joints_is_where_they_hold_it() {
    let whole = skinned();
    let found = facts(&whole);
    // The upper joint is a metre above where the strip was made for it, and
    // the hundred metres of the strip's own node are of no matter.
    assert_eq!(axes(&found), [[0; 3], [1_000_000, 2_000_000, 0]]);
    assert_eq!((found.joints, found.parts, found.nodes), (2, 1, 3));
    // Held by both alike, a point is half way.
    let mut shared = whole.clone();
    let weights = shared.floats("VEC4", &[0.5, 0.5, 0., 0.].repeat(4));
    let joints = shared.shorts("VEC4", &[0, 1, 0, 0].repeat(4));
    let attributes = &mut shared.json["meshes"][0]["primitives"][0]["attributes"];
    attributes["WEIGHTS_0"] = json!(weights);
    attributes["JOINTS_0"] = json!(joints);
    assert_eq!(
        axes(&facts(&shared)),
        [[0, 500_000, 0], [1_000_000, 1_500_000, 0]]
    );
    // A share may be of 255 or 65,535, where it says that it is one.
    let mut octets = whole.clone();
    let weights = octets.octets("VEC4", &[255, 0, 0, 0].repeat(4));
    octets.json["meshes"][0]["primitives"][0]["attributes"]["WEIGHTS_0"] = json!(weights);
    assert_eq!(reason(&octets.done()), "asset_malformed");
    octets.json["accessors"][weights]["normalized"] = json!(true);
    assert_eq!(axes(&facts(&octets)), axes(&found));
    // Without what brings a point into a joint's space, it is there already.
    let mut bare = whole.clone();
    let skin = bare.json["skins"][0].as_object_mut().unwrap();
    skin.remove("inverseBindMatrices");
    assert_eq!(axes(&facts(&bare)), [[0; 3], [1_000_000, 3_000_000, 0]]);

    let attributes = "/meshes/0/primitives/0/attributes";
    each_refused(
        "asset_malformed",
        &whole,
        &[
            (attributes, json!({ "POSITION": 0 })),
            (attributes, json!({ "POSITION": 0, "JOINTS_0": 3 })),
            (attributes, json!({ "POSITION": 0, "WEIGHTS_0": 4 })),
            (
                attributes,
                json!({ "POSITION": 0, "JOINTS_0": 4, "WEIGHTS_0": 4 }),
            ),
            ("/nodes/1/skin", json!(0)),
            ("/nodes/0/skin", json!(1)),
            ("/skins/0/joints", json!([])),
            ("/skins/0/joints", json!([1, 3])),
            ("/skins/0/joints", json!([1, 2, 0])),
            ("/skins/0/skeleton", json!(3)),
            ("/skins/0/inverseBindMatrices", json!(4)),
        ],
    );
    // Which joints and how much of each go together, set by set, whether or
    // not anything hangs by them.
    let mut loose = whole.clone();
    loose.json["nodes"][0]
        .as_object_mut()
        .unwrap()
        .remove("skin");
    each_refused(
        "asset_malformed",
        &loose,
        &[
            (attributes, json!({ "POSITION": 0, "JOINTS_0": 3 })),
            (attributes, json!({ "POSITION": 0, "WEIGHTS_0": 4 })),
            (
                attributes,
                json!({ "POSITION": 0, "JOINTS_0": 3, "WEIGHTS_1": 4 }),
            ),
        ],
    );
    // A second set, which no screen draws by, is held to the same joints.
    let mut further = whole.clone();
    let joints = further.octets("VEC4", &[2; 16]);
    let attributes = &mut further.json["meshes"][0]["primitives"][0]["attributes"];
    attributes["JOINTS_1"] = json!(joints);
    attributes["WEIGHTS_1"] = json!(4);
    assert_eq!(reason(&further.done()), "asset_index_beyond");
    // The strip names a second joint.
    each_refused(
        "asset_index_beyond",
        &whole,
        &[("/skins/0/joints", json!([1]))],
    );
}

#[test]
fn a_shape_begins_as_far_as_the_file_says() {
    let whole = moving();
    let depth = |file: &Glb| axes(&facts(file)).map(|corner| corner[2]);
    assert_eq!(depth(&whole), [500_000; 2]);
    assert_eq!(
        depth(&with(&whole, "/nodes/0/weights", json!([2]))),
        [2_000_000; 2]
    );
    let mut still = whole.clone();
    still.json["meshes"][0]
        .as_object_mut()
        .unwrap()
        .remove("weights");
    assert_eq!(depth(&still), [0; 2]);
    let found = facts(&whole);
    assert_eq!((found.morphs, found.plays), (1, 3));
    // A shape that says nothing leaves a primitive where it is, beside one it
    // moves.
    let mut beside = whole.clone();
    let primitive = json!({ "attributes": { "POSITION": 0 }, "targets": [{}] });
    let primitives = beside.json["meshes"][0]["primitives"].as_array_mut();
    primitives.unwrap().push(primitive.clone());
    assert_eq!(depth(&beside), [0, 500_000]);
    let targets = "/meshes/0/primitives/1/targets";
    let mut unequal = still.clone();
    // Its movements go by how many shapes there are, and are not asked here.
    unequal.json["animations"] = json!([]);
    let primitives = unequal.json["meshes"][0]["primitives"].as_array_mut();
    primitives.unwrap().push(primitive);
    assert_eq!(reason(&unequal.done()), "none");
    unequal.json["meshes"][0]["primitives"][1]["targets"] = json!([{}, {}]);
    assert_eq!(reason(&unequal.done()), "asset_malformed");
    each_refused(
        "asset_malformed",
        &beside,
        &[
            (targets, json!([{}, {}])),
            ("/meshes/0/weights", json!([0.5, 0.5])),
            ("/meshes/0/weights", json!(["half"])),
            ("/nodes/0/weights", json!([])),
            ("/meshes/0/primitives/0/targets/0/POSITION", json!(2)),
            ("/meshes/0/primitives/0/targets/0/POSITION", json!(4)),
            ("/meshes/0/primitives/0/targets/0/_OWN", json!(4)),
        ],
    );
}

#[test]
fn a_mesh_places_its_morphed_points_at_each_instance() {
    let mut file = Glb::plate();
    let positions = file.floats("VEC3", &[0., 0., 0., 1., 0., 0., 0., 1., 0.]);
    let shape = file.floats("VEC3", &[0., 0., 1.].repeat(3));
    file.json["meshes"][0] = json!({
        "primitives": [{ "attributes": { "POSITION": positions }, "targets": [{ "POSITION": shape }] }],
        "weights": [0.5],
    });
    let (sine, cosine) = std::f64::consts::FRAC_PI_8.sin_cos();
    file.json["nodes"][0]["rotation"] = json!([0, 0, -sine, cosine]);
    file.add(
        "nodes",
        json!({ "mesh": 0, "weights": [0.5], "translation": [-3, 0, 0] }),
    );
    file.add(
        "nodes",
        json!({ "mesh": 0, "weights": [-1], "translation": [-2, 4, 0] }),
    );
    assert_eq!(
        axes(&facts(&file)),
        [
            [-3_000_000, -707_107, -1_000_000],
            [707_107, 5_000_000, 500_000]
        ]
    );
}

#[test]
fn a_name_is_told_where_it_is_one() {
    let named = |name: Value| {
        let file = with(&moving(), "/nodes/0/name", name.clone());
        let found = model(&with(&file, "/animations/0/name", name).done());
        (found.parts[0].part_name.clone(), found.plays)
    };
    for name in ["plate", "a\u{202e}b", "\n", "../..", &"字".repeat(128)] {
        assert_eq!(
            named(json!(name)),
            (Some(name.to_owned()), vec![name.to_owned()])
        );
    }
    for name in ["", &"字".repeat(129)] {
        assert_eq!(named(json!(name)), (None, vec![]));
    }
    // Every node that draws is a part, whether or not a scene shows it, and
    // two may be called the same.
    let mut file = Glb::plate();
    file.add("nodes", json!({ "name": "empty" }));
    file.add("nodes", json!({ "name": "plate", "mesh": 0 }));
    let found = model(&file.done());
    let parts: Vec<_> = found
        .parts
        .iter()
        .map(|it| (it.node_index, it.part_name.as_deref()))
        .collect();
    assert_eq!(parts, [(0, Some("plate")), (2, Some("plate"))]);
    assert_eq!((found.facts.nodes, found.facts.parts), (3, 2));
}

#[test]
fn what_is_drawn_twice_counts_twice_and_is_held_once() {
    let once = facts(&Glb::plate());
    // Four points of 12 bytes and what each looks along, and six of 2.
    assert_eq!(
        (once.drawn, once.vertices, once.geometry_bytes),
        (4, 4, 108)
    );
    let mut twice = Glb::plate();
    twice.add("nodes", json!({ "mesh": 0 }));
    let twice = facts(&twice);
    assert_eq!(
        (twice.drawn, twice.vertices, twice.geometry_bytes),
        (8, 8, 108)
    );
    let undrawn = facts(&with(&Glb::plate(), "/nodes/0", json!({})));
    assert_eq!((undrawn.drawn, undrawn.vertices), (0, 4));
    // By the way its six points are joined.
    let ways = [6, 6, 6, 6, 4, 8, 8];
    for (mode, drawn) in ways.into_iter().enumerate() {
        let file = with(&Glb::plate(), "/meshes/0/primitives/0/mode", json!(mode));
        assert_eq!(facts(&file).drawn, drawn, "{mode}");
    }
    let mut points = Glb::plate();
    points.json["meshes"][0]["primitives"][0]
        .as_object_mut()
        .unwrap()
        .remove("indices");
    points.json["meshes"][0]["primitives"][0]["mode"] = json!(0);
    points.add("nodes", json!({ "mesh": 0 }));
    assert_eq!(facts(&points).drawn, 8);
    let mut few = Glb::plate();
    let one = few.shorts("SCALAR", &[0]);
    let few = with(&few, "/meshes/0/primitives/0/indices", json!(one));
    for mode in [4, 5, 6] {
        let file = with(&few, "/meshes/0/primitives/0/mode", json!(mode));
        assert_eq!(facts(&file).drawn, 0);
    }
}

#[test]
fn a_model_is_put_together_as_gltf_says() {
    let whole = Glb::plate();
    let attributes = "/meshes/0/primitives/0/attributes";
    each_refused(
        "asset_malformed",
        &whole,
        &[
            ("/nodes", json!({})),
            ("/nodes", json!([0])),
            ("/nodes/0/mesh", json!(1)),
            ("/nodes/0/mesh", json!(-1)),
            ("/nodes/0/mesh", json!(0.5)),
            ("/nodes/0/mesh", json!(null)),
            ("/nodes/0/name", json!(7)),
            ("/nodes/0/children", json!([1])),
            ("/nodes/0/matrix", json!([1, 0, 0])),
            ("/nodes/0/rotation", json!([0, 0, 0, 1.5])),
            ("/nodes/0/scale", json!([1, 1, "1"])),
            ("/nodes/0/weights", json!([1])),
            ("/meshes/0/primitives", json!([])),
            ("/meshes/0/primitives/0/mode", json!(7)),
            ("/meshes/0/primitives/0/material", json!(0)),
            // An order is of whole numbers, one after the other.
            ("/meshes/0/primitives/0/indices", json!(0)),
            ("/meshes/0/primitives/0/indices", json!(3)),
            (attributes, json!({ "POSITION": 2 })),
            (attributes, json!({ "POSITION": 0, "NORMAL": 2 })),
            (attributes, json!({ "POSITION": 0, "TANGENT": 1 })),
            (attributes, json!({ "POSITION": 0, "TEXCOORD_7": 1 })),
            (attributes, json!({ "POSITION": 0, "_OWN": 2 })),
            (attributes, json!({ "POSITION": 0, "_OWN": 9 })),
            ("/accessors/0/type", json!("VEC5")),
            ("/accessors/0/type", json!("constructor")),
            ("/accessors/0/componentType", json!(5124)),
            ("/accessors/0/count", json!(-4)),
            ("/accessors/0/count", json!("4")),
            ("/accessors/0/normalized", json!(1)),
            ("/accessors/0/bufferView", json!(3)),
            ("/bufferViews/0/buffer", json!(1)),
            ("/bufferViews/0/byteStride", json!(8)),
            ("/bufferViews/0/byteStride", json!(14)),
            ("/bufferViews/0/byteStride", json!(256)),
            ("/scene", json!(1)),
            ("/scenes/0/nodes", json!([1])),
            ("/extensionsUsed", json!([1])),
            ("/materials", json!([{ "alphaMode": "GLASS" }])),
            ("/materials", json!([{ "doubleSided": 1 }])),
            ("/materials", json!([{ "name": 1 }])),
            ("/materials", json!([{ "emissiveFactor": [0, 0, 1.01] }])),
            ("/materials", json!([{ "normalTexture": { "index": 0 } }])),
            (
                "/materials",
                json!([{ "pbrMetallicRoughness": { "metallicFactor": 2 } }]),
            ),
            (
                "/materials",
                json!([{ "pbrMetallicRoughness": { "baseColorFactor": [1, 1, 1] } }]),
            ),
            ("/textures", json!([{ "source": 0 }])),
            ("/textures", json!([{ "sampler": 0 }])),
            ("/samplers", json!([{ "wrapS": "REPEAT" }])),
            ("/images", json!([{}])),
        ],
    );
    // Its pieces morph between as many shapes, none of them left out.
    let piece = whole.json["meshes"][0]["primitives"][0].clone();
    for (shapes, found) in [
        ([1, 1], "none"),
        ([0, 0], "none"),
        ([1, 0], "asset_malformed"),
        ([0, 1], "asset_malformed"),
        ([1, 2], "asset_malformed"),
    ] {
        let pieces = shapes.map(|count| {
            let mut piece = piece.clone();
            if count > 0 {
                piece["targets"] = json!(vec![json!({ "POSITION": 1 }); count]);
            }
            piece
        });
        let file = with(&whole, "/meshes/0/primitives", json!(pieces));
        assert_eq!(reason(&file.done()), found, "{shapes:?}");
    }
    // Joints and weights each say which set they are, by its number.
    for set in ["", "_", "_x", "_00", "_01", "_+1", "_-1"] {
        let mut file = skinned();
        let attributes = &mut file.json["meshes"][0]["primitives"][0]["attributes"];
        attributes[format!("JOINTS{set}")] = attributes["JOINTS_0"].clone();
        attributes[format!("WEIGHTS{set}")] = attributes["WEIGHTS_0"].clone();
        assert_eq!(reason(&file.done()), "asset_malformed", "{set}");
    }
    each_taken(
        &whole,
        &[
            // A whole number may be written with a fraction of nothing.
            ("/nodes/0/mesh", json!(0.0)),
            ("/accessors/2/count", json!(6.0)),
            (
                attributes,
                json!({ "POSITION": 0, "_OWN": 1, "TEMPERATURE": 1 }),
            ),
            (
                attributes,
                json!({ "POSITION": 0, "constructor": 1, "toString": 1 }),
            ),
            (
                "/materials",
                json!([{ "alphaMode": "MASK", "alphaCutoff": 2 }]),
            ),
            ("/extras", json!({ "anything": [null, true, "at all"] })),
        ],
    );
    for (version, found) in [("2.0", "none"), ("2.1", "asset_version_unknown")] {
        let file = with(&whole, "/asset/version", json!(version));
        assert_eq!(reason(&file.done()), found);
    }
    assert_eq!(
        reason(&with(&whole, "/asset", json!(2)).done()),
        "asset_malformed"
    );
    for text in [b"{}".as_slice(), b"[]", b"7"] {
        assert_eq!(reason(&container(2, text, &[])), "asset_malformed");
    }
}

#[test]
fn a_file_holds_all_it_names_and_names_nothing_else() {
    let whole = Glb::plate();
    let length = whole.beside.len();
    each_refused(
        "asset_data_beyond",
        &whole,
        &[
            ("/buffers", json!([{ "byteLength": length + 4 }])),
            ("/bufferViews/2/byteLength", json!(13)),
            ("/bufferViews/2/byteOffset", json!(length)),
            ("/bufferViews/2/byteOffset", json!((1_u64 << 53) - 1)),
            ("/accessors/0/count", json!(5)),
            ("/accessors/0/count", json!(3_000_000)),
            ("/accessors/0/byteOffset", json!(1)),
            ("/accessors/0/byteOffset", json!((1_u64 << 53) - 1)),
        ],
    );
    each_refused(
        "asset_data_elsewhere",
        &whole,
        &[
            (
                "/buffers",
                json!([{ "byteLength": length }, { "byteLength": 0 }]),
            ),
            (
                "/buffers",
                json!([{ "byteLength": length, "uri": "plate.bin" }]),
            ),
            ("/buffers", json!([{ "byteLength": length, "uri": null }])),
            (
                "/images",
                json!([{ "uri": "https://elsewhere.example/a.png" }]),
            ),
            (
                "/images",
                json!([{ "uri": "data:image/png;base64,", "bufferView": 0 }]),
            ),
        ],
    );
    // A buffer may be shorter than its chunk, which ends on a fourth byte.
    let mut odd = Glb::plate();
    odd.view(&[1]);
    assert_eq!(odd.done().len() % 4, 0);
    assert_eq!(reason(&odd.done()), "none");
    // Elements that are apart, one within the other's gaps, up to the last.
    let mut apart = Glb::empty();
    let points: Vec<u8> = [0_f32, 0., 0., 7., 1., 0., 0., 7., 0., 1., 0.]
        .iter()
        .flat_map(|it| it.to_le_bytes())
        .collect();
    apart.view(&points);
    apart.json["bufferViews"][0]["byteStride"] = json!(16);
    let spaced = json!({ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" });
    apart.add("accessors", spaced);
    let primitive = json!({ "attributes": { "POSITION": 0 } });
    apart.add("meshes", json!({ "primitives": [primitive] }));
    apart.add("nodes", json!({ "mesh": 0 }));
    assert_eq!(axes(&facts(&apart)), [[0; 3], [1_000_000, 1_000_000, 0]]);
    each_refused(
        "asset_data_beyond",
        &apart,
        &[("/accessors/0/count", json!(4))],
    );
}

/// A screen lays the shapes of a primitive out for that alone, so naming one
/// accessor for many of them saves it nothing.
#[test]
fn a_shape_counts_for_every_primitive_that_morphs_to_it() {
    let bytes = |file: &Glb| facts(file).geometry_bytes;
    let (points, texels, plate) = (4 * 12, 4 * 16, bytes(&Glb::plate()));
    let morphs = |targets: Value| {
        let mut file = Glb::plate();
        let up = file.floats("VEC3", &[0., 0., 1.].repeat(4));
        assert_eq!(up, 3);
        file.json["meshes"][0]["primitives"][0]["targets"] = targets;
        file
    };
    for (targets, shapes) in [
        // One that nothing names counts as it is, and so does one that no
        // screen draws by.
        (json!([]), points),
        (json!([{ "TANGENT": 3 }]), points),
        (json!([{ "POSITION": 3 }]), texels),
        (
            json!([{ "POSITION": 3 }, { "POSITION": 3 }, { "POSITION": 3 }]),
            3 * texels,
        ),
        // As soon as one of them says something, all of them have it, and one
        // that turns points has places for them besides.
        (json!([{ "POSITION": 3, "NORMAL": 3 }, {}]), 4 * texels),
        (json!([{ "NORMAL": 3 }]), 2 * texels),
        // What is named besides is held besides.
        (json!([{ "POSITION": 1 }]), points + texels),
    ] {
        assert_eq!(bytes(&morphs(targets.clone())), plate + shapes, "{targets}");
    }
    let mut twice = morphs(json!([{ "POSITION": 3 }]));
    let primitives = twice.json["meshes"][0]["primitives"].as_array_mut();
    let primitives = primitives.unwrap();
    primitives.push(primitives[0].clone());
    assert_eq!(bytes(&twice), plate + 2 * texels);
    // A small file is refused for what it would take, before any of it is
    // worked out: 128 shapes of 100,000 points, that are one accessor.
    let mut heavy = Glb::empty();
    let one = heavy.zeros(5126, "VEC3", 100_000);
    let targets = vec![json!({ "POSITION": one }); 128];
    let primitive = json!({ "attributes": { "POSITION": one }, "mode": 0, "targets": targets });
    heavy.add("meshes", json!({ "primitives": [primitive] }));
    heavy.add("nodes", json!({ "mesh": 0 }));
    assert_eq!(reason(&heavy.done()), "asset_geometry_memory");
}

/// A picture counts once for each way it is read, in which a screen makes a
/// texture of its own of it, and once where nothing is drawn with it.
#[test]
fn a_picture_counts_once_for_each_way_it_is_read() {
    let mut whole = Glb::plate();
    whole.picture(&png(3, 2, [0; 3]));
    whole.picture(&Ktx2::basis().done());
    let basis = json!({ "KHR_texture_basisu": { "source": 1 } });
    whole.json["textures"] = json!([
        { "source": 0 }, { "source": 0, "sampler": 0 }, { "source": 0, "sampler": 1 },
        { "source": 0, "extensions": basis },
    ]);
    whole.json["samplers"] = json!([
        { "magFilter": 9729, "minFilter": 9987, "wrapS": 10497, "wrapT": 7 },
        { "wrapT": 33071 },
    ]);
    let colour =
        |index: u32| json!({ "pbrMetallicRoughness": { "baseColorTexture": { "index": index } } });
    let more = |of: Value, name: &str, value: Value| {
        let mut of = of;
        of[name] = value;
        of
    };
    let unlit = json!({ "KHR_materials_unlit": {} });
    let coated = json!({ "KHR_materials_clearcoat": { "clearcoatTexture": { "index": 2 } } });
    let third = json!({ "index": 2, "texCoord": 1, "extensions": { "KHR_texture_transform": { "texCoord": 4 } } });
    let (png, basis) = (32, 16);
    for (materials, png_times, basis_times) in [
        (json!([]), 1, 1),
        (json!([colour(0), colour(0)]), 1, 1),
        // Alike, though one says so and the other nothing.
        (json!([colour(0), colour(1)]), 1, 1),
        (json!([colour(0), colour(2)]), 2, 1),
        (
            json!([more(colour(0), "normalTexture", json!({ "index": 0 }))]),
            2,
            1,
        ),
        (
            json!([more(colour(0), "emissiveTexture", json!({ "index": 0 }))]),
            1,
            1,
        ),
        (json!([more(colour(0), "extensions", coated)]), 2, 1),
        // What nothing lights is drawn by its colour alone, and nothing is by
        // a fifth set of places.
        (
            json!([more(
                more(colour(0), "normalTexture", json!({ "index": 2 })),
                "extensions",
                unlit
            )]),
            1,
            1,
        ),
        (json!([more(colour(0), "normalTexture", third)]), 1, 1),
        // The picture its extension names is the one that is shown.
        (
            json!([more(colour(3), "normalTexture", json!({ "index": 3 }))]),
            1,
            2,
        ),
    ] {
        let found = taken(&with(&whole, "/materials", materials.clone()).done());
        let expected = png * png_times + basis * basis_times;
        assert_eq!(found.texture_bytes, expected, "{materials}");
    }
    // One that says its colours are linear is read alike as either.
    let mut linear = Ktx2::basis().done();
    let transfer = 80 + 24 + 14;
    assert_eq!(linear[transfer], 2);
    linear[transfer] = 1;
    let mut file = Glb::plate();
    file.picture(&linear);
    file.add("textures", json!({ "source": 0 }));
    file.add(
        "materials",
        more(colour(0), "normalTexture", json!({ "index": 0 })),
    );
    assert_eq!(taken(&file.done()).texture_bytes, basis);
}

#[test]
fn an_element_is_as_long_as_its_numbers_and_a_column_ends_on_a_fourth_byte() {
    for (kind, shape, bytes) in [
        (5120, "SCALAR", 1),
        (5121, "VEC3", 3),
        (5122, "VEC2", 4),
        (5123, "VEC3", 6),
        (5125, "VEC4", 16),
        (5126, "SCALAR", 4),
        (5121, "MAT2", 8),
        (5123, "MAT2", 8),
        (5126, "MAT2", 16),
        (5121, "MAT3", 12),
        (5123, "MAT3", 24),
        (5126, "MAT3", 36),
        (5121, "MAT4", 16),
        (5126, "MAT4", 64),
    ] {
        let of = |held: usize| {
            let mut file = Glb::empty();
            let view = file.view(&vec![0; held]);
            let said =
                json!({ "bufferView": view, "componentType": kind, "count": 2, "type": shape });
            file.add("accessors", said);
            file
        };
        assert_eq!(facts(&of(2 * bytes)).geometry_bytes, 2 * bytes as u64);
        let short = reason(&of(2 * bytes - 1).done());
        assert_eq!(short, "asset_data_beyond", "{shape} of {kind}");
    }
}

#[test]
fn a_container_is_one_description_and_at_most_one_chunk_beside_it() {
    let whole = Glb::plate().done();
    let mut longer = whole.clone();
    longer.extend(b"\0\0\0\0BIN\0");
    assert_eq!(reason(&longer), "asset_container_broken");
    let size = u32::try_from(longer.len()).unwrap();
    longer[8..12].copy_from_slice(&size.to_le_bytes());
    assert_eq!(reason(&longer), "asset_container_broken");
    let text = u32::from_le_bytes(whole[12..16].try_into().unwrap()) as usize;
    for (at, byte) in [
        (8, 0),
        (12, whole[12] + 1),
        (15, 0xff),
        (16, b'X'),
        (24 + text, b'X'),
    ] {
        let mut broken = whole.clone();
        broken[at] = byte;
        assert_eq!(reason(&broken), "asset_container_broken", "{at}");
    }
    for length in 4..whole.len() {
        assert_eq!(
            reason(&whole[..length]),
            "asset_container_broken",
            "{length}"
        );
    }
    // A description that ends on another byte than a fourth, and its file.
    let text = br#"{"asset":{"version":"2.0"}}"#;
    let mut odd = b"glTF\x02\0\0\0".to_vec();
    for number in [20 + text.len(), text.len()] {
        odd.extend(u32::try_from(number).unwrap().to_le_bytes());
    }
    odd.extend(b"JSON");
    odd.extend(text);
    assert_eq!(reason(&odd), "asset_container_broken");
    for text in [
        b"".as_slice(),
        b"{\"asset\":{\"version\":\"2.0\"}}\0",
        b"\xef\xbb\xbf{\"asset\":{\"version\":\"2.0\"}}",
        b"{\"asset\":{\"version\":\"2.0\",\"generator\":\"\xff\"}}",
        b"{\"asset\":{\"version\":\"2.0\",\"generator\":\"\\ud800\"}}",
        b"{\"asset\":{\"version\":\"2.0\",\"minVersion\":1e999}}",
        b"{\"asset\":{\"version\":\"2.0\"}} {}",
    ] {
        let found = reason(&container(2, text, &[]));
        assert_eq!(found, "asset_description_unreadable", "{text:?}");
    }
    // Members are in whatever order their writer has them, and one that is
    // given twice may be far from itself, or spelled another way.
    let said = |last: &str| {
        let text = format!(
            r#"{{"scene":0,"nodes":[{{"translation":[1,0,0],"name":"z","children":[]}}],"scenes":[{{"nodes":[0]}}],"asset":{{"version":"2.0","generator":"\u00e9"}}{last}}}"#
        );
        container(2, text.as_bytes(), &[])
    };
    assert_eq!(model(&said("")).facts.nodes, 1);
    assert_eq!(reason(&said(r#","meshes":7"#)), "asset_malformed");
    for last in [r#","nodes":[]"#, r#","\u006eodes":[]"#] {
        assert_eq!(reason(&said(last)), "asset_member_twice");
    }
    // Deeper than the reader of every wire goes, and than any stack does.
    for (levels, expected) in [
        (64, "asset_malformed"),
        (65, "asset_description_deep"),
        (200_000, "asset_description_deep"),
    ] {
        let deep = format!("{}{}", "[".repeat(levels), "]".repeat(levels));
        let found = reason(&container(2, deep.as_bytes(), &[]));
        assert_eq!(found, expected, "{levels}");
    }
}

#[test]
fn an_index_names_a_point_there_is() {
    let points = |count: usize| {
        let mut file = Glb::empty();
        file.zeros(5126, "VEC3", count as u64);
        file.add("nodes", json!({ "mesh": 0 }));
        file
    };
    let with_order = |mut file: Glb, order: usize| {
        let primitive = json!({ "attributes": { "POSITION": 0 }, "indices": order });
        file.add("meshes", json!({ "primitives": [primitive] }));
        reason(&file.done())
    };
    for (count, last, found) in [
        (4, 3, "none"),
        (4, 4, "asset_index_beyond"),
        (65_535, 65_534, "none"),
        // The most an index can be begins a strip anew, and is no point.
        (65_536, 65_535, "asset_index_beyond"),
        (70_000, 65_534, "none"),
    ] {
        let mut file = points(count);
        let order = file.shorts("SCALAR", &[0, 1, last]);
        assert_eq!(with_order(file, order), found, "{last} of {count}");
    }
    for (last, found) in [(254, "none"), (255, "asset_index_beyond")] {
        let mut file = points(300);
        let order = file.octets("SCALAR", &[0, 1, last]);
        assert_eq!(with_order(file, order), found);
    }
    // Of no points, none is one.
    let mut none = points(0);
    let order = none.zeros(5121, "SCALAR", 3);
    assert_eq!(with_order(none, order), "asset_index_beyond");
    let mut none = points(0);
    let order = none.zeros(5121, "SCALAR", 0);
    assert_eq!(with_order(none, order), "none");
}

#[test]
fn some_of_a_list_may_stand_in_the_place_of_others() {
    // The second and the fourth point are elsewhere.
    let patched = |places: &[u16], values: &[f32]| {
        let mut file = Glb::plate();
        let count = places.len();
        file.shorts("SCALAR", places);
        file.floats("VEC3", values);
        file.json["accessors"].as_array_mut().unwrap().truncate(3);
        file.json["accessors"][0]["sparse"] = json!({
            "count": count,
            "indices": { "bufferView": 3, "componentType": 5123 },
            "values": { "bufferView": 4 },
        });
        file
    };
    let moved = [2., 0., 0., 0., 3., 0.];
    let whole = patched(&[1, 3], &moved);
    assert_eq!(axes(&facts(&whole)), [[0; 3], [2_000_000, 3_000_000, 0]]);
    let mut zeros = whole.clone();
    let accessor = zeros.json["accessors"][0].as_object_mut().unwrap();
    accessor.remove("bufferView");
    assert_eq!(axes(&facts(&zeros)), [[0; 3], [2_000_000, 3_000_000, 0]]);
    // What it stands for is not read, and what stands there is.
    let mut hidden = whole.clone();
    hidden.beside[12..16].copy_from_slice(&f32::NAN.to_le_bytes());
    assert_eq!(reason(&hidden.done()), "none");
    let seen = patched(&[1, 3], &[2., 0., 0., 0., f32::INFINITY, 0.]);
    assert_eq!(reason(&seen.done()), "asset_number_endless");

    assert_eq!(
        reason(&patched(&[1, 4], &moved).done()),
        "asset_index_beyond"
    );
    assert_eq!(reason(&patched(&[3, 1], &moved).done()), "asset_malformed");
    assert_eq!(reason(&patched(&[1, 1], &moved).done()), "asset_malformed");
    let sparse = "/accessors/0/sparse";
    each_refused(
        "asset_malformed",
        &whole,
        &[
            (sparse, json!(2)),
            ("/accessors/0/sparse/count", json!(5)),
            ("/accessors/0/sparse/indices/componentType", json!(5126)),
            ("/accessors/0/sparse/indices/bufferView", json!(5)),
            ("/accessors/0/sparse/values", json!({})),
        ],
    );
    each_refused(
        "asset_data_beyond",
        &whole,
        &[
            ("/accessors/0/sparse/count", json!(3)),
            ("/accessors/0/sparse/indices/byteOffset", json!(1)),
            ("/accessors/0/sparse/values/bufferView", json!(3)),
        ],
    );
    each_taken(&whole, &[("/accessors/0/sparse/count", json!(0))]);
}

#[test]
fn every_fraction_in_a_file_is_finite() {
    for endless in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY] {
        // Where a point is, where another looks, and one nothing draws.
        for at in [44, 48] {
            let mut file = Glb::plate();
            file.beside[at..at + 4].copy_from_slice(&endless.to_le_bytes());
            assert_eq!(reason(&file.done()), "asset_number_endless");
        }
        let mut file = Glb::plate();
        file.floats("SCALAR", &[endless]);
        assert_eq!(reason(&file.done()), "asset_number_endless");
    }
    // The bytes of a fraction that is none, as a whole number.
    let mut file = Glb::plate();
    file.shorts("SCALAR", &[0xffff; 2]);
    assert_eq!(reason(&file.done()), "none");
}

#[test]
fn a_tree_has_no_ring_and_nothing_under_two() {
    let nodes = |under: Value| {
        let mut file = Glb::empty();
        let nodes = under.as_array().unwrap().iter();
        file.json["nodes"] = nodes.map(|it| json!({ "children": it })).collect();
        reason(&file.done())
    };
    assert_eq!(nodes(json!([[1, 2], [3], [], []])), "none");
    assert_eq!(nodes(json!([[], [0], [1], [2]])), "none");
    for under in [
        json!([[0]]),
        json!([[1], [0]]),
        json!([[], [2], [3], [1]]),
        json!([[2], [2], []]),
        json!([[1, 1], []]),
    ] {
        assert_eq!(nodes(under.clone()), "asset_not_a_tree", "{under}");
    }
}

#[test]
fn a_model_is_within_ten_kilometres() {
    let at = |x: Value| {
        let mut file = Glb::empty();
        file.floats("VEC3", &[0.; 3]);
        let primitive = json!({ "attributes": { "POSITION": 0 }, "mode": 0 });
        file.add("meshes", json!({ "primitives": [primitive] }));
        file.add("nodes", json!({ "mesh": 0, "translation": [x, 0, 0] }));
        file
    };
    for metres in [10_000, -10_000] {
        let corners = axes(&facts(&at(json!(metres))));
        assert_eq!(corners, [[metres * 1_000_000, 0, 0]; 2]);
        let past = at(json!(f64::from(metres as i32) * 1.000_000_001));
        assert_eq!(reason(&past.done()), "asset_too_wide");
    }
    // Two that are each a number, and come to none together.
    let mut far = at(json!(1e308));
    far.add(
        "nodes",
        json!({ "children": [0], "translation": [1e308, 0, 0] }),
    );
    assert_eq!(reason(&far.done()), "asset_too_wide");
    // A place that is no number at all is within no bound, and past none.
    let mut lost = at(json!(0));
    lost.json["nodes"][0]["scale"] = json!([1e308, 1, 1]);
    lost.add("nodes", json!({ "children": [0], "scale": [1e308, 1, 1] }));
    assert_eq!(reason(&lost.done()), "asset_too_wide");
}

#[test]
fn a_movement_has_a_value_for_every_time() {
    let whole = moving();
    let mut turning = whole.clone();
    let turns = turning.shorts("VEC4", &[0, 0, 0, 65_535].repeat(2));
    turning.json["accessors"][turns]["normalized"] = json!(true);
    turning.json["animations"][0]["channels"][0]["target"]["path"] = json!("rotation");
    turning.json["animations"][0]["samplers"][0]["output"] = json!(turns);
    assert_eq!(reason(&turning.done()), "none");
    turning.json["accessors"][turns]["normalized"] = json!(false);
    assert_eq!(reason(&turning.done()), "asset_malformed");

    let target = "/animations/0/channels/0/target";
    each_refused(
        "asset_malformed",
        &whole,
        &[
            ("/animations/0/channels", json!([])),
            ("/animations/0/samplers", json!([])),
            ("/animations/0/channels/0/sampler", json!(1)),
            (target, json!({ "node": 1, "path": "translation" })),
            (target, json!({ "node": 0 })),
            (target, json!({ "node": 0, "path": "constructor" })),
            // As many values as times, and of the form of what they move.
            (target, json!({ "node": 0, "path": "rotation" })),
            (target, json!({ "node": 0, "path": "weights" })),
            ("/animations/0/samplers/0/input", json!(0)),
            ("/animations/0/samplers/0/output", json!(0)),
            ("/animations/0/samplers/0/output", json!(99)),
            (
                "/animations/0/samplers/0/interpolation",
                json!("CUBICSPLINE"),
            ),
            ("/animations/0/samplers/0/interpolation", json!("BOUNCE")),
            ("/animations/1/samplers/0/interpolation", json!("LINEAR")),
            ("/animations/0/name", json!(1)),
        ],
    );
    // What an extension there is none of moves is left where it is.
    let pointer = json!({ "path": "pointer", "extensions": {
        "KHR_animation_pointer": { "pointer": "/materials/0" },
    } });
    each_taken(
        &whole,
        &[
            (target, pointer),
            (target, json!({ "node": 0, "path": "scale" })),
            ("/animations/0/samplers/0/interpolation", json!("STEP")),
        ],
    );
}

#[test]
fn an_extension_is_known_required_or_ignored() {
    let whole = Glb::plate();
    for name in super::material::EXTENSIONS {
        each_taken(&whole, &[("/extensionsRequired", json!([name]))]);
    }
    // None is taken for looking like one that is.
    let others = [
        "KHR_mesh_quantization",
        "EXT_meshopt_compression",
        "KHR_materials_volume",
        "KHR_materials_",
        "vrm",
        "",
    ];
    for name in others {
        each_refused(
            "asset_extension_needed",
            &whole,
            &[("/extensionsRequired", json!(["KHR_materials_unlit", name]))],
        );
        // One that is only used says nothing here, whatever it says.
        let mut used = with(&whole, "/extensionsUsed", json!([name]));
        used.json["extensions"] = json!({ name: "anything" });
        used.json["nodes"][0]["extensions"] = json!({ name: { "source": 99 } });
        used.json["materials"] = json!([{ "extensions": { name: 7 } }]);
        assert_eq!(reason(&used.done()), "none", "{name}");
    }
    each_refused(
        "asset_malformed",
        &whole,
        &[("/extensionsRequired", json!([1]))],
    );
}

#[test]
fn a_known_extension_is_held_to_its_rules_wherever_it_is() {
    let mut whole = Glb::plate();
    whole.picture(&png(1, 1, [0; 3]));
    whole.picture(&Ktx2::basis().done());
    whole.add("textures", json!({ "source": 0 }));
    let material = |name: &str, said: Value| {
        with(
            &whole,
            "/materials",
            json!([{ "extensions": { name: said } }]),
        )
    };
    let texture = json!({ "index": 0 });
    let none = json!({ "index": 1 });
    #[rustfmt::skip]
    let cases = [
        ("KHR_materials_unlit", json!({}), json!([])),
        ("KHR_materials_emissive_strength", json!({ "emissiveStrength": 40 }), json!({ "emissiveStrength": -1 })),
        ("KHR_materials_ior", json!({ "ior": 0 }), json!({ "ior": 0.99 })),
        ("KHR_materials_ior", json!({ "ior": 1 }), json!({ "ior": -1 })),
        ("KHR_materials_specular", json!({ "specularFactor": 1 }), json!({ "specularFactor": 1.1 })),
        ("KHR_materials_specular", json!({ "specularColorFactor": [9, 0, 0] }), json!({ "specularColorFactor": [-1, 0, 0] })),
        ("KHR_materials_specular", json!({ "specularTexture": texture }), json!({ "specularTexture": none })),
        ("KHR_materials_clearcoat", json!({ "clearcoatFactor": 0 }), json!({ "clearcoatFactor": "0" })),
        ("KHR_materials_clearcoat", json!({ "clearcoatNormalTexture": texture }), json!({ "clearcoatNormalTexture": none })),
        ("KHR_materials_sheen", json!({ "sheenColorFactor": [1, 1, 1] }), json!({ "sheenColorFactor": [1, 1, 2] })),
        ("KHR_materials_transmission", json!({ "transmissionFactor": 0.5 }), json!({ "transmissionFactor": 5 })),
        ("VRMC_materials_mtoon", json!({ "shadeColorFactor": [1, 1, 1] }), json!({ "shadeColorFactor": [1, 1] })),
        ("VRMC_materials_mtoon", json!({ "shadingToonyFactor": 0 }), json!({ "shadingToonyFactor": -0.5 })),
        ("VRMC_materials_mtoon", json!({ "renderQueueOffsetNumber": -9 }), json!({ "renderQueueOffsetNumber": 10 })),
        ("VRMC_materials_mtoon", json!({ "transparentWithZWrite": true }), json!({ "transparentWithZWrite": "true" })),
        ("VRMC_materials_mtoon", json!({ "outlineWidthMode": "none" }), json!({ "outlineWidthMode": "wide" })),
        ("VRMC_materials_mtoon", json!({ "matcapTexture": texture }), json!({ "matcapTexture": none })),
    ];
    for (name, right, wrong) in cases {
        assert_eq!(
            reason(&material(name, right.clone()).done()),
            "none",
            "{right}"
        );
        let found = reason(&material(name, wrong.clone()).done());
        assert_eq!(found, "asset_extension_broken", "{wrong}");
    }

    let occluded = |strength: f64| {
        let info = json!({ "index": 0, "strength": strength });
        reason(&with(&whole, "/materials", json!([{ "occlusionTexture": info }])).done())
    };
    assert_eq!(occluded(1.0), "none");
    assert_eq!(occluded(1.5), "asset_malformed");
    let laid = |said: Value| {
        let info = json!({ "index": 0, "extensions": { "KHR_texture_transform": said } });
        reason(&with(&whole, "/materials", json!([{ "normalTexture": info }])).done())
    };
    assert_eq!(
        laid(json!({ "offset": [0, -3], "rotation": 9, "texCoord": 1 })),
        "none"
    );
    for wrong in [
        json!({ "offset": [0] }),
        json!({ "rotation": "9" }),
        json!({ "texCoord": -1 }),
    ] {
        assert_eq!(laid(wrong), "asset_extension_broken");
    }
    // What the texture extension names is a KTX2 picture the file has.
    let basis = |source: u32| {
        let texture =
            json!({ "source": 0, "extensions": { "KHR_texture_basisu": { "source": source } } });
        reason(&with(&whole, "/textures", json!([texture])).done())
    };
    assert_eq!(basis(1), "none");
    assert_eq!(basis(0), "asset_extension_broken");
    assert_eq!(basis(2), "asset_extension_broken");
}

#[test]
fn an_avatar_names_only_what_its_file_has() {
    let whole = avatar();
    let (vrm, springs) = ("/extensions/VRMC_vrm", "/extensions/VRMC_springBone");
    let at = |of: &str, rest: &str| format!("{of}{rest}");
    let happy = "/expressions/preset/happy";
    let cases = [
        (at(vrm, "/meta/thumbnailImage"), json!(1)),
        (at(vrm, "/humanoid/humanBones/hips/node"), json!(3)),
        (at(vrm, "/humanoid/humanBones/hips"), json!({})),
        (at(vrm, "/firstPerson/meshAnnotations/0/node"), json!(3)),
        (
            at(vrm, "/lookAt/rangeMapHorizontalInner/inputMaxValue"),
            json!(181),
        ),
        (at(vrm, "/lookAt/offsetFromHeadBone"), json!([0, 0])),
        (
            at(vrm, &format!("{happy}/morphTargetBinds/0/index")),
            json!(1),
        ),
        // A node that draws nothing has no shapes.
        (
            at(vrm, &format!("{happy}/morphTargetBinds/0/node")),
            json!(1),
        ),
        (
            at(vrm, &format!("{happy}/materialColorBinds/0/material")),
            json!(1),
        ),
        (
            at(vrm, &format!("{happy}/materialColorBinds/0/targetValue")),
            json!([1]),
        ),
        (
            at(vrm, "/expressions/custom"),
            json!({ "wink": { "textureTransformBinds": [{}] } }),
        ),
        (at(springs, "/colliders/0/node"), json!(3)),
        (at(springs, "/colliders/0/shape/sphere/radius"), json!(-1)),
        (at(springs, "/colliderGroups/0/colliders"), json!([1])),
        (at(springs, "/springs/0/colliderGroups"), json!([1])),
        (at(springs, "/springs/0/center"), json!(3)),
        (at(springs, "/springs/0/joints/0/node"), json!(3)),
        (at(springs, "/springs/0/joints/0/dragForce"), json!(1.5)),
    ];
    let cases: Vec<_> = cases
        .iter()
        .map(|(at, value)| (at.as_str(), value.clone()))
        .collect();
    each_refused("asset_extension_broken", &whole, &cases);
    let roll = "/nodes/2/extensions/VRMC_node_constraint/constraint/roll";
    each_refused(
        "asset_extension_broken",
        &whole,
        &[
            (roll, json!({ "source": 3, "rollAxis": "X" })),
            (roll, json!({ "source": 1, "rollAxis": "W" })),
            (roll, json!({ "source": 1, "rollAxis": "X", "weight": 2 })),
            (roll, json!({ "rollAxis": "X" })),
        ],
    );

    let older = older_avatar();
    let swings = "/extensions/VRM/secondaryAnimation";
    let cases = [
        ("/extensions/VRM/meta/texture".to_owned(), json!(1)),
        (
            "/extensions/VRM/humanoid/humanBones/0/node".to_owned(),
            json!(-1),
        ),
        (
            "/extensions/VRM/firstPerson/firstPersonBone".to_owned(),
            json!(3),
        ),
        (
            "/extensions/VRM/firstPerson/firstPersonBoneOffset/x".to_owned(),
            json!("0"),
        ),
        (
            "/extensions/VRM/firstPerson/meshAnnotations/0/mesh".to_owned(),
            json!(1),
        ),
        (
            "/extensions/VRM/blendShapeMaster/blendShapeGroups/0/binds/0/weight".to_owned(),
            json!(101),
        ),
        (
            "/extensions/VRM/materialProperties/0/textureProperties/_MainTex".to_owned(),
            json!(1),
        ),
        (
            "/extensions/VRM/materialProperties/0/vectorProperties/_Color".to_owned(),
            json!(["1"]),
        ),
        (at(swings, "/boneGroups/0/bones"), json!([3])),
        (at(swings, "/boneGroups/0/center"), json!(-2)),
        (at(swings, "/boneGroups/0/colliderGroups"), json!([1])),
        (at(swings, "/colliderGroups/0/node"), json!(3)),
        (at(swings, "/colliderGroups/0/colliders"), json!([1])),
    ];
    let cases: Vec<_> = cases
        .iter()
        .map(|(at, value)| (at.as_str(), value.clone()))
        .collect();
    each_refused("asset_extension_broken", &older, &cases);
    // What swings counts alike in either form, and in both at once.
    let many = |count: usize, one: Value| Value::Array(vec![one; count]);
    let spring = json!({ "bones": [] });
    let group = |count: usize| json!([{ "node": 1, "colliders": many(count, json!({})) }]);
    let (springs, colliders) = (at(swings, "/boneGroups"), at(swings, "/colliderGroups"));
    each_taken(
        &older,
        &[
            (&springs, many(256, spring.clone())),
            (&colliders, group(256)),
        ],
    );
    each_refused(
        "asset_springs",
        &older,
        &[(&springs, many(257, spring.clone()))],
    );
    each_refused("asset_colliders", &older, &[(&colliders, group(257))]);
    let mut both = with(&older, &springs, many(256, spring));
    both.json["extensions"]["VRMC_springBone"] = json!({ "springs": [{ "joints": [] }] });
    assert_eq!(reason(&both.done()), "asset_springs");
    // A face that asks for a shape its mesh has lost is drawn without it.
    let bind = "/extensions/VRM/blendShapeMaster/blendShapeGroups/0/binds/0/index";
    each_taken(&older, &[(bind, json!(40)), (bind, json!(-1))]);
}

#[test]
fn a_picture_is_known_by_its_header_and_no_header_is_read_in_part() {
    for bytes in [png(3, 2, [0; 3]), jpeg(), webp()] {
        let edges = taken(&bytes).edges;
        // Each is read up to its size, and a jpeg's comes after two others.
        let needs = (0..bytes.len()).find(|length| inspect(&bytes[..*length]).is_ok());
        let needs = needs.unwrap_or(bytes.len());
        assert!((30..=89).contains(&needs), "{needs}");
        assert_eq!(taken(&bytes[..needs]).edges, edges);
    }
    let none = [
        png_header(0, 1),
        png_header(1, 0),
        b"\x89PNG\r\n\x1a\n\0\0\0\x0dIDAT".to_vec(),
        // A jpeg whose pixels come before any frame said how large it is.
        b"\xff\xd8\xff\xda\0\x04\0\0\xff\xc0\0\x0b\x08\0\x01\0\x01\x01\x01\x11\0".to_vec(),
        // A segment that is shorter than its own length.
        b"\xff\xd8\xff\xe0\0\0\xff\xe0\0\x01".to_vec(),
        b"RIFF\x0c\0\0\0WEBPALPH\0\0\0\0".to_vec(),
        // Not a frame that stands by itself.
        b"RIFF\x16\0\0\0WEBPVP8 \x0a\0\0\0\x11\0\0\x9d\x01\x2a\x01\0\x01\0".to_vec(),
    ];
    for bytes in none {
        assert_eq!(reason(&bytes), "asset_picture_unreadable", "{bytes:?}");
        let mut file = Glb::plate();
        file.picture(&bytes);
        assert_eq!(reason(&file.done()), "asset_picture_unreadable");
    }
    let lossy = b"RIFF\x16\0\0\0WEBPVP8 \x0a\0\0\0\x10\0\0\x9d\x01\x2a\x80\x42\xe0\x01";
    assert_eq!(taken(lossy).edges, Some((640, 480)));
    let extended = b"RIFF\x16\0\0\0WEBPVP8X\x0a\0\0\0\x10\0\0\0\xff\x07\0\0\0\0";
    assert_eq!(taken(extended).edges, Some((2_048, 1)));
    // A file's own word for what a picture is counts for nothing.
    let mut file = Glb::plate();
    file.picture(&jpeg());
    file.json["images"][0]["mimeType"] = json!("image/png");
    assert_eq!(facts(&file).max_texture_edge, 16);
    file.picture(b"GIF89a");
    assert_eq!(reason(&file.done()), "asset_picture_unreadable");
}

#[test]
fn a_texture_is_as_its_header_says_in_every_level() {
    let refused = |change: fn(&mut Ktx2)| {
        let mut file = Ktx2::uastc(16, 8, 5);
        change(&mut file);
        reason(&file.done())
    };
    assert_eq!(refused(|_| ()), "none");
    for flat in [
        |it: &mut Ktx2| it.depth = 1,
        |it: &mut Ktx2| it.layers = 1,
        |it: &mut Ktx2| it.faces = 0,
    ] {
        assert_eq!(refused(flat), "asset_texture_not_flat");
    }
    for edges in [
        |it: &mut Ktx2| it.edges = (0, 8),
        |it: &mut Ktx2| it.edges = (16, 0),
        |it: &mut Ktx2| it.edges = (16, 10),
    ] {
        assert_eq!(refused(edges), "asset_texture_edges");
    }
    assert_eq!(refused(|it| it.edges = (8_192, 8)), "asset_picture_edge");
    assert_eq!(refused(|it| it.levels.clear()), "asset_texture_levels");
    // Every pairing of a scheme and a colour model but three.
    for scheme in 0..5 {
        for model in [0, 1, 162, 163, 166, 167] {
            let mut file = Ktx2::uastc(4, 4, 1);
            let is_basis = (scheme, model) == (1, 163);
            if is_basis {
                file = Ktx2::basis();
            }
            (file.scheme, file.model) = (scheme, model);
            let is_one = is_basis || [(0, 166), (2, 166)].contains(&(scheme, model));
            let expected = if is_one {
                "none"
            } else {
                "asset_texture_encoding"
            };
            assert_eq!(reason(&file.done()), expected, "{scheme} {model}");
        }
    }
    let mut unshared = Ktx2::basis();
    unshared.shared.clear();
    assert_eq!(reason(&unshared.done()), "asset_texture_broken");
    let mut said = Ktx2::basis();
    said.levels[0].1 = 16;
    assert_eq!(reason(&said.done()), "asset_texture_level_size");
    // Plain, a level is as long as it unpacks to. Packed, it need not be.
    assert_eq!(
        refused(|it| it.levels[4].0.truncate(8)),
        "asset_texture_level_size"
    );
    let mut packed = Ktx2::zstd(16, 8, 5);
    packed.levels[4].0.truncate(8);
    assert_eq!(reason(&packed.done()), "none");
    packed.levels[4].1 = 8;
    assert_eq!(reason(&packed.done()), "asset_texture_level_size");

    let notes = |notes: &[(&'static str, &'static str)]| {
        let mut file = Ktx2::uastc(4, 4, 1);
        file.notes = notes.to_vec();
        reason(&file.done())
    };
    assert_eq!(notes(&[]), "none");
    assert_eq!(notes(&[("KTXorientation", "r")]), "asset_texture_turned");
    assert_eq!(notes(&[("KTXorientation", "rdi")]), "asset_texture_turned");
    assert_eq!(
        notes(&[("KTXorientation", "rd"), ("KTXorientation", "lu")]),
        "asset_texture_turned"
    );
    assert_eq!(notes(&[("ktxswizzle", "bgra"), ("KTXwriter", "")]), "none");
    assert_eq!(
        notes(&[("a", "b"), ("KTXswizzle", "rgb1")]),
        "asset_texture_swapped"
    );

    // Cut anywhere, it is broken: its last byte is its largest level's.
    let whole = Ktx2::uastc(16, 8, 5).done();
    for length in 12..whole.len() {
        assert_eq!(reason(&whole[..length]), "asset_texture_broken", "{length}");
    }
    // What says how it is encoded is one basic descriptor, as long as it says.
    let described = 80 + 24 * 5;
    for at in [described, described + 4, described + 6] {
        let mut other = whole.clone();
        other[at] ^= 1;
        assert_eq!(reason(&other), "asset_texture_broken", "{at}");
    }
    // It is of one sample, and of one more only where ETC1S has alpha.
    for (long, uastc, etc1s) in [
        (28, "asset_texture_broken", "asset_texture_broken"),
        (43, "asset_texture_broken", "asset_texture_broken"),
        (44, "none", "none"),
        (60, "asset_texture_broken", "none"),
    ] {
        for (mut file, found) in [
            (Ktx2::uastc(4, 4, 1), uastc),
            (Ktx2::zstd(4, 4, 1), uastc),
            (Ktx2::basis_with_alpha(), etc1s),
        ] {
            file.described = long;
            assert_eq!(reason(&file.done()), found, "{long}");
        }
    }
    // A note is a word, a nul and what is said of it.
    let mut unsaid = Ktx2::uastc(4, 4, 1);
    unsaid.notes = vec![("KTXwriter", "it")];
    let mut unsaid = unsaid.done();
    let word = unsaid.windows(9).position(|it| it == b"KTXwriter");
    let after = word.unwrap() + 9;
    unsaid[after] = b' ';
    assert_eq!(reason(&unsaid), "none", "its last byte is a nul too");
    unsaid[after + 3] = b' ';
    assert_eq!(reason(&unsaid), "asset_texture_broken");
    // Its header names places past any file.
    for at in [48, 52, 56, 60, 80, 88] {
        let mut far = whole.clone();
        far[at..at + 4].copy_from_slice(&[0xff; 4]);
        assert_eq!(reason(&far), "asset_texture_broken", "{at}");
    }
}

#[test]
fn tags_are_whole_or_they_are_nothing() {
    let is_whole = |faces: Value, runs: Value| {
        let mesh = json!({
            "extras": { "sculta_surfaces": faces },
            "primitives": [{ "extras": { "sculta_tri_surfaces": runs } }],
        });
        let text = mesh.to_string();
        tags_are_whole(&Json::read(text.as_bytes()).unwrap(), &[2])
    };
    let faces = || json!([{ "k": "plane" }, { "k": "cyl" }, { "k": "cone" }, { "k": "sphere" }, { "k": "torus" }]);
    for runs in [
        json!([[2, 1]]),
        json!([[1, 5], [1, -5]]),
        json!([[2, 0]]),
        json!([[2.0, -1.0]]),
    ] {
        assert!(is_whole(faces(), runs.clone()), "{runs}");
    }
    for runs in [
        json!([]),
        json!([[1, 1]]),
        json!([[2, 1], [1, 1]]),
        json!([[2, 1], [0, 1]]),
        json!([[2, 6]]),
        json!([[2, -6]]),
        json!([[2, 0.5]]),
        json!([[2]]),
        json!([[2, 1, 1]]),
        json!([2, 1]),
        json!([["2", 1]]),
        json!({}),
        json!([
            [9_007_199_254_740_991_u64, 1],
            [9_007_199_254_740_991_u64, 1]
        ]),
    ] {
        assert!(!is_whole(faces(), runs.clone()), "{runs}");
    }
    // It is asked of every primitive the mesh has, and of no other.
    let text = json!({ "extras": { "sculta_surfaces": [] }, "primitives": [] }).to_string();
    let bare = Json::read(text.as_bytes()).unwrap();
    assert!(tags_are_whole(&bare, &[]));
    assert!(!tags_are_whole(&bare, &[2]));
    let run = || json!([[2, 1]]);
    let most = |count: usize| Value::Array(vec![json!({ "k": "plane" }); count]);
    assert!(is_whole(most(65_535), run()));
    assert!(!is_whole(most(65_536), run()));
    for faces in [
        json!([{ "k": "nurbs" }]),
        json!([{ "k": "cylinder" }]),
        json!([{ "k": "constructor" }]),
        json!([{}]),
        json!(["plane"]),
        json!({ "k": "plane" }),
    ] {
        assert!(!is_whole(faces.clone(), run()), "{faces}");
    }

    let surfaces = |file: &Glb| facts(file).surfaces;
    assert!(!surfaces(&Glb::plate()));
    let whole = tagged(json!([[2, 1]]));
    assert!(surfaces(&whole));
    // One primitive that says nothing, and no tag of the file is read.
    let mut silent = whole.clone();
    let primitive = json!({ "attributes": { "POSITION": 0 }, "indices": 2 });
    let primitives = silent.json["meshes"][0]["primitives"].as_array_mut();
    primitives.unwrap().push(primitive.clone());
    assert!(!surfaces(&silent));
    // A mesh without tags may stand beside one with them, and one with
    // runs and no faces may not.
    let mut beside = whole.clone();
    beside.add("meshes", json!({ "primitives": [primitive] }));
    assert!(surfaces(&beside));
    beside.json["meshes"][1]["primitives"][0]["extras"] =
        json!({ "sculta_tri_surfaces": [[2, 0]] });
    assert!(!surfaces(&beside));
}

/// Files that are taken, as they are made once.
fn files() -> &'static [Vec<u8>] {
    static FILES: OnceLock<Vec<Vec<u8>>> = OnceLock::new();
    FILES.get_or_init(|| whole().into_iter().map(|(_, bytes)| bytes).collect())
}

fn models() -> &'static [Glb] {
    static MODELS: OnceLock<Vec<Glb>> = OnceLock::new();
    MODELS.get_or_init(|| {
        let tagged = tagged(json!([[1, 1], [1, -2]]));
        vec![tagged, skinned(), moving(), avatar(), older_avatar()]
    })
}

/// Inspects any bytes at all, and holds what is taken to every bound there
/// is of it.
fn holds(bytes: &[u8]) {
    let Ok(found) = inspect(bytes) else {
        return;
    };
    let most = |reason: &str| {
        let bound = BOUNDS
            .iter()
            .find(|it| it.refusal.reason.as_str() == reason);
        bound.unwrap().most
    };
    let edge = |(width, height): (u32, u32)| u64::from(width.max(height));
    assert!(bytes.len() as u64 <= most("asset_bytes"));
    assert!(found.edges.map_or(0, edge) <= most("asset_picture_edge"));
    assert!(found.texture_bytes <= most("asset_texture_memory"));
    let Some(Model {
        facts,
        parts,
        plays,
    }) = found.model
    else {
        return;
    };
    prima::op::Bounded::check(&facts).unwrap();
    for (is, reason) in [
        (facts.drawn, "asset_drawn"),
        (facts.vertices, "asset_vertices"),
        (facts.geometry_bytes, "asset_geometry_memory"),
        (facts.max_texture_edge, "asset_picture_edge"),
        (facts.nodes, "asset_nodes"),
        (facts.plays, "asset_movements"),
        (facts.joints, "asset_joints"),
        (facts.morphs, "asset_morphs"),
    ] {
        assert!(is <= most(reason), "{reason}");
    }
    assert_eq!(facts.parts, parts.len() as u64);
    assert!(plays.len() as u64 <= facts.plays);
    let names = parts
        .iter()
        .filter_map(|it| it.part_name.as_ref())
        .chain(&plays);
    assert!(names.map(String::len).sum::<usize>() as u64 <= most("asset_names_long"));
    for part in &parts {
        prima::op::Bounded::check(part).unwrap();
        assert!(part.node_index < facts.nodes);
    }
    for (low, high) in axes(&facts)[0].iter().zip(axes(&facts)[1]) {
        assert!(*low <= high);
    }
}

/// How many values there are in `value`, itself among them.
fn count(value: &Value) -> usize {
    1 + match value {
        Value::Array(items) => items.iter().map(count).sum(),
        Value::Object(members) => members.values().map(count).sum(),
        _ => 0,
    }
}

/// Puts `new` in the place of the value that is `at` places on.
fn replace(value: &mut Value, at: &mut usize, new: &Value) {
    if *at == 0 {
        *value = new.clone();
    }
    *at = at.wrapping_sub(1);
    match value {
        Value::Array(items) => items.iter_mut().for_each(|it| replace(it, at, new)),
        Value::Object(members) => members.values_mut().for_each(|it| replace(it, at, new)),
        _ => {}
    }
}

fn odd() -> impl Strategy<Value = Value> {
    let whole = prop_oneof![
        0..12_i64,
        Just(-1_i64),
        Just(255_i64),
        Just(65_535_i64),
        Just(3_000_000_i64),
        Just(u32::MAX.into()),
        Just((1_i64 << 53) - 1),
        Just(i64::MAX),
        Just(i64::MIN),
        5_120..5_127_i64,
    ];
    let fraction = prop_oneof![
        Just(4.0),
        Just(0.5),
        Just(-0.0),
        Just(1e308),
        Just(-1e308),
        Just(1e-320)
    ];
    let other = [
        json!(null),
        json!(true),
        json!([]),
        json!({}),
        json!(""),
        json!("MAT4"),
        json!("CUBICSPLINE"),
        json!([0, 1, 2, 3]),
        json!([[1, 1]]),
    ];
    prop_oneof![
        3 => whole.prop_map(Value::from),
        1 => fraction.prop_map(Value::from),
        1 => proptest::sample::select(other.to_vec()),
    ]
}

proptest! {
    #[test]
    fn no_bytes_end_it(
        kind in 0..6_usize,
        rest in proptest::collection::vec(any::<u8>(), 0..512),
    ) {
        let kinds: [&[u8]; 6] = [
            b"",
            b"glTF\x02\0\0\0",
            b"\xabKTX 20\xbb\r\n\x1a\n\0\0\0\0",
            b"\x89PNG\r\n\x1a\n",
            b"\xff\xd8\xff",
            b"RIFF",
        ];
        holds(&[kinds[kind], &rest].concat());
    }

    #[test]
    fn no_file_with_bytes_changed_ends_it(
        file in any::<proptest::sample::Index>(),
        changes in proptest::collection::vec(
            (any::<proptest::sample::Index>(), any::<u8>(), 0..3_usize, 0..3_usize),
            1..8,
        ),
        cut in proptest::option::weighted(0.2, any::<proptest::sample::Index>()),
        is_mended in any::<bool>(),
    ) {
        let mut bytes = file.get(files()).clone();
        for (at, byte, out, into) in changes {
            let at = at.index(bytes.len());
            let end = bytes.len().min(at + out);
            bytes.splice(at..end, vec![byte; into]);
        }
        if let Some(cut) = cut {
            bytes.truncate(cut.index(bytes.len() + 1));
        }
        // Its own length made right again, so that more of it is read.
        if is_mended && bytes.starts_with(b"glTF") && bytes.len() >= 12 {
            let length = u32::try_from(bytes.len()).unwrap();
            bytes[8..12].copy_from_slice(&length.to_le_bytes());
        }
        holds(&bytes);
    }

    #[test]
    fn no_description_with_values_changed_ends_it(
        file in any::<proptest::sample::Index>(),
        values in proptest::collection::vec((any::<proptest::sample::Index>(), odd()), 1..4),
        bytes in proptest::collection::vec((any::<proptest::sample::Index>(), any::<u8>()), 0..4),
    ) {
        let mut file = file.get(models()).clone();
        file.json["buffers"] = json!([{ "byteLength": file.beside.len() }]);
        for (at, value) in values {
            let mut at = at.index(count(&file.json));
            replace(&mut file.json, &mut at, &value);
        }
        for (at, byte) in bytes {
            let at = at.index(file.beside.len());
            file.beside[at] = byte;
        }
        let text = file.json.to_string();
        holds(&container(2, text.as_bytes(), &file.beside));
    }
}

/// A file of nearly 20 MB: as many triangles as there may be, and as many
/// points as fit beside them.
fn full(is_skinned: bool, is_tagged: bool) -> Vec<u8> {
    const TRIANGLES: u32 = 499_999;
    let bytes_of_each = if is_skinned { 20 } else { 24 };
    let left = if is_tagged { 10_900_000 } else { 13_900_000 };
    let points: u32 = left / bytes_of_each;
    let mut file = Glb::empty();
    let places: Vec<f32> = (0..points)
        .flat_map(|it| [(it % 1_000) as f32, (it / 1_000) as f32, 0.5])
        .collect();
    let places = file.floats("VEC3", &places);
    let order: Vec<u8> = (0..TRIANGLES * 3)
        .flat_map(|it| (it % points).to_le_bytes())
        .collect();
    let order = file.view(&order);
    let order = file.add(
        "accessors",
        json!({
            "bufferView": order, "componentType": 5125, "count": TRIANGLES * 3, "type": "SCALAR",
        }),
    );
    let mut primitive = json!({ "attributes": { "POSITION": places }, "indices": order });
    let mut mesh = json!({});
    if is_tagged {
        mesh["extras"] = json!({ "sculta_surfaces": [{ "k": "plane" }] });
        let runs = vec![json!([1, 1]); TRIANGLES as usize];
        primitive["extras"] = json!({ "sculta_tri_surfaces": runs });
    }
    if is_skinned {
        let joints = file.octets("VEC4", &[0, 1, 2, 3].repeat(points as usize));
        let weights = file.octets("VEC4", &[64, 64, 64, 63].repeat(points as usize));
        file.json["accessors"][weights]["normalized"] = json!(true);
        primitive["attributes"]["JOINTS_0"] = json!(joints);
        primitive["attributes"]["WEIGHTS_0"] = json!(weights);
        file.add("skins", json!({ "joints": [1, 2, 3, 4] }));
    } else {
        let normals = file.floats("VEC3", &[0., 0., 1.].repeat(points as usize));
        primitive["attributes"]["NORMAL"] = json!(normals);
    }
    mesh["primitives"] = json!([primitive]);
    file.add("meshes", mesh);
    file.add(
        "nodes",
        if is_skinned {
            json!({ "mesh": 0, "skin": 0 })
        } else {
            json!({ "mesh": 0 })
        },
    );
    file.json["nodes"]
        .as_array_mut()
        .unwrap()
        .extend((0..4).map(|_| json!({})));
    file.done()
}

/// Whoever brings a model in waits for this. It says nothing of a build that
/// is not optimised, or of a machine that is busy, so it runs when asked:
/// `CARGO_PROFILE_TEST_OPT_LEVEL=3 cargo test -p canvas --lib -- --ignored
/// --nocapture a_full_file`.
#[test]
#[ignore = "a speed is of an optimised build on a machine that is not busy"]
fn a_full_file_is_inspected_in_time() {
    for (is_skinned, is_tagged) in [(false, false), (true, false), (false, true), (true, true)] {
        let bytes = full(is_skinned, is_tagged);
        assert!(bytes.len() > 19_000_000, "{}", bytes.len());
        let took = (0..5).map(|_| {
            let began = Instant::now();
            let found = model(&bytes).facts;
            assert_eq!((found.drawn, found.surfaces), (999_998, is_tagged));
            began.elapsed()
        });
        let took = took.min().unwrap();
        println!(
            "{} bytes, skinned {is_skinned}, tagged {is_tagged}: {took:?}",
            bytes.len()
        );
        assert!(took < Duration::from_millis(300));
    }
}
