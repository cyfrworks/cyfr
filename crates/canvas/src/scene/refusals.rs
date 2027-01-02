// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a batch is refused, in fixed words. None of these says what is on a
//! canvas, not a name, a value, a count or a revision, but for three: that an
//! asset has a name already, that one is of another kind than it is to be
//! shown as, and that a revision is somebody else's. What depends on a node
//! that is stored is an answer (`changed`), and never one of these, but for a
//! bound that is passed, for a row that is new to its table, and for a change
//! that says nothing. A turn is told each with the sources of what it may have
//! been found in (`apply`).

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

pub(crate) const BATCH_TOO_LONG: Refusal = no(
    "batch_too_long",
    "One set of changes can have at most 128 KiB.",
);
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
pub(crate) const KEY_TWICE: Refusal =
    no("key_given_twice", "Each entry of a list needs its own key.");
pub(crate) const ADDED_TWICE: Refusal = no(
    "node_added_twice",
    "One set of changes can add a name only once.",
);
pub(crate) const UNDO_ALONE: Refusal = no("undo_not_alone", "An undo has to be the only change.");
pub(crate) const INCOMPLETE: Refusal = no(
    "node_incomplete",
    "This is missing something that this kind of item needs.",
);
/// A row without cells is drawn empty, and whoever wrote it believes that it is
/// filled: a program may leave out what it was given under another name.
pub(crate) const ROW: Refusal = no(
    "row_without_cells",
    "A row of a table needs \"cells\": one text for each column, in the columns' order, such as \
     {\"key\": \"tea\", \"cells\": [\"Tea\", \"18\"]}.",
);
/// It would be called done, and whoever wrote it believes that what they meant
/// is there: a program may leave out what it was given under another name.
pub(crate) const NOTHING: Refusal = no(
    "set_changes_nothing",
    "This \"set\" changes nothing. What the item is to have goes in \"to\", under its kind, such as \
     {\"set\": {\"node\": \"n\", \"to\": {\"note\": {\"text\": \"Tea\"}}}}. Beside it, \"set\" takes name, rect, \
     align_to, locked, hidden and without, which takes something out.",
);
pub(crate) const INCONSISTENT: Refusal = no(
    "node_inconsistent",
    "These settings of the item don't go together.",
);
pub(crate) const WITHOUT: Refusal = no(
    "property_unknown",
    "This kind of item has nothing with that name to remove.",
);
pub(crate) const PART: Refusal = no(
    "part_unreadable",
    "Name a part by its number in the model's file, without a sign or a leading zero: parts.3.",
);
pub(crate) const NO_RECTANGLE: Refusal = no(
    "node_has_no_rectangle",
    "An item in a scene has a pose, and a connector goes where its ends are. Neither takes a \
     rectangle.",
);
pub(crate) const REMOVED_HERE: Refusal = no(
    "names_what_it_removed",
    "These changes use something that they also remove.",
);
pub(crate) const HOLDS_ITSELF: Refusal = no("holds_itself", "An item can't be attached to itself.");
pub(crate) const INSIDE_ITSELF: Refusal = no("inside_itself", "An item can't be inside itself.");
pub(crate) const NOT_HELD: Refusal = no(
    "container_does_not_hold",
    "This kind of item can't go inside that one.",
);
pub(crate) const COMES_BACK: Refusal = no(
    "chain_comes_back",
    "Two items can't each be placed by the other.",
);
pub(crate) const APART: Refusal = no(
    "not_side_by_side",
    "An item can only be aligned to one in the same container.",
);
pub(crate) const NAMES_NOTHING: Refusal = no(
    "names_nothing",
    "This would leave something on the canvas that refers to an item that is gone.",
);
pub(crate) const ASSET_TAKEN: Refusal = no(
    "asset_name_taken",
    "A file on the canvas can't be changed. Add the new one under another name.",
);
pub(crate) const NOT_ITS_KIND: Refusal = no(
    "asset_of_another_kind",
    "A model needs a .glb or .vrm file, an image a PNG, JPEG or WebP, and a material a picture.",
);
pub(crate) const NOT_YOURS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("undo_not_yours"),
    "You can only undo what you or your Aqua did, and your Aqua only what it did itself.",
);
pub(crate) const HISTORY_GONE: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("history_gone"),
    "That is too long ago to be undone.",
);
pub(crate) const REVISION_UNKNOWN: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("revision_unknown"),
    "The canvas has no such revision yet. Read it again.",
);
pub(crate) const DISCLOSURE_TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("disclosure_too_long"),
    "This is more than a card can show (32 facts of 512 characters), and your person is asked \
     about all of it. Draw less at a time, or leave it to them.",
);

/// A bound of §4.4, by its fixed limit and never by how much there is.
macro_rules! bounds {
    ($($name:ident, $reason:literal, $message:literal;)+) => {
        $(pub(crate) const $name: Refusal = no($reason, $message);)+

        /// Whether `why` can depend on all there is on a canvas: that a bound is
        /// passed, or that it has not reached a revision.
        pub(crate) fn is_of_all(why: &Refusal) -> bool {
            let reason = why.reason.as_str();
            reason == REVISION_UNKNOWN.reason.as_str() || [$($reason),+].contains(&reason)
        }
    };
}

bounds! {
    WRITES, "batch_does_too_much", "One set of changes can change at most 20,000 items, \
        properties and list entries.";
    FILLS, "fills_too_much", "The fills in one set of changes can cover at most 20,000,000 rows \
        of blocks together. Draw fewer or smaller ones at a time.";
    NODES, "too_many_nodes", "A canvas holds at most 5,000 items.";
    BYTES, "canvas_too_large", "A canvas holds at most 4 MiB.";
    NODE, "node_too_large", "An item, with the details of every file it uses, can have at most \
        24 KiB.";
    DEPTH, "too_deep", "Containers can be at most 8 deep.";
    CHILDREN, "too_many_inside", "A container holds at most 500 items.";
    ENTRIES, "too_many_entries", "This list is full.";
    SCENES, "too_many_scenes", "A canvas holds at most 8 scenes.";
    SCENE_NODES, "scene_too_many_nodes", "A scene holds at most 1,000 items.";
    LIGHTS, "scene_too_many_lights", "A scene holds at most 8 lights.";
    VOXEL_BLOCKS, "voxels_too_many_blocks", "At most 262,144 blocks can be left standing.";
    COPIES, "too_many_copies", "One solid can be copied at most 10,000 times.";
    SCENE_COPIES, "scene_too_many_copies", "The solids of one scene can be copied at most \
        50,000 times.";
    ASSETS, "too_many_assets", "A canvas holds at most 64 files.";
    ASSET_BYTES, "assets_too_large", "The files of a canvas can have at most 200 MB together.";
    SCENE_DRAWN, "scene_too_much_geometry", "A scene can draw at most 1,500,000 triangles or 3,000,000 points or line indices. Triangles count twice toward the combined limit.";
    SCENE_TEXTURES, "scene_textures_too_large", "The pictures of a scene can take at most 256 \
        MiB once decoded.";
    SCENE_GEOMETRY, "scene_geometry_too_large", "The shapes of a scene can take at most 256 MiB.";
}
