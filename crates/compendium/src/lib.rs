// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a reagent or a tincture is, which versions an athanor holds, and
//! what a tincture's frame may do.
//!
//! Compendium parses what strangers wrote and runs none of it.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("compendium's `testkit` feature is for tests: a release build must not enable it");

mod builds;
mod entries;
mod frames;
mod handlers;
mod manifest;
#[path = "gen.rs"]
pub mod ops;
pub mod ports;
mod rows;
mod seed;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;

use std::sync::Arc;

use arca::Quota;
use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::Sanctum;

pub use builds::{BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Toolchain};
pub use entries::{Entries, EntryView, Need, Runnable};
pub use frames::{FrameFile, FramePolicy, Frames, SdkScript};
pub use manifest::MAX_MANIFEST_BYTES;
pub use rows::Rows;
pub use seed::{SHIPPED, Seed, Shipped};

/// Compendium's tables, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::CompendiumTables>();

pub struct Compendium {
    sanctum: Arc<Sanctum>,
    #[expect(dead_code, reason = "nothing orders a build in this release")]
    builds: Arc<dyn BuildRunner>,
    #[expect(dead_code, reason = "a shipped entry is charged to nobody")]
    quota: Arc<dyn Quota>,
    shelf: entries::Shelf,
}

impl Compendium {
    /// Compendium over `rows`, the rows of this opening, which whatever
    /// answers the Gate for it (`ports::Facts`) was made with too.
    pub fn new(
        sanctum: Arc<Sanctum>,
        builds: Arc<dyn BuildRunner>,
        quota: Arc<dyn Quota>,
        rows: Rows,
    ) -> Self {
        let shelf = entries::Shelf::Stored(rows.0);
        Self {
            sanctum,
            builds,
            quota,
            shelf,
        }
    }

    pub fn entries(&self) -> Entries<'_> {
        Entries { shelf: &self.shelf }
    }

    pub fn frames(&self) -> Frames<'_> {
        Frames {
            shelf: &self.shelf,
            sanctum: &self.sanctum,
        }
    }

    /// The entries a release ships, and loading them into an athanor.
    pub fn seed(&self) -> Seed<'_> {
        Seed { shelf: &self.shelf }
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens. No build is left running: nothing here starts one.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts Compendium's own consumers. It has none: an athanor is filled
    /// by whoever makes it (`Seed::fill`).
    pub fn start(&self) {}
}
