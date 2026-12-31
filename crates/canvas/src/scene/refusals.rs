// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a batch is refused, in fixed words. None of these says what is on a
//! canvas, not a name, a value, a count or a revision, but for three: that an
//! asset has a name already, that one is of another kind than it is to be
//! shown as, and that a revision is somebody else's. Of the asset a turn is
//! told with its sources. What depends on a node that is stored is an answer
//! (`changed`), and never one of these.

use prima::{Class, Reason, Refusal};

const fn no(reason: &'static str, message: &'static str) -> Refusal {
    Refusal::new(Class::InvalidArgument, Reason::new(reason), message)
}

/// The same refusal, saying which operation of the batch it is of, from 1:
/// that much its caller wrote.
pub(crate) fn at(nth: usize, why: Refusal) -> Refusal {
    Refusal {
        message: format!("Operation {}: {}", nth + 1, why.message).into(),
        ..why
    }
}

pub(crate) const BATCH_TOO_LONG: Refusal = no("batch_too_long", "A batch holds at most 128 KiB.");
pub(crate) const NAME: Refusal = no("name_unreadable", "A name is 1 to 64 of a-z, 0-9, _ and -.");
pub(crate) const TEXT: Refusal = no(
    "text_unshown",
    "Text holds no control characters but line feed and tab, and none that turns the order of others.",
);
pub(crate) const COLOR: Refusal = no(
    "color_unknown",
    "A colour is #rrggbb or the name of a theme colour.",
);
pub(crate) const DIGEST: Refusal = no(
    "digest_unreadable",
    "A digest is sha256: and 64 lowercase hexadecimal digits.",
);
pub(crate) const KEY_TWICE: Refusal = no(
    "key_given_twice",
    "Each entry of a list goes by a key of its own.",
);
pub(crate) const ADDED_TWICE: Refusal =
    no("node_added_twice", "One batch adds a name at most once.");
pub(crate) const UNDO_ALONE: Refusal = no("undo_not_alone", "An undo is alone in its batch.");
pub(crate) const INCOMPLETE: Refusal = no(
    "node_incomplete",
    "This lacks something an item of its kind needs.",
);
pub(crate) const INCONSISTENT: Refusal = no(
    "node_inconsistent",
    "What this says of the item does not go together.",
);
pub(crate) const WITHOUT: Refusal = no(
    "property_unknown",
    "An item of this kind has nothing of that name to be without.",
);
pub(crate) const PART: Refusal = no(
    "part_unreadable",
    "A part goes by its place in the model's file, written without a sign or a zero before it: parts.3.",
);
pub(crate) const NO_RECTANGLE: Refusal = no(
    "node_has_no_rectangle",
    "A thing in a scene has a pose, and a connector goes where its ends are: neither takes a rectangle.",
);
pub(crate) const REMOVED_HERE: Refusal = no(
    "names_what_it_removed",
    "The batch names something it removes itself.",
);
pub(crate) const HOLDS_ITSELF: Refusal = no("holds_itself", "Nothing holds on to itself.");
pub(crate) const INSIDE_ITSELF: Refusal = no("inside_itself", "Nothing is inside itself.");
pub(crate) const NOT_HELD: Refusal = no(
    "container_does_not_hold",
    "What this is put inside does not hold things of its kind.",
);
pub(crate) const COMES_BACK: Refusal = no(
    "chain_comes_back",
    "What is placed by another is never what that one is placed by.",
);
pub(crate) const APART: Refusal = no(
    "not_side_by_side",
    "Items are aligned to one beside them, in the same container.",
);
pub(crate) const NAMES_NOTHING: Refusal = no(
    "names_nothing",
    "This would leave a name on the canvas that names nothing.",
);
pub(crate) const ASSET_TAKEN: Refusal = no(
    "asset_name_taken",
    "An asset never changes: bring other bytes under another name.",
);
pub(crate) const NOT_ITS_KIND: Refusal = no(
    "asset_of_another_kind",
    "A model shows a .glb or a .vrm, an image a PNG, a JPEG or a WebP, and a material a picture.",
);
pub(crate) const NOT_YOURS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("undo_not_yours"),
    "A person undoes what they or their Aqua did, and an Aqua what it did itself.",
);
pub(crate) const HISTORY_GONE: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("history_gone"),
    "That is too long ago to be undone.",
);
pub(crate) const REVISION_UNKNOWN: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("revision_unknown"),
    "The canvas has not come that far. Read it again.",
);
pub(crate) const DISCLOSURE_TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("disclosure_too_long"),
    "This is more than a card shows, which is 32 facts of 512 characters, and your person is asked about all of it. Draw less at a time, or leave it to them.",
);

/// A bound of §4.4, by its fixed limit and never by how much there is.
macro_rules! bounds {
    ($($name:ident, $reason:literal, $message:literal;)+) => {$(
        pub(crate) const $name: Refusal = no($reason, $message);
    )+};
}

bounds! {
    WRITES, "batch_does_too_much", "One batch changes at most 20,000 items, properties and entries of lists.";
    FILLS, "fills_too_much", "The fills of one batch go over at most 20,000,000 rows of blocks together. Draw fewer or smaller ones at a time.";
    NODES, "too_many_nodes", "A canvas holds at most 5,000 items.";
    BYTES, "canvas_too_large", "A canvas holds at most 4 MiB.";
    NODE, "node_too_large", "An item, with the facts of every asset it names, is at most 24 KiB.";
    DEPTH, "too_deep", "Containers are at most 8 deep.";
    CHILDREN, "too_many_inside", "A container holds at most 500 items.";
    ENTRIES, "too_many_entries", "This list holds no more entries.";
    SCENES, "too_many_scenes", "A canvas holds at most 8 scenes.";
    SCENE_NODES, "scene_too_many_nodes", "A scene holds at most 1,000 items.";
    LIGHTS, "scene_too_many_lights", "A scene holds at most 8 lights.";
    VOXEL_BLOCKS, "voxels_too_many_blocks", "At most 262,144 blocks are left standing.";
    COPIES, "too_many_copies", "One solid is copied at most 10,000 times.";
    SCENE_COPIES, "scene_too_many_copies", "The solids of one scene are copied at most 50,000 times.";
    ASSETS, "too_many_assets", "A canvas holds at most 64 assets.";
    ASSET_BYTES, "assets_too_large", "The assets of a canvas are at most 200 MB together.";
    SCENE_DRAWN, "scene_too_much_geometry", "A scene can draw at most 1,500,000 triangles or 3,000,000 points or line indices. Triangles count twice toward the combined limit.";
    SCENE_TEXTURES, "scene_textures_too_large", "The pictures of a scene take at most 256 MiB once decoded.";
    SCENE_GEOMETRY, "scene_geometry_too_large", "The shapes of a scene take at most 256 MiB.";
}
