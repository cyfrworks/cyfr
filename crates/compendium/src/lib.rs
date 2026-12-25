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
pub use frames::{FrameFile, FramePolicy, Frames, SdkScript, content_type};
pub use manifest::MAX_MANIFEST_BYTES;
pub use seed::{SHIPPED, Seed, Shipped};

/// Compendium's tables and its own consumer, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::CompendiumTables>()
    .consuming(&[<seed::Fill as arca::Consumer>::SPEC]);

pub struct Compendium {
    sanctum: Arc<Sanctum>,
    #[expect(dead_code, reason = "nothing orders a build in this release")]
    builds: Arc<dyn BuildRunner>,
    #[expect(dead_code, reason = "a shipped entry is charged to nobody")]
    quota: Arc<dyn Quota>,
    shelf: entries::Shelf,
    /// What every athanor is filled with as it is made.
    shipped: Vec<Shipped>,
}

impl Compendium {
    /// `shipped` is what every athanor made from here on is filled with.
    pub fn new(
        sanctum: Arc<Sanctum>,
        builds: Arc<dyn BuildRunner>,
        quota: Arc<dyn Quota>,
        shipped: Vec<Shipped>,
    ) -> Self {
        let shelf = entries::Shelf::Stored;
        Self {
            sanctum,
            builds,
            quota,
            shelf,
            shipped,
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

    /// Loading the entries a release ships into an athanor.
    pub fn seed(&self) -> Seed<'_> {
        Seed { shelf: &self.shelf }
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens. No build is left running: nothing here starts one.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts Compendium's own consumer, which fills each athanor as it is
    /// made.
    pub fn start(self: &Arc<Self>) {
        self.sanctum.consumes(seed::Fill(self.clone()));
    }
}
