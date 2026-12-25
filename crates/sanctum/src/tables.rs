// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum's own tables. Every one is a security table, so no other domain
//! reads it.

/// Marks a statement as Sanctum's.
pub(crate) enum SanctumTables {}

arca::domain! {
    SanctumTables, prefix = "sanctum_", after = [];
    migrations = "migrations/";
    tables {}
}

arca::statements! { SanctumTables; }
