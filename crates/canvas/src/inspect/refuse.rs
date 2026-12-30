// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why an asset is refused, in fixed words: a bound says how much there may
//! be and never how much there is, and nothing of a file is repeated.

use prima::{Class, Reason, Refusal};

const fn refused(reason: &'static str, says: &'static str) -> Refusal {
    Refusal::new(Class::InvalidArgument, Reason::new(reason), says)
}

/// The most there may be of something, and what is said of more.
pub(super) struct Bound {
    pub(super) most: u64,
    pub(super) refusal: Refusal,
}

impl Bound {
    const fn new(most: u64, reason: &'static str, says: &'static str) -> Self {
        Self {
            most,
            refusal: refused(reason, says),
        }
    }

    pub(super) fn holds(self, is: u64) -> Result<(), Refusal> {
        if is <= self.most {
            Ok(())
        } else {
            Err(self.refusal)
        }
    }
}

/// How many `items` there are, as a bound counts them.
pub(super) fn many<T>(items: &[T]) -> u64 {
    u64::try_from(items.len()).unwrap_or(u64::MAX)
}

/// The sum of `counts`. One past what a number holds is the most it holds,
/// which is past every bound.
pub(super) fn total(counts: impl IntoIterator<Item = u64>) -> u64 {
    counts.into_iter().fold(0, u64::saturating_add)
}

macro_rules! refusals {
    ($($name:ident, $reason:literal, $says:literal;)+) => {
        $(pub(super) const $name: Refusal = refused($reason, $says);)+

        /// Every refusal that is of no bound.
        #[cfg(test)]
        pub(super) const REFUSALS: &[Refusal] = &[$($name),+];
    };
}

macro_rules! bounds {
    ($($name:ident, $most:expr, $reason:literal, $says:literal;)+) => {
        $(pub(super) const $name: Bound = Bound::new($most, $reason, $says);)+

        #[cfg(test)]
        pub(super) const BOUNDS: &[Bound] = &[$($name),+];
    };
}

refusals! {
    UNKNOWN, "asset_unknown", "That file is not a model or a picture a canvas takes.";

    CONTAINER, "asset_container_broken", "This model's file is cut short or put together wrong.";
    VERSION, "asset_version_unknown", "This model is not glTF 2.0.";
    UNREADABLE, "asset_description_unreadable", "This model's description cannot be read.";
    TWICE, "asset_member_twice", "This model's description gives one member twice.";
    MALFORMED, "asset_malformed", "This model is not put together as glTF says.";
    ELSEWHERE, "asset_data_elsewhere", "This model names data outside its own file.";
    BEYOND, "asset_data_beyond", "This model names data past the end of what its file holds.";
    NEEDS, "asset_extension_needed", "This model needs a glTF extension that is not drawn here. Compressed and quantized geometry need one.";
    EXTENSION, "asset_extension_broken", "One of this model's extensions breaks its own rules.";
    INDEX, "asset_index_beyond", "This model names a point or a joint it does not have.";
    ENDLESS, "asset_number_endless", "This model holds a number that is not finite.";
    TREE, "asset_not_a_tree", "This model's parts are not a tree.";
    WIDE, "asset_too_wide", "A model reaches at most 10 km from its middle.";

    PICTURE, "asset_picture_unreadable", "This picture does not say what it is or how large.";
    TEXTURE, "asset_texture_broken", "This texture's file is cut short or put together wrong.";
    FLAT, "asset_texture_not_flat", "A texture is one flat picture.";
    EDGES, "asset_texture_edges", "A texture's edges are multiples of 4 pixels.";
    LEVELS, "asset_texture_levels", "A texture has 1 to 13 levels, and no more than its longer edge can have.";
    ENCODING, "asset_texture_encoding", "A texture is ETC1S under BasisLZ, or UASTC, plain or under Zstandard.";
    LEVEL_SIZE, "asset_texture_level_size", "This texture's levels are not of the size its edges give.";
    TURNED, "asset_texture_turned", "A texture begins at its top left.";
    SWAPPED, "asset_texture_swapped", "A texture's channels are red, green, blue and alpha, in that order.";
}

const MIB: u64 = 1024 * 1024;

bounds! {
    BYTES, 20_000_000, "asset_bytes", "A model or a picture is at most 20 MB.";
    EDGE, 4_096, "asset_picture_edge", "A picture is at most 4,096 pixels on each edge.";
    TEXTURE_BYTES, 192 * MIB, "asset_texture_memory", "A model's pictures take at most 192 MiB once they are decoded, each as often as it is read another way.";
    GEOMETRY_BYTES, 96 * MIB, "asset_geometry_memory", "A model's geometry takes at most 96 MiB, its shapes at 16 bytes for each point they move or turn.";
    DRAW, 1_000_000, "asset_drawn", "A model can draw at most 500,000 triangles or 1,000,000 points or line indices. Triangles count twice toward the combined limit.";
    VERTICES, 1_000_000, "asset_vertices", "Reduce this model to at most 1,000,000 vertices.";
    NODES, 4_096, "asset_nodes", "A model has at most 4,096 nodes.";
    JOINTS, 256, "asset_joints", "A model's skin has at most 256 joints.";
    NAMES, 256 * 1024, "asset_names_long", "What a model calls its parts and its movements is at most 256 KiB together.";
    PLAYS, 64, "asset_movements", "A model has at most 64 movements.";
    MORPHS, 128, "asset_morphs", "A model's mesh has at most 128 morph targets.";
    MORPH_WORK, 8_000_000, "asset_morph_work", "A model's starting shapes take at most 8,000,000 point adjustments.";

    DESCRIPTION, 4 * MIB, "asset_description_long", "A model's description is at most 4 MiB.";
    DEPTH, 64, "asset_description_deep", "A model's description is nested at most 64 levels.";
    ACCESSORS, 16_384, "asset_accessors", "A model has at most 16,384 accessors.";
    ELEMENTS, 3_000_000, "asset_elements", "A model's accessor has at most 3,000,000 elements.";
    MESHES, 1_024, "asset_meshes", "A model has at most 1,024 meshes.";
    PRIMITIVES, 2_048, "asset_primitives", "A model has at most 2,048 primitives.";
    MATERIALS, 256, "asset_materials", "A model has at most 256 materials.";
    TEXTURES, 128, "asset_textures", "A model has at most 128 textures.";
    PICTURES, 64, "asset_pictures", "A model has at most 64 pictures.";
    SKINS, 32, "asset_skins", "A model has at most 32 skins.";
    CHANNELS, 4_096, "asset_channels", "A model's movements have at most 4,096 channels.";
    KEYFRAMES, 1_000_000, "asset_keyframes", "A model's movements have at most 1,000,000 keyframes.";
    SPRINGS, 256, "asset_springs", "An avatar has at most 256 springs.";
    SPRING_JOINTS, 1_024, "asset_spring_joints", "An avatar's springs have at most 1,024 joints.";
    COLLIDERS, 256, "asset_colliders", "An avatar has at most 256 colliders.";
}
