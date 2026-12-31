// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `tests/fixtures/canvas_assets/`: a small file of every kind a canvas
//! takes, one broken file for each refusal that a small file can meet, two
//! files for each rule that another reader could take otherwise, and
//! `index.json`, which says of each what the home finds. Every suite reads
//! them there by path.
//!
//! They are made here. `CANVAS_ASSETS=overwrite cargo test -p canvas --lib
//! canvas_assets` writes them again after what makes them is changed.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use prima::digest::Digest;
use prima::op::Bounded;
use serde_json::{Value, json};

use super::files::{Glb, Ktx2, container, jpeg, png, png_header, webp};
use super::ops::canvas::{Asset, Part};
use super::refuse::{BOUNDS, BYTES, DESCRIPTION, REFUSALS};
use super::{Inspected, inspect};

/// Something that is wrong with a file: `made(true)` has it, and
/// `made(false)` is the same file without it.
pub(super) struct Fault {
    pub(super) reason: &'static str,
    /// What the broken file is called, where it is small enough to be kept.
    file: Option<&'static str>,
    pub(super) made: fn(bool) -> Vec<u8>,
}

const fn fault(reason: &'static str, file: &'static str, made: fn(bool) -> Vec<u8>) -> Fault {
    Fault {
        reason,
        file: Some(file),
        made,
    }
}

/// One whose broken file is too large to keep.
const fn large(reason: &'static str, made: fn(bool) -> Vec<u8>) -> Fault {
    Fault {
        reason,
        file: None,
        made,
    }
}

/// The plate, with what `change` does to it.
fn plate(change: impl FnOnce(&mut Glb)) -> Vec<u8> {
    let mut file = Glb::plate();
    change(&mut file);
    file.done()
}

/// `most` of the same, or one more.
fn listed(broken: bool, most: usize, one: Value) -> Value {
    Value::Array(vec![one; most + usize::from(broken)])
}

fn texture(change: impl FnOnce(&mut Ktx2)) -> Vec<u8> {
    let mut file = Ktx2::uastc(4, 4, 1);
    change(&mut file);
    file.done()
}

/// One for every reason there is.
pub(super) const FAULTS: &[Fault] = &[
    fault("asset_unknown", "not_a_picture.png", |broken| {
        if broken {
            b"GIF89a\x01\0\x01\0\0\0\0;".to_vec()
        } else {
            png(1, 1, [0; 3])
        }
    }),
    fault("asset_container_broken", "cut_short.glb", |broken| {
        let mut file = Glb::plate().done();
        file.truncate(file.len() - if broken { 4 } else { 0 });
        file
    }),
    fault("asset_version_unknown", "gltf_1.glb", |broken| {
        let text = br#"{"asset":{"version":"2.0"}}"#;
        container(if broken { 1 } else { 2 }, text, &[])
    }),
    fault("asset_description_unreadable", "not_json.glb", |broken| {
        let end = if broken { ",}" } else { "}" };
        Glb::plate().with_text(|text| format!("{}{end}", &text[..text.len() - 1]))
    }),
    fault("asset_member_twice", "said_twice.glb", |broken| {
        let name = if broken { "scene" } else { "extras" };
        let text = |text: String| format!("{{\"{name}\":0,\"scene\":0,{}", &text[1..]);
        Glb::plate().with_text(text)
    }),
    fault("asset_malformed", "no_points.glb", |broken| {
        plate(|file| {
            let name = if broken { "PLACE" } else { "POSITION" };
            file.json["meshes"][0]["primitives"][0]["attributes"] = json!({ name: 0 });
        })
    }),
    fault("asset_data_elsewhere", "elsewhere.glb", |broken| {
        plate(|file| {
            let name = if broken { "uri" } else { "name" };
            let address = "data:application/octet-stream;base64,AAAA";
            let length = file.beside.len();
            file.json["buffers"] = json!([{ "byteLength": length, name: address }]);
        })
    }),
    fault("asset_data_beyond", "past_its_end.glb", |broken| {
        plate(|file| {
            let count = if broken { 7 } else { 6 };
            file.json["accessors"][2]["count"] = json!(count);
        })
    }),
    fault("asset_extension_needed", "compressed.glb", |broken| {
        plate(|file| {
            let needs = if broken {
                "KHR_draco_mesh_compression"
            } else {
                "KHR_materials_unlit"
            };
            file.json["extensionsRequired"] = json!([needs]);
        })
    }),
    fault("asset_extension_broken", "ior_of_a_half.glb", |broken| {
        plate(|file| {
            let ior = if broken { 0.5 } else { 1.5 };
            let said = json!({ "extensions": { "KHR_materials_ior": { "ior": ior } } });
            file.add("materials", said);
        })
    }),
    fault("asset_index_beyond", "fifth_of_four.glb", |broken| {
        plate(|file| {
            let last = if broken { 4 } else { 3 };
            let order = file.shorts("SCALAR", &[0, 1, 2, 0, 2, last]);
            file.json["meshes"][0]["primitives"][0]["indices"] = json!(order);
        })
    }),
    fault("asset_number_endless", "nowhere.glb", |broken| {
        plate(|file| {
            let nowhere = if broken { f32::NAN } else { 1.0 };
            file.beside[..4].copy_from_slice(&nowhere.to_le_bytes());
        })
    }),
    fault("asset_not_a_tree", "two_above.glb", |broken| {
        plate(|file| {
            file.add("nodes", json!({ "children": [0] }));
            let children = if broken { json!([0]) } else { json!([]) };
            file.add("nodes", json!({ "children": children }));
        })
    }),
    fault("asset_too_wide", "too_far.glb", |broken| {
        plate(|file| {
            let far = if broken { 10_000 } else { 9_999 };
            file.json["nodes"][0]["translation"] = json!([far, 0, 0]);
        })
    }),
    fault("asset_picture_unreadable", "no_size.png", |broken| {
        let mut file = png(1, 1, [0; 3]);
        file.truncate(if broken { 20 } else { file.len() });
        file
    }),
    fault("asset_texture_broken", "cut_short.ktx2", |broken| {
        let mut file = Ktx2::uastc(4, 4, 1).done();
        file.truncate(file.len() - usize::from(broken));
        file
    }),
    fault("asset_texture_not_flat", "cube.ktx2", |broken| {
        texture(|it| it.faces = if broken { 6 } else { 1 })
    }),
    fault("asset_texture_edges", "six_by_four.ktx2", |broken| {
        Ktx2::uastc(if broken { 6 } else { 8 }, 4, 1).done()
    }),
    fault("asset_texture_levels", "four_levels.ktx2", |broken| {
        Ktx2::uastc(4, 4, if broken { 4 } else { 3 }).done()
    }),
    fault("asset_texture_encoding", "plain_pixels.ktx2", |broken| {
        texture(|it| it.format = if broken { 37 } else { 0 })
    }),
    fault("asset_texture_level_size", "long_level.ktx2", |broken| {
        texture(|it| it.levels[0].1 += u64::from(broken))
    }),
    fault("asset_texture_turned", "upside_down.ktx2", |broken| {
        texture(|it| it.notes[0].1 = if broken { "ru" } else { "rd" })
    }),
    fault("asset_texture_swapped", "blue_first.ktx2", |broken| {
        let order = if broken { "bgra" } else { "rgba" };
        texture(|it| it.notes.push(("KTXswizzle", order)))
    }),
    large("asset_bytes", |broken| {
        let mut file = png(1, 1, [0; 3]);
        file.resize(BYTES.most as usize + usize::from(broken), 0);
        file
    }),
    fault("asset_picture_edge", "too_long.png", |broken| {
        png_header(4_096 + u32::from(broken), 1)
    }),
    fault("asset_texture_memory", "three_pictures.glb", |broken| {
        plate(|file| {
            for _ in 0..2 + usize::from(broken) {
                file.picture(&png_header(4_096, 4_096));
            }
        })
    }),
    fault("asset_geometry_memory", "heavy.glb", |broken| {
        plate(|file| {
            // Matrices of 64 bytes, up to what the plate leaves.
            let most = (96 * 1_024 * 1_024 - 108) / 64;
            file.zeros(5125, "MAT4", most + u64::from(broken));
        })
    }),
    fault("asset_drawn", "many_triangles.glb", |broken| {
        plate(|file| {
            let order = file.zeros(5121, "SCALAR", 1_500_000 + 3 * u64::from(broken));
            file.json["meshes"][0]["primitives"][0]["indices"] = json!(order);
        })
    }),
    fault("asset_vertices", "many_vertices.glb", |broken| {
        let mut file = Glb::empty();
        let points = file.zeros(5126, "VEC3", 1_000_000 + u64::from(broken));
        let primitive = json!({ "attributes": { "POSITION": points }, "mode": 0 });
        file.add("meshes", json!({ "primitives": [primitive] }));
        file.add("nodes", json!({ "mesh": 0 }));
        file.done()
    }),
    fault("asset_morph_work", "many_starting_shapes.glb", |broken| {
        let mut file = Glb::empty();
        let points = file.zeros(5126, "VEC3", 20_000);
        let primitive = json!({
            "attributes": { "POSITION": points }, "mode": 0,
            "targets": vec![json!({ "POSITION": points }); 100],
        });
        file.add("meshes", json!({ "primitives": [primitive] }));
        for pose in 1..=5_u32 {
            let pose = pose.min(4 + u32::from(broken));
            file.add(
                "nodes",
                json!({ "mesh": 0, "weights": vec![f64::from(pose) / 8.0; 100] }),
            );
        }
        file.done()
    }),
    fault("asset_nodes", "many_nodes.glb", |broken| {
        let mut file = Glb::empty();
        file.json["nodes"] = listed(broken, 4_096, json!({}));
        file.done()
    }),
    large("asset_names_long", |broken| {
        // Its parts and its movements together: 2,047 names of 128 bytes,
        // and one of as many or one more.
        let mut file = Glb::plate();
        let names = (0..2_047).map(|nth| format!("{nth:-<128}"));
        let part = |name| json!({ "name": name, "mesh": 0 });
        file.json["nodes"] = names.map(part).collect();
        let input = file.floats("SCALAR", &[0.]);
        let output = file.floats("VEC3", &[0.; 3]);
        file.json["animations"] = json!([{
            "name": "é".repeat(64) + if broken { "x" } else { "" },
            "channels": [{ "sampler": 0, "target": { "node": 0, "path": "scale" } }],
            "samplers": [{ "input": input, "output": output }],
        }]);
        file.done()
    }),
    fault("asset_joints", "many_joints.glb", |broken| {
        plate(|file| {
            let joints = listed(broken, 256, json!(0));
            file.add("skins", json!({ "joints": joints }));
        })
    }),
    fault("asset_movements", "many_movements.glb", |broken| {
        plate(|file| {
            let input = file.floats("SCALAR", &[0.]);
            let output = file.floats("VEC3", &[0.; 3]);
            let course = json!({ "input": input, "output": output });
            let channel = json!({ "sampler": 0, "target": { "node": 0, "path": "scale" } });
            let one = json!({ "channels": [channel], "samplers": [course] });
            file.json["animations"] = listed(broken, 64, one);
        })
    }),
    fault("asset_morphs", "many_morphs.glb", |broken| {
        plate(|file| {
            let targets = listed(broken, 128, json!({ "POSITION": 1 }));
            file.json["meshes"][0]["primitives"][0]["targets"] = targets;
        })
    }),
    large("asset_description_long", |broken| {
        let most = DESCRIPTION.most as usize + if broken { 4 } else { 0 };
        Glb::plate().with_text(|text| {
            let more = most - text.len();
            text + &" ".repeat(more)
        })
    }),
    fault("asset_description_deep", "deep.glb", |broken| {
        // The description is one level, and what it says is the others.
        let levels = 63 + usize::from(broken);
        let deep = format!("{}{}", "[".repeat(levels), "]".repeat(levels));
        Glb::plate().with_text(|text| format!("{{\"extras\":{deep},{}", &text[1..]))
    }),
    large("asset_accessors", |broken| {
        let mut file = Glb::empty();
        let one = json!({ "componentType": 5121, "count": 1, "type": "SCALAR" });
        file.json["accessors"] = listed(broken, 16_384, one);
        file.done()
    }),
    fault("asset_elements", "long_list.glb", |broken| {
        plate(|file| {
            file.zeros(5121, "SCALAR", 3_000_000 + u64::from(broken));
        })
    }),
    large("asset_meshes", |broken| {
        plate(|file| {
            let mesh = json!({ "primitives": [{ "attributes": { "POSITION": 0 } }] });
            file.json["meshes"] = listed(broken, 1_024, mesh);
        })
    }),
    large("asset_primitives", |broken| {
        plate(|file| {
            // Two meshes, since it is all of them together that are counted.
            let one = json!({ "attributes": { "POSITION": 0 } });
            let half = json!({ "primitives": listed(false, 1_024, one.clone()) });
            let other = json!({ "primitives": listed(broken, 1_024, one) });
            file.json["meshes"] = json!([half, other]);
        })
    }),
    fault("asset_materials", "many_materials.glb", |broken| {
        plate(|file| file.json["materials"] = listed(broken, 256, json!({})))
    }),
    fault("asset_textures", "many_textures.glb", |broken| {
        plate(|file| file.json["textures"] = listed(broken, 128, json!({})))
    }),
    fault("asset_pictures", "many_pictures.glb", |broken| {
        plate(|file| {
            let view = file.view(&png(1, 1, [0; 3]));
            file.json["images"] = listed(broken, 64, json!({ "bufferView": view }));
        })
    }),
    fault("asset_skins", "many_skins.glb", |broken| {
        plate(|file| file.json["skins"] = listed(broken, 32, json!({ "joints": [0] })))
    }),
    large("asset_channels", |broken| {
        plate(|file| {
            let input = file.floats("SCALAR", &[0.]);
            let output = file.floats("VEC3", &[0.; 3]);
            let channel = json!({ "sampler": 0, "target": { "node": 0, "path": "scale" } });
            let samplers = json!([{ "input": input, "output": output }]);
            // Two movements, since it is all of them together that count.
            let half = json!({
                "channels": listed(false, 2_048, channel.clone()),
                "samplers": samplers,
            });
            let other = json!({ "channels": listed(broken, 2_048, channel), "samplers": samplers });
            file.json["animations"] = json!([half, other]);
        })
    }),
    fault("asset_keyframes", "many_keyframes.glb", |broken| {
        plate(|file| {
            // All of them together count, of every course of every movement.
            let mut play = |courses: &[u64]| {
                let samplers: Vec<Value> = courses
                    .iter()
                    .map(|count| {
                        let input = file.zeros(5126, "SCALAR", *count);
                        let output = file.zeros(5126, "VEC3", *count);
                        json!({ "input": input, "output": output })
                    })
                    .collect();
                let target = json!({ "node": 0, "path": "scale" });
                let channel = json!({ "sampler": 0, "target": target });
                file.add(
                    "animations",
                    json!({ "channels": [channel], "samplers": samplers }),
                );
            };
            play(&[300_000, 200_000]);
            play(&[500_000 + u64::from(broken)]);
        })
    }),
    fault("asset_springs", "many_springs.vrm", |broken| {
        plate(|file| {
            let springs = listed(broken, 256, json!({ "joints": [{ "node": 0 }] }));
            file.json["extensions"] = json!({
                "VRMC_vrm": { "specVersion": "1.0" },
                "VRMC_springBone": { "specVersion": "1.0", "springs": springs },
            });
        })
    }),
    fault("asset_spring_joints", "many_spring_joints.vrm", |broken| {
        plate(|file| {
            // An older avatar names where its chains begin: four nodes that
            // are one under the other, 256 times over.
            for child in 0..3 {
                file.add("nodes", json!({ "children": [child] }));
            }
            let mut bones = vec![json!(3); 256];
            bones.extend(broken.then_some(json!(0)));
            let moving = json!({ "boneGroups": [{ "bones": bones }] });
            file.json["extensions"] = json!({ "VRM": { "secondaryAnimation": moving } });
        })
    }),
    fault("asset_colliders", "many_colliders.vrm", |broken| {
        plate(|file| {
            let colliders = listed(broken, 256, json!({ "node": 0, "shape": {} }));
            file.json["extensions"] = json!({
                "VRMC_vrm": { "specVersion": "1.0" },
                "VRMC_springBone": { "specVersion": "1.0", "colliders": colliders },
            });
        })
    }),
];

/// Something a file is held to that two readers of it could take two ways:
/// `made(true)` breaks it, and `made(false)` is as near to that as a file
/// that keeps it comes. Both are kept, so that every reader is held to both.
struct Rule {
    reason: &'static str,
    /// It may be one of those that are there as a file of its kind.
    kept: &'static str,
    broken: &'static str,
    made: fn(bool) -> Vec<u8>,
}

const fn rule(
    reason: &'static str,
    kept: &'static str,
    broken: &'static str,
    made: fn(bool) -> Vec<u8>,
) -> Rule {
    Rule {
        reason,
        kept,
        broken,
        made,
    }
}

/// The most that every screen takes of a model's geometry.
const MOST_GEOMETRY: u64 = 96 * 1_024 * 1_024;

/// Fills `file` up with lists that nothing draws by, from the `held` bytes that
/// a desk holds of it to the most it takes, or to one more.
fn filled(file: &mut Glb, held: u64, broken: bool) {
    let left = MOST_GEOMETRY + u64::from(broken) - held;
    file.zeros(5125, "MAT4", left / 64);
    if !left.is_multiple_of(64) {
        file.zeros(5121, "SCALAR", left % 64);
    }
}

/// A plate whose one material says `said` under the extension `name`.
fn coated(name: &str, said: Value) -> Vec<u8> {
    plate(|file| {
        file.add("materials", json!({ "extensions": { name: said } }));
        file.json["meshes"][0]["primitives"][0]["material"] = json!(0);
    })
}

const RULES: &[Rule] = &[
    // The pieces of a mesh morph between as many shapes, all of them.
    rule(
        "asset_malformed",
        "pieces_morph_alike.glb",
        "one_piece_morphs.glb",
        |broken| {
            plate(|file| {
                let pieces = file.json["meshes"][0]["primitives"].as_array_mut().unwrap();
                pieces.push(pieces[0].clone());
                let shape = json!({ "POSITION": 1 });
                pieces[0]["targets"] = json!([shape]);
                if !broken {
                    pieces[1]["targets"] = json!([shape]);
                }
            })
        },
    ),
    // What a shape adds to a texture's places is of their form. What it adds
    // to something of the file's own is in whichever that has.
    rule(
        "asset_malformed",
        "shape_of_its_own.glb",
        "shape_of_no_form.glb",
        |broken| {
            plate(|file| {
                let places = file.floats("VEC2", &[0.; 8]);
                let heat = file.floats("SCALAR", &[0.; 4]);
                let piece = &mut file.json["meshes"][0]["primitives"][0];
                piece["attributes"]["TEXCOORD_0"] = json!(places);
                piece["attributes"]["_HEAT"] = json!(heat);
                let name = if broken { "TEXCOORD_0" } else { "_HEAT" };
                piece["targets"] = json!([{ "POSITION": 1, name: heat }]);
            })
        },
    ),
    // A channel that names no node moves nothing, whatever it says it does.
    rule(
        "asset_malformed",
        "moves_no_part.glb",
        "moves_a_part_somehow.glb",
        |broken| {
            let mut file = moving();
            let mut target = json!({ "path": "pointer" });
            if broken {
                target["node"] = json!(0);
            }
            file.json["animations"][0]["channels"][0]["target"] = target;
            file.done()
        },
    ),
    rule(
        "asset_malformed",
        "movement_called_7.glb",
        "movement_named_by_a_number.glb",
        |broken| {
            let mut file = moving();
            file.json["animations"][0]["name"] = if broken { json!(7) } else { json!("7") };
            file.done()
        },
    ),
    // A mesh has as many sets of places as it likes, each by its number.
    rule(
        "asset_malformed",
        "ninth_places.glb",
        "places_and_a_half.glb",
        |broken| {
            plate(|file| {
                let places = file.floats("VEC2", &[0., 1., 1., 1., 1., 0., 0., 0.]);
                let piece = &mut file.json["meshes"][0]["primitives"][0];
                for set in 0..9 {
                    piece["attributes"][format!("TEXCOORD_{set}")] = json!(places);
                }
                piece["material"] = json!(0);
                file.picture(&png(1, 1, [0; 3]));
                file.add("textures", json!({ "source": 0 }));
                let set = if broken { 7.5 } else { 8.0 };
                let picture = json!({ "index": 0, "texCoord": set });
                file.add(
                    "materials",
                    json!({ "pbrMetallicRoughness": { "baseColorTexture": picture } }),
                );
            })
        },
    ),
    // A place in whole numbers is a share, and is said to be.
    rule(
        "asset_malformed",
        "places_as_shares.glb",
        "places_as_numbers.glb",
        |broken| {
            plate(|file| {
                let most = u16::MAX;
                let places = file.shorts("VEC2", &[0, most, most, most, most, 0, 0, 0]);
                file.json["accessors"][places]["normalized"] = json!(!broken);
                let piece = &mut file.json["meshes"][0]["primitives"][0];
                piece["attributes"]["TEXCOORD_0"] = json!(places);
            })
        },
    ),
    rule(
        "asset_malformed",
        "held_twice.glb",
        "held_by_no_weight.glb",
        |broken| {
            let mut file = skinned();
            let piece = &mut file.json["meshes"][0]["primitives"][0];
            let attributes = &mut piece["attributes"];
            attributes["JOINTS_1"] = attributes["JOINTS_0"].clone();
            if !broken {
                attributes["WEIGHTS_1"] = attributes["WEIGHTS_0"].clone();
            }
            file.done()
        },
    ),
    // Joints say which set they are. Under a name of the file's own they are
    // no joints.
    rule(
        "asset_malformed",
        "joints_of_its_own.glb",
        "joints_of_no_set.glb",
        |broken| {
            let mut file = skinned();
            let joints = file.octets("VEC4", &[2; 16]);
            let piece = &mut file.json["meshes"][0]["primitives"][0];
            let name = if broken { "JOINTS" } else { "_JOINTS" };
            piece["attributes"][name] = json!(joints);
            file.done()
        },
    ),
    // The joints of every set are the skeleton's, whichever set is drawn by.
    rule(
        "asset_index_beyond",
        "held_by_both.glb",
        "held_by_a_third.glb",
        |broken| {
            let mut file = skinned();
            let last = if broken { 2 } else { 1 };
            let joints = file.octets("VEC4", &[last; 16]);
            let piece = &mut file.json["meshes"][0]["primitives"][0];
            let attributes = &mut piece["attributes"];
            attributes["WEIGHTS_1"] = attributes["WEIGHTS_0"].clone();
            attributes["JOINTS_1"] = json!(joints);
            file.done()
        },
    ),
    // glTF has no fraction said to be a share. Files say it all the same, and
    // are drawn: a fraction is itself.
    rule(
        "asset_malformed",
        "held_by_fractions.glb",
        "held_by_a_number.glb",
        |broken| {
            let mut file = skinned();
            let weights = &file.json["meshes"][0]["primitives"][0]["attributes"]["WEIGHTS_0"];
            let weights = weights.as_u64().unwrap() as usize;
            let said = if broken { json!(1) } else { json!(true) };
            file.json["accessors"][weights]["normalized"] = said;
            file.done()
        },
    ),
    rule(
        "asset_malformed",
        "begins_at_nothing.glb",
        "begins_nowhere.glb",
        |broken| {
            plate(|file| {
                let start = if broken { json!(null) } else { json!(0) };
                file.json["bufferViews"][0]["byteOffset"] = start;
            })
        },
    ),
    // What a desk holds of a file is what a home holds it to. A shape is a
    // texel of 16 bytes for where each point goes, and one for how it turns.
    rule(
        "asset_geometry_memory",
        "shapes_a_desk_holds.glb",
        "shapes_past_a_desk.glb",
        |broken| {
            let mut file = Glb::empty();
            let points = file.zeros(5126, "VEC3", 31_000);
            let turned = file.zeros(5126, "VEC3", 31_000);
            let shapes = file.zeros(5126, "VEC3", 31_000);
            let piece = json!({
                "attributes": { "POSITION": points, "NORMAL": turned }, "mode": 0,
                "targets": vec![json!({ "NORMAL": shapes }); 100],
            });
            file.add("meshes", json!({ "primitives": [piece] }));
            file.add("nodes", json!({ "mesh": 0 }));
            filled(&mut file, 31_000 * (2 * 12 + 100 * 2 * 16), broken);
            file.done()
        },
    ),
    // A strip is written out as its triangles, beside the order it has.
    rule(
        "asset_geometry_memory",
        "strip_a_desk_holds.glb",
        "strip_past_a_desk.glb",
        |broken| {
            let mut file = Glb::empty();
            let points = file.zeros(5126, "VEC3", 4);
            let order = file.zeros(5121, "SCALAR", 500_002);
            let piece =
                json!({ "attributes": { "POSITION": points }, "indices": order, "mode": 5 });
            file.add("meshes", json!({ "primitives": [piece] }));
            file.add("nodes", json!({ "mesh": 0 }));
            filled(&mut file, 4 * 12 + 500_002 + 500_000 * 3 * 2, broken);
            file.done()
        },
    ),
    // A picture is there once for each way it is read: here as a colour and as
    // figures, beside another that fills up what is left.
    rule(
        "asset_texture_memory",
        "pictures_a_desk_holds.glb",
        "pictures_past_a_desk.glb",
        |broken| {
            plate(|file| {
                let (width, height) = if broken {
                    (2_048, 2_048)
                } else {
                    (2_047, 2_049)
                };
                file.picture(&png_header(4_096, 4_096));
                file.picture(&png_header(width, height));
                file.add("textures", json!({ "source": 0 }));
                let shown = json!({ "index": 0 });
                file.add(
                    "materials",
                    json!({ "emissiveTexture": shown, "normalTexture": shown }),
                );
            })
        },
    ),
    // How far a shade is moved has no end, and how far a surface is put back
    // among those drawn has.
    rule(
        "asset_extension_broken",
        "shaded_far.glb",
        "drawn_tenth.glb",
        |broken| {
            let place = if broken { 10 } else { 9 };
            let said = json!({ "shadingShiftFactor": 1.5, "renderQueueOffsetNumber": place });
            coated("VRMC_materials_mtoon", said)
        },
    ),
    // What follows a node names it, and whatever else is said beside that is
    // the file's own.
    rule(
        "asset_extension_broken",
        "follows_a_part.glb",
        "follows_nothing.glb",
        |broken| {
            plate(|file| {
                file.add("nodes", json!({}));
                let roll = if broken {
                    json!({})
                } else {
                    json!({ "source": 1 })
                };
                let constraint = json!({ "roll": roll, "extras": "by hand" });
                file.json["nodes"][0]["extensions"] =
                    json!({ "VRMC_node_constraint": { "constraint": constraint } });
            })
        },
    ),
    rule(
        "asset_extension_broken",
        "basis_is_ktx2.glb",
        "basis_is_a_png.glb",
        |broken| {
            plate(|file| {
                file.picture(&png(1, 1, [0; 3]));
                file.picture(&Ktx2::basis().done());
                let basis = json!({ "source": usize::from(!broken) });
                let said = json!({ "KHR_texture_basisu": basis });
                file.add("textures", json!({ "source": 0, "extensions": said }));
            })
        },
    ),
    // A description begins with its first word, and no mark before it.
    rule(
        "asset_description_unreadable",
        "plate.glb",
        "marked.glb",
        |broken| {
            let mark = if broken { "\u{feff}" } else { "" };
            Glb::plate().with_text(|text| format!("{mark}{text}"))
        },
    ),
    rule(
        "asset_picture_unreadable",
        "orange.png",
        "header_of_twelve.png",
        |broken| {
            let mut file = png(3, 2, [0xd9, 0x77, 0x57]);
            file[11] = if broken { 12 } else { 13 };
            file
        },
    ),
    // Any number of the same byte may come before a marker.
    rule(
        "asset_picture_unreadable",
        "filled.jpg",
        "pixels_first.jpg",
        |broken| {
            let mut file = jpeg();
            if broken {
                let pixels = file.windows(2).position(|it| it == [0xff, 0xda]).unwrap();
                file.drain(2..pixels);
            } else {
                file.splice(2..2, [0xff; 3]);
            }
            file
        },
    ),
    // A picture is a frame that stands by itself.
    rule(
        "asset_picture_unreadable",
        "still.webp",
        "between_two.webp",
        |broken| {
            let mut file =
                b"RIFF\x16\0\0\0WEBPVP8 \x0a\0\0\0\x10\0\0\x9d\x01\x2a\x80\x02\xe0\x01".to_vec();
            file[20] |= u8::from(broken);
            file
        },
    ),
    // What says how a texture is encoded is one block, of one sample. ETC1S
    // has another where it has alpha, and UASTC never has.
    rule(
        "asset_texture_broken",
        "one_sample.ktx2",
        "short_descriptor.ktx2",
        |broken| texture(|it| it.described = if broken { 14 } else { 44 }),
    ),
    rule(
        "asset_texture_broken",
        "basis_with_alpha.ktx2",
        "uastc_of_two.ktx2",
        |broken| {
            if broken {
                texture(|it| it.described = 60)
            } else {
                Ktx2::basis_with_alpha().done()
            }
        },
    ),
    // A note is a word, a nul and what is said of it, which may be nothing.
    rule(
        "asset_texture_broken",
        "empty_note.ktx2",
        "unended_note.ktx2",
        |broken| {
            let mut file = texture(|it| it.notes = vec![("KTXwriter", "")]);
            let word = file.windows(9).position(|it| it == b"KTXwriter");
            let end = word.unwrap() + 9;
            if broken {
                file[end..end + 2].fill(b' ');
            }
            file
        },
    ),
];

/// A plate whose faces a modeller tagged: its two triangles are of a plane,
/// and of a cylinder that looks away.
pub(super) fn tagged(runs: Value) -> Glb {
    let mut file = Glb::plate();
    let mesh = &mut file.json["meshes"][0];
    mesh["extras"] = json!({ "sculta_surfaces": [
        { "k": "plane", "o": [0, 0, 0], "z": [0, 0, 1] },
        { "k": "cyl", "o": [0, 0, 0], "z": [0, 1, 0], "r": 1 },
    ] });
    mesh["primitives"][0]["extras"] = json!({ "sculta_tri_surfaces": runs });
    file
}

/// Parts under parts, whose names are the same, empty, and too long.
fn parts() -> Glb {
    let mut file = Glb::plate();
    for _ in 0..3 {
        let mesh = file.json["meshes"][0].clone();
        file.add("meshes", mesh);
    }
    file.json["nodes"] = json!([
        { "name": "stand", "children": [1, 3], "translation": [0, 0.1, 0] },
        { "name": "plate", "mesh": 0, "children": [2], "scale": [2, 2, 2] },
        { "name": "plate", "mesh": 1, "translation": [0, 0, 0.25] },
        { "name": "", "mesh": 2, "matrix": [0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 0, 0, -0.5, 1] },
        { "name": "p".repeat(129), "mesh": 3 },
    ]);
    file.json["scenes"] = json!([{ "nodes": [0, 4] }]);
    file
}

/// Parts whose names say that they are others, which their places alone tell
/// apart.
fn misleading() -> Glb {
    let mut file = parts();
    file.json["nodes"] = json!([
        { "name": "lid", "children": [1, 3] },
        { "name": "2", "mesh": 0, "children": [2] },
        { "name": "1", "mesh": 1 },
        { "name": "plate, which is hidden", "mesh": 2 },
        { "name": "lid", "mesh": 3 },
    ]);
    file
}

/// A strip held by two joints. The upper is a metre higher than where it
/// was when the strip was made, and the strip's own node has no say.
pub(super) fn skinned() -> Glb {
    let mut file = Glb::empty();
    let strip = [0., 0., 0., 1., 0., 0., 1., 1., 0., 0., 1., 0.];
    let points = file.floats("VEC3", &strip);
    let normals = file.floats("VEC3", &[0., 0., 1.].repeat(4));
    let order = file.shorts("SCALAR", &[0, 1, 2, 0, 2, 3]);
    let joints = file.octets("VEC4", &[0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]);
    let weights = file.floats("VEC4", &[1., 0., 0., 0.].repeat(4));
    let mut inverses = [
        1., 0., 0., 0., 0., 1., 0., 0., 0., 0., 1., 0., 0., 0., 0., 1.,
    ]
    .repeat(2);
    inverses[16 + 13] = -1.;
    let inverses = file.floats("MAT4", &inverses);
    let attributes = json!({
        "POSITION": points, "NORMAL": normals, "JOINTS_0": joints, "WEIGHTS_0": weights,
    });
    file.add(
        "meshes",
        json!({ "primitives": [{ "attributes": attributes, "indices": order }] }),
    );
    file.json["nodes"] = json!([
        { "name": "strip", "mesh": 0, "skin": 0, "translation": [100, 0, 0] },
        { "name": "lower", "children": [2] },
        { "name": "upper", "translation": [0, 2, 0] },
    ]);
    file.add(
        "skins",
        json!({ "joints": [1, 2], "inverseBindMatrices": inverses, "skeleton": 1 }),
    );
    file.add("scenes", json!({ "nodes": [0, 1] }));
    file
}

/// A plate that morphs, and begins half way there. It has three movements,
/// and only one has a name.
pub(super) fn moving() -> Glb {
    let mut file = Glb::plate();
    let up = file.floats("VEC3", &[0., 0., 1.].repeat(4));
    let mesh = &mut file.json["meshes"][0];
    mesh["primitives"][0]["targets"] = json!([{ "POSITION": up }]);
    mesh["weights"] = json!([0.5]);
    let times = file.floats("SCALAR", &[0., 1.]);
    let places = file.floats("VEC3", &[0., 0., 0., 0., 1., 0.]);
    let much = file.floats("SCALAR", &[0., 0., 0., 0., 1., 0.]);
    let play = |path: &str, course: Value| {
        json!({
            "channels": [{ "sampler": 0, "target": { "node": 0, "path": path } }],
            "samplers": [course],
        })
    };
    let mut rise = play("translation", json!({ "input": times, "output": places }));
    rise["name"] = json!("rise");
    file.add("animations", rise);
    let curve = json!({ "input": times, "output": much, "interpolation": "CUBICSPLINE" });
    let mut swell = play("weights", curve);
    swell["name"] = json!("");
    file.add("animations", swell.clone());
    swell.as_object_mut().unwrap().remove("name");
    file.add("animations", swell);
    file
}

/// A plate with a texture that is KTX2 and needs its extension, and a
/// picture of each other kind.
fn textured() -> Glb {
    let mut file = Glb::plate();
    let corners = file.floats("VEC2", &[0., 1., 1., 1., 1., 0., 0., 0.]);
    let primitive = &mut file.json["meshes"][0]["primitives"][0];
    primitive["attributes"]["TEXCOORD_0"] = json!(corners);
    primitive["material"] = json!(0);
    let used = json!(["KHR_texture_basisu", "KHR_texture_transform"]);
    file.json["extensionsRequired"] = used.clone();
    file.json["extensionsUsed"] = used;
    for picture in [
        Ktx2::uastc(8, 4, 4).done(),
        png(3, 2, [0xd9, 0x77, 0x57]),
        jpeg(),
        webp(),
    ] {
        file.picture(&picture);
    }
    file.add(
        "textures",
        json!({ "extensions": { "KHR_texture_basisu": { "source": 0 } } }),
    );
    file.add("textures", json!({ "source": 1 }));
    let moved = json!({ "KHR_texture_transform": { "offset": [0.5, 0], "scale": [2, 2] } });
    file.add(
        "materials",
        json!({
            "pbrMetallicRoughness": {
                "baseColorTexture": { "index": 0, "extensions": moved },
                "metallicFactor": 0,
            },
            "emissiveTexture": { "index": 1 },
        }),
    );
    file
}

/// An avatar in the newer form: a bone, a face, a spring and what it meets.
pub(super) fn avatar() -> Glb {
    let mut file = moving();
    file.json.as_object_mut().unwrap().remove("animations");
    file.picture(&png(3, 2, [0xd9, 0x77, 0x57]));
    file.add("textures", json!({ "source": 0 }));
    file.add(
        "materials",
        json!({ "extensions": { "VRMC_materials_mtoon": {
        "specVersion": "1.0",
        "shadeColorFactor": [0.5, 0.5, 0.5],
        "shadeMultiplyTexture": { "index": 0 },
        "outlineWidthMode": "worldCoordinates",
    } } }),
    );
    file.add("nodes", json!({ "name": "hips", "children": [2] }));
    file.add(
        "nodes",
        json!({ "name": "hair", "extensions": { "VRMC_node_constraint": {
        "specVersion": "1.0",
        "constraint": { "roll": { "source": 1, "rollAxis": "X", "weight": 0.5 } },
    } } }),
    );
    file.json["extensionsUsed"] = json!([
        "VRMC_vrm",
        "VRMC_springBone",
        "VRMC_materials_mtoon",
        "VRMC_node_constraint",
    ]);
    file.json["extensions"] = json!({
        "VRMC_vrm": {
            "specVersion": "1.0",
            "meta": { "name": "plate", "authors": ["canvas"], "thumbnailImage": 0 },
            "humanoid": { "humanBones": { "hips": { "node": 1 } } },
            "firstPerson": { "meshAnnotations": [{ "node": 0, "type": "auto" }] },
            "lookAt": { "type": "bone", "rangeMapHorizontalInner": { "inputMaxValue": 90 } },
            "expressions": { "preset": { "happy": {
                "morphTargetBinds": [{ "node": 0, "index": 0, "weight": 1 }],
                "materialColorBinds": [
                    { "material": 0, "type": "color", "targetValue": [1, 0, 0, 1] },
                ],
            } } },
        },
        "VRMC_springBone": {
            "specVersion": "1.0",
            "colliders": [
                { "node": 1, "shape": { "sphere": { "offset": [0, 0, 0], "radius": 0.1 } } },
            ],
            "colliderGroups": [{ "colliders": [0] }],
            "springs": [{
                "joints": [{ "node": 1, "dragForce": 0.4 }, { "node": 2 }],
                "colliderGroups": [0],
            }],
        },
    });
    file
}

/// The same in the older form, which says -1 for none.
pub(super) fn older_avatar() -> Glb {
    let mut file = avatar();
    let nodes = file.json["nodes"].as_array_mut().unwrap();
    nodes[2].as_object_mut().unwrap().remove("extensions");
    file.json["materials"] = json!([{}]);
    file.json["extensionsUsed"] = json!(["VRM"]);
    file.json["extensions"] = json!({ "VRM": {
        "specVersion": "0.0",
        "meta": { "title": "plate", "texture": -1 },
        "humanoid": { "humanBones": [{ "bone": "hips", "node": 1 }] },
        "firstPerson": {
            "firstPersonBone": -1,
            "firstPersonBoneOffset": { "x": 0, "y": 0.06, "z": 0 },
            "meshAnnotations": [{ "mesh": 0, "firstPersonFlag": "Auto" }],
        },
        "blendShapeMaster": { "blendShapeGroups": [
            { "presetName": "joy", "binds": [{ "mesh": 0, "index": 0, "weight": 100 }] },
        ] },
        "materialProperties": [{
            "shader": "VRM/MToon",
            "floatProperties": { "_Cutoff": 0.5 },
            "vectorProperties": { "_Color": [1, 1, 1, 1] },
            "textureProperties": { "_MainTex": 0 },
        }],
        "secondaryAnimation": {
            "boneGroups": [{
                "stiffiness": 1,
                "gravityDir": { "x": 0, "y": -1, "z": 0 },
                "center": -1,
                "bones": [1],
                "colliderGroups": [0],
            }],
            "colliderGroups": [{ "node": 1, "colliders": [
                { "offset": { "x": 0, "y": 0, "z": 0 }, "radius": 0.1 },
            ] }],
        },
    } });
    file
}

/// A file of every kind a canvas takes.
pub(super) fn whole() -> Vec<(&'static str, Vec<u8>)> {
    vec![
        ("plate.glb", Glb::plate().done()),
        ("parts.glb", parts().done()),
        ("misleading.glb", misleading().done()),
        ("tagged.glb", tagged(json!([[1, 1], [1, -2]])).done()),
        // Two triangles, and tags for one: the file is taken without them.
        ("tagged_badly.glb", tagged(json!([[1, 1]])).done()),
        ("skinned.glb", skinned().done()),
        ("moving.glb", moving().done()),
        ("textured.glb", textured().done()),
        ("avatar.vrm", avatar().done()),
        ("older_avatar.vrm", older_avatar().done()),
        ("basis.ktx2", Ktx2::basis().done()),
        ("uastc.ktx2", Ktx2::uastc(16, 8, 5).done()),
        ("uastc_zstd.ktx2", Ktx2::zstd(16, 8, 5).done()),
        ("orange.png", png(3, 2, [0xd9, 0x77, 0x57])),
        ("grey.jpg", jpeg()),
        ("clear.webp", webp()),
    ]
}

/// What the catalog says of a file that is taken, with what `Look.parts`
/// reads of it, or why it is not.
fn verdict(name: &str, bytes: &[u8]) -> Value {
    let Inspected {
        media,
        edges,
        texture_bytes,
        model,
    } = match inspect(bytes) {
        Ok(inspected) => inspected,
        Err(refusal) => return json!({ "file": name, "refused": refusal.reason.as_str() }),
    };
    let (stem, _) = name.split_once('.').unwrap();
    let (facts, read) = match model {
        Some(model) => (Some(model.facts), Some((model.parts, model.plays))),
        None => (None, None),
    };
    let asset = Asset {
        asset: stem.to_owned(),
        blob: Digest::of(bytes).to_string(),
        height: edges.map(|(_, height)| height.into()),
        media,
        model: facts,
        size: bytes.len() as u64,
        texture_bytes,
        width: edges.map(|(width, _)| width.into()),
    };
    asset.check().unwrap();
    let mut said = json!({ "file": name, "asset": asset });
    if let Some((parts, plays)) = read {
        parts.iter().for_each(|part: &Part| part.check().unwrap());
        said["parts"] = json!(parts);
        said["plays"] = json!(plays);
    }
    said
}

/// Every file of the folder by its name.
fn folder() -> BTreeMap<String, Vec<u8>> {
    let broken = FAULTS
        .iter()
        .filter_map(|it| Some((it.file?, (it.made)(true))));
    let mut files: Vec<(&str, Vec<u8>)> = whole().into_iter().chain(broken).collect();
    for rule in RULES {
        let kept = (rule.made)(false);
        match files.iter().find(|(name, _)| *name == rule.kept) {
            Some((name, there)) => assert!(*there == kept, "{name}"),
            None => files.push((rule.kept, kept)),
        }
        files.push((rule.broken, (rule.made)(true)));
    }
    let verdicts: Vec<String> = files
        .iter()
        .map(|(name, bytes)| {
            let said = verdict(name, bytes).to_string();
            let said = prima::json::read(said.as_bytes()).unwrap();
            format!("    {}", prima::json::write(&said))
        })
        .collect();
    let comment = "What a home finds in each file beside this one, by its bytes alone: `asset` \
        as the catalog says it (Asset in contracts/catalog/canvas.yaml), with the parts and the \
        movements that can be read by name, or `refused`, the reason it is not taken. \
        crates/canvas/src/inspect/fixtures.rs makes them all. The bounds that only a large file \
        can pass have none here, and are held by that crate's own tests.";
    let index = format!(
        "{{\n  \"comment\": {},\n  \"files\": [\n{}\n  ]\n}}\n",
        json!(comment),
        verdicts.join(",\n")
    );
    let mut folder: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    for (name, bytes) in files {
        assert!(folder.insert(name.to_owned(), bytes).is_none(), "{name}");
    }
    folder.insert("index.json".to_owned(), index.into_bytes());
    folder
}

fn at() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures/canvas_assets")
}

#[test]
fn canvas_assets_are_what_this_makes() {
    let made = folder();
    if std::env::var("CANVAS_ASSETS").as_deref() == Ok("overwrite") {
        let _ = std::fs::remove_dir_all(at());
        std::fs::create_dir_all(at()).unwrap();
        for (name, bytes) in &made {
            std::fs::write(at().join(name), bytes).unwrap();
        }
    }
    let held = std::fs::read_dir(at()).unwrap();
    let held: BTreeSet<String> = held
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    let named: BTreeSet<String> = made.keys().cloned().collect();
    assert_eq!(held, named, "CANVAS_ASSETS=overwrite writes them again");
    for (name, bytes) in &made {
        let is_same = std::fs::read(at().join(name)).unwrap() == *bytes;
        assert!(is_same, "{name}: CANVAS_ASSETS=overwrite writes them again");
        assert!(bytes.len() < 20_000, "{name} is {} bytes", bytes.len());
    }
}

#[test]
fn every_refusal_is_met_by_a_file_with_one_fault() {
    for fault in FAULTS {
        let refused = inspect(&(fault.made)(true)).map(|_| ()).unwrap_err();
        assert_eq!(refused.reason.as_str(), fault.reason);
    }
    let met: BTreeSet<&str> = FAULTS.iter().map(|fault| fault.reason).collect();
    let bounds = BOUNDS.iter().map(|bound| &bound.refusal);
    let there: BTreeSet<&str> = REFUSALS
        .iter()
        .chain(bounds)
        .map(|refusal| refusal.reason.as_str())
        .collect();
    assert_eq!(met, there);
    assert_eq!(FAULTS.len(), REFUSALS.len() + BOUNDS.len(), "one of each");
}

#[test]
fn every_rule_has_a_file_that_keeps_it_and_one_that_breaks_it() {
    for rule in RULES {
        let found = [false, true].map(|broken| inspect(&(rule.made)(broken)).map(|_| ()));
        let [kept, broken] = found.map(|it| it.map_err(|why| why.reason.as_str().to_owned()));
        assert_eq!(kept, Ok(()), "{}", rule.kept);
        assert_eq!(broken, Err(rule.reason.to_owned()), "{}", rule.broken);
    }
}

#[test]
fn the_same_file_without_its_fault_is_taken() {
    for fault in FAULTS {
        let whole = inspect(&(fault.made)(false)).map(|_| ());
        assert_eq!(whole, Ok(()), "{}", fault.reason);
    }
}
