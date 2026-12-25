// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach.

/// Marks a statement as this crate's.
pub(crate) enum AquaMemoryTables {}

arca::domain! {
    AquaMemoryTables, prefix = "aqua_memory_", after = ["sanctum_", "opus_"];
    migrations = "migrations/";
    tables {}
}

arca::statements! { AquaMemoryTables; }
