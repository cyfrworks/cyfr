// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a surface looks like, held to the rules of glTF and of the
//! extensions a canvas knows: every factor within its range, and every
//! texture one the file has. An extension that is not among them is not
//! read, wherever it stands.

use std::ops::RangeInclusive;

use super::form::{
    ANY, NOT_NEGATIVE, Read, SHARE, extension, flag, member, named, needed, number, numbers,
    object, text, whole, word,
};
use super::json::Json;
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
