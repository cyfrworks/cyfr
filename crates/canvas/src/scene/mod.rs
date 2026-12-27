// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules of a canvas, with nothing under them: no clock, no row and no
//! file. They check a batch, do it, undo it, lay it out, say what it
//! discloses and what an answer was worked out from, and resolve what
//! somebody pointed at.

pub(crate) mod act;
mod back;
pub(crate) mod batch;
pub(crate) mod bounds;
pub(crate) mod check;
pub(crate) mod digests;
pub(crate) mod disclose;
pub(crate) mod doc;
pub(crate) mod draft;
pub(crate) mod kinds;
pub(crate) mod layout;
mod needs;
pub(crate) mod pointing;
pub(crate) mod refusals;
pub(crate) mod sources;
#[cfg(test)]
mod tests;
pub(crate) mod undo;
pub(crate) mod view;
pub(crate) mod voxels;
