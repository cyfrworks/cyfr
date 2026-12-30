// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a surface looks like, held to the rules of glTF and of the
//! extensions a canvas knows: every factor within its range, and every
//! texture one the file has. An extension that is not among them is not
//! read, wherever it stands.

use std::collections::BTreeSet;
use std::ops::RangeInclusive;

use super::form::{
    ANY, NOT_NEGATIVE, Read, SHARE, extension, flag, member, named, needed, number, numbers,
    object, place, text, whole, word,
};
use super::json::Json;
use super::picture::Picture;
use super::refuse::EXTENSION;

/// The extensions there are. A file that requires another is refused.
pub(super) const EXTENSIONS: [&str; 14] = [
    "KHR_materials_unlit",
    "KHR_materials_emissive_strength",
    "KHR_materials_ior",
    "KHR_materials_specular",
    "KHR_materials_clearcoat",
    "KHR_materials_sheen",
    "KHR_materials_transmission",
    "KHR_texture_basisu",
    "KHR_texture_transform",
    "VRM",
    "VRMC_vrm",
    "VRMC_materials_mtoon",
    "VRMC_springBone",
    "VRMC_node_constraint",
];

/// What one object of a material may say.
struct Rules {
    /// Its factors that are one number.
    factors: &'static [(&'static str, RangeInclusive<f64>)],
    /// Its colours of three numbers.
    colours: &'static [(&'static str, RangeInclusive<f64>)],
    textures: &'static [&'static str],
}

const CORE: Rules = Rules {
    factors: &[("alphaCutoff", NOT_NEGATIVE)],
    colours: &[("emissiveFactor", SHARE)],
    textures: &["normalTexture", "occlusionTexture", "emissiveTexture"],
};

const METAL: Rules = Rules {
    factors: &[("metallicFactor", SHARE), ("roughnessFactor", SHARE)],
    colours: &[],
    textures: &["baseColorTexture", "metallicRoughnessTexture"],
};

const EXTENDED: [(&str, Rules); 7] = [
    (
        "KHR_materials_unlit",
        Rules {
            factors: &[],
            colours: &[],
            textures: &[],
        },
    ),
    (
        "KHR_materials_emissive_strength",
        Rules {
            factors: &[("emissiveStrength", NOT_NEGATIVE)],
            colours: &[],
            textures: &[],
        },
    ),
    (
        "KHR_materials_specular",
        Rules {
            factors: &[("specularFactor", SHARE)],
            colours: &[("specularColorFactor", NOT_NEGATIVE)],
            textures: &["specularTexture", "specularColorTexture"],
        },
    ),
    (
        "KHR_materials_clearcoat",
        Rules {
            factors: &[
                ("clearcoatFactor", SHARE),
                ("clearcoatRoughnessFactor", SHARE),
            ],
            colours: &[],
            textures: &[
                "clearcoatTexture",
                "clearcoatRoughnessTexture",
                "clearcoatNormalTexture",
            ],
        },
    ),
    (
        "KHR_materials_sheen",
        Rules {
            factors: &[("sheenRoughnessFactor", SHARE)],
            colours: &[("sheenColorFactor", SHARE)],
            textures: &["sheenColorTexture", "sheenRoughnessTexture"],
        },
    ),
    (
        "KHR_materials_transmission",
        Rules {
            factors: &[("transmissionFactor", SHARE)],
            colours: &[],
            textures: &["transmissionTexture"],
        },
    ),
    (
        "VRMC_materials_mtoon",
        Rules {
            factors: &[
                ("shadingShiftFactor", ANY),
                ("shadingToonyFactor", SHARE),
                ("giEqualizationFactor", SHARE),
                ("parametricRimFresnelPowerFactor", NOT_NEGATIVE),
                ("parametricRimLiftFactor", ANY),
                ("rimLightingMixFactor", SHARE),
                ("outlineWidthFactor", NOT_NEGATIVE),
                ("outlineLightingMixFactor", SHARE),
                ("uvAnimationScrollXSpeedFactor", ANY),
                ("uvAnimationScrollYSpeedFactor", ANY),
                ("uvAnimationRotationSpeedFactor", ANY),
                ("renderQueueOffsetNumber", -9.0..=9.0),
            ],
            colours: &[
                ("shadeColorFactor", SHARE),
                ("matcapFactor", SHARE),
                ("parametricRimColorFactor", SHARE),
                ("outlineColorFactor", SHARE),
            ],
            textures: &[
                "shadeMultiplyTexture",
                "shadingShiftTexture",
                "matcapTexture",
                "rimMultiplyTexture",
                "outlineWidthMultiplyTexture",
                "uvAnimationMaskTexture",
            ],
        },
    ),
];

impl Rules {
    fn check(&self, said: &Json<'_>, textures: &[Json<'_>]) -> Read<()> {
        for (name, range) in self.factors {
            number(said, name, range)?;
        }
        for (name, range) in self.colours {
            numbers::<3>(said, name, range)?;
        }
        for name in self.textures {
            if let Some(info) = object(said, name)? {
                laid(info, textures)?;
            }
        }
        Ok(())
    }
}

/// Holds one material to its rules, among a file's `textures`.
pub(super) fn check(material: &Json<'_>, textures: &[Json<'_>]) -> Read<()> {
    text(material, "name")?;
    CORE.check(material, textures)?;
    word(material, "alphaMode", &["OPAQUE", "MASK", "BLEND"])?;
    flag(material, "doubleSided")?;
    if let Some(metal) = object(material, "pbrMetallicRoughness")? {
        METAL.check(metal, textures)?;
        numbers::<4>(metal, "baseColorFactor", &SHARE)?;
    }
    extended(material, textures).map_err(|_| EXTENSION)
}

fn extended(material: &Json<'_>, textures: &[Json<'_>]) -> Read<()> {
    for (name, rules) in &EXTENDED {
        if let Some(said) = extension(material, name)? {
            rules.check(said, textures)?;
        }
    }
    if let Some(said) = extension(material, "KHR_materials_ior")? {
        // Nothing bends light less than a void does, which is 1, and 0 is
        // the extension's own word for a surface that only reflects.
        member(said, "ior", |ior| {
            ior.as_number().filter(|ior| *ior == 0.0 || *ior >= 1.0)
        })?;
    }
    if let Some(toon) = extension(material, "VRMC_materials_mtoon")? {
        flag(toon, "transparentWithZWrite")?;
        let widths = ["none", "worldCoordinates", "screenCoordinates"];
        word(toon, "outlineWidthMode", &widths)?;
    }
    Ok(())
}

/// Where a material names a texture a screen draws by: in itself or in which
/// of its members, by which name, and whether for its colours. The first is
/// all that is drawn of a surface nothing lights.
const SLOTS: [(&str, &str, bool); 13] = [
    (METAL_OF, "baseColorTexture", true),
    ("", "emissiveTexture", true),
    ("KHR_materials_specular", "specularColorTexture", true),
    ("KHR_materials_sheen", "sheenColorTexture", true),
    (METAL_OF, "metallicRoughnessTexture", false),
    ("", "normalTexture", false),
    ("", "occlusionTexture", false),
    ("KHR_materials_specular", "specularTexture", false),
    ("KHR_materials_clearcoat", "clearcoatTexture", false),
    (
        "KHR_materials_clearcoat",
        "clearcoatRoughnessTexture",
        false,
    ),
    ("KHR_materials_clearcoat", "clearcoatNormalTexture", false),
    ("KHR_materials_sheen", "sheenRoughnessTexture", false),
    ("KHR_materials_transmission", "transmissionTexture", false),
];
const METAL_OF: &str = "pbrMetallicRoughness";
/// How many sets of texture places a screen draws by, the first ones.
const SETS: u64 = 2;

/// How a texture is read, by glTF's own numbers, and whether as a colour.
type Way = ([u64; 4], bool);

/// How many times a desk holds each of `pictures`: once for each way the
/// materials of its file read it, and once where none does.
pub(super) fn uploads(
    materials: &[Json<'_>],
    textures: &[Json<'_>],
    samplers: &[Json<'_>],
    pictures: &[Picture],
) -> Read<Vec<u64>> {
    let mut ways: Vec<BTreeSet<Way>> = vec![BTreeSet::new(); pictures.len()];
    for material in materials {
        let is_unlit = extension(material, "KHR_materials_unlit")?.is_some();
        let drawn = if is_unlit { 1 } else { SLOTS.len() };
        for (of, name, is_colour) in SLOTS.iter().take(drawn) {
            let of = match *of {
                "" => Some(material),
                METAL_OF => object(material, METAL_OF)?,
                of => extension(material, of)?,
            };
            let info = of.map(|of| object(of, name)).transpose()?.flatten();
            let Some(info) = info.filter(|it| set_of(it).is_ok_and(|set| set < SETS)) else {
                continue;
            };
            let texture = needed(named(info, "index", textures)?)?;
            let basis = extension(texture, "KHR_texture_basisu")?;
            let basis = basis.map(|it| place(it, "source", pictures.len()));
            let shown = basis.transpose()?.flatten();
            let shown = shown.or(place(texture, "source", pictures.len())?);
            let shown = shown.and_then(|at| ways.get_mut(at).zip(pictures.get(at)));
            if let Some((ways, picture)) = shown {
                let read = read_by(named(texture, "sampler", samplers)?)?;
                ways.insert((read, *is_colour && picture.is_srgb));
            }
        }
    }
    let times = ways
        .iter()
        .map(|ways| u64::try_from(ways.len()).unwrap_or(u64::MAX));
    Ok(times.map(|times| times.max(1)).collect())
}

/// The set of texture places `info` lays its texture by.
fn set_of(info: &Json<'_>) -> Read<u64> {
    let moved = extension(info, "KHR_texture_transform")?;
    let moved = moved.map(|it| whole(it, "texCoord")).transpose()?.flatten();
    Ok(moved.or(whole(info, "texCoord")?).unwrap_or(0))
}

/// How `sampler` has a texture repeat and be filtered. What it does not say,
/// or says in no number of glTF's, is the first of each.
fn read_by(sampler: Option<&Json<'_>>) -> Read<[u64; 4]> {
    const WRAPS: &[u64] = &[10_497, 33_071, 33_648];
    let how = |name: &str, first: u64, known: &[u64]| -> Read<u64> {
        let said = sampler.map(|it| whole(it, name)).transpose()?.flatten();
        Ok(said.filter(|said| known.contains(said)).unwrap_or(first))
    };
    Ok([
        how("wrapS", 10_497, WRAPS)?,
        how("wrapT", 10_497, WRAPS)?,
        how("magFilter", 9_729, &[9_728])?,
        how("minFilter", 9_987, &[9_728, 9_729, 9_984, 9_985, 9_986])?,
    ])
}

/// Holds what names a texture, and says how it is laid, to its rules.
fn laid(info: &Json<'_>, textures: &[Json<'_>]) -> Read<()> {
    needed(named(info, "index", textures)?)?;
    whole(info, "texCoord")?;
    number(info, "scale", &ANY)?;
    number(info, "strength", &SHARE)?;
    transformed(info).map_err(|_| EXTENSION)
}

fn transformed(info: &Json<'_>) -> Read<()> {
    if let Some(moved) = extension(info, "KHR_texture_transform")? {
        numbers::<2>(moved, "offset", &ANY)?;
        numbers::<2>(moved, "scale", &ANY)?;
        number(moved, "rotation", &ANY)?;
        whole(moved, "texCoord")?;
    }
    Ok(())
}
