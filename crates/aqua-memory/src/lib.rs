// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's Aqua remembers: what was said and done, captured once it
//! is committed and recalled under the rights its person has now.
//!
//! It names no part of `aqua`. What it captures comes through
//! `CaptureSource`.
#![forbid(unsafe_code)]
#![expect(
    dead_code,
    unused_variables,
    reason = "a signature whose body is `todo!()` uses neither its arguments nor its fields"
)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("aqua-memory's `testkit` feature is for tests: a release build must not enable it");

mod capture;
mod memory;
#[path = "gen.rs"]
pub mod ops;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;

use std::sync::Arc;

use arca::Quota;
use opus::Opus;
use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::Sanctum;

pub use capture::{CaptureScope, CaptureSource};
pub use memory::{Memory, MemoryHit, RecallQuery};

/// Memory's tables, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::AquaMemoryTables>();

pub struct AquaMemory {
    sanctum: Arc<Sanctum>,
    opus: Arc<Opus>,
    capture: Arc<dyn CaptureSource>,
    quota: Arc<dyn Quota>,
}

impl AquaMemory {
    pub fn new(
        sanctum: Arc<Sanctum>,
        opus: Arc<Opus>,
        capture: Arc<dyn CaptureSource>,
        quota: Arc<dyn Quota>,
    ) -> Self {
        Self {
            sanctum,
            opus,
            capture,
            quota,
        }
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens. Nothing is captured in this release, so nothing of it is left
    /// halfway.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts Memory's own consumers. It has none: no record of this release
    /// says that something was said.
    pub fn start(&self) {}
}
