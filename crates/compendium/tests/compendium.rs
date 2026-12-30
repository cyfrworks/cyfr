// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium as its callers see it: calls the Gate let through, on rows of
//! a home in memory, with a teller, builds and a registry that answer from a
//! script.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "compendium/activation.rs"]
mod activation;
#[path = "compendium/asked.rs"]
mod asked;
#[path = "compendium/builds.rs"]
mod builds;
#[path = "compendium/computing.rs"]
mod computing;
#[path = "compendium/doubles.rs"]
mod doubles;
#[path = "compendium/entries.rs"]
mod entries;
#[path = "compendium/follow.rs"]
mod follow;
#[path = "compendium/properties.rs"]
mod properties;
#[path = "compendium/registry.rs"]
mod registry;
#[path = "compendium/scrolls.rs"]
mod scrolls;
#[path = "compendium/seed.rs"]
mod seed;
#[path = "compendium/support.rs"]
mod support;
