// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach.

/// Marks a statement as this crate's.
pub(crate) enum OpusTables {}

arca::domain! {
    OpusTables, prefix = "opus_", after = ["sanctum_", "compendium_"];
    migrations = "migrations/";
    tables {}
}

arca::statements! { OpusTables; }
