// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the bytes of an asset are, and what they cost to draw.
//!
//! The bytes are anybody's, and they alone decide: neither a file's name nor
//! what it says of its own kind does. They are read and never decoded: no
//! pixel, no block of a texture and no compressed vertex. A file that is
//! past a bound, or that does not hold what it names, is refused, so that
//! whoever draws one that is not has nothing left to check but its own
//! budget.
#![cfg_attr(
    not(test),
    deny(
        clippy::arithmetic_side_effects,
        clippy::expect_used,
        clippy::indexing_slicing,
        clippy::panic,
        clippy::unwrap_used
    )
)]

mod accessor;
mod avatar;
mod bytes;
mod container;
#[cfg(test)]
mod files;
#[cfg(test)]
mod fixtures;
mod form;
mod json;
mod ktx2;
mod material;
mod model;
mod picture;
mod place;
mod refuse;
mod tags;
#[cfg(test)]
mod tests;

use prima::Refusal;

use crate::ops;
pub(crate) use json::Json;

/// What some bytes are, and what they cost to draw.
pub(crate) struct Inspected {
    pub(crate) media: ops::canvas::Media,
    /// Of a picture or a texture, in pixels.
    pub(crate) edges: Option<(u32, u32)>,
    /// Of its pictures once they are decoded.
    pub(crate) texture_bytes: u64,
    pub(crate) model: Option<Model>,
}

pub(crate) struct Model {
    pub(crate) facts: ops::canvas::ModelFacts,
    /// Every glTF node that draws a mesh, by `node_index`, in that order,
    /// with its name where it has one of 1 to 128 characters.
    pub(crate) parts: Vec<ops::canvas::Part>,
    /// The names of its movements that have one of 1 to 128 characters, in
    /// the file's order.
    pub(crate) plays: Vec<String>,
}

/// Refuses a file of so many bytes that none of them has to be read for it.
pub(crate) fn may_be(size: u64) -> Result<(), Refusal> {
    refuse::BYTES.holds(size)
}

/// Decides by the bytes alone. Total: any bytes are an answer or a refusal.
pub(crate) fn inspect(bytes: &[u8]) -> Result<Inspected, Refusal> {
    may_be(refuse::many(bytes))?;
    if bytes.starts_with(container::MAGIC) {
        return model::inspect(bytes);
    }
    let picture = picture::read(bytes).ok_or(refuse::UNKNOWN)??;
    refuse::TEXTURE_BYTES.holds(picture.bytes)?;
    Ok(Inspected {
        media: picture.media,
        edges: Some(picture.edges),
        texture_bytes: picture.bytes,
        model: None,
    })
}

/// Whether one mesh's tags are whole. `mesh` is one of a description's
/// `meshes`, and `triangles` is how many each of its primitives draws, in
/// their order.
pub(crate) fn tags_are_whole(mesh: &Json<'_>, triangles: &[u64]) -> bool {
    tags::are_whole(mesh, triangles)
}
