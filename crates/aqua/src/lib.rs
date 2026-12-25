// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One person's assistant: their threads, the messages in every thread, and
//! the turns that answer them.
//!
//! `aqua-core` decides what a turn does next. This crate commits each
//! decision, does it, and tells the core what came of it.
#![forbid(unsafe_code)]
#![expect(
    dead_code,
    unused_variables,
    reason = "a signature whose body is `todo!()` uses neither its arguments nor its fields"
)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("aqua's `testkit` feature is for tests: a release build must not enable it");

mod aloud;
mod handlers;
mod messages;
#[path = "gen.rs"]
pub mod ops;
pub mod ports;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;

use std::sync::Arc;

use arca::Quota;
use compendium::Compendium;
use opus::Opus;
use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::Sanctum;

pub use aloud::{Aloud, OpenStep};
pub use messages::Messages;

/// Aqua's tables, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::AquaTables>();

pub struct Aqua {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    quota: Arc<dyn Quota>,
}

impl Aqua {
    pub fn new(
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        opus: Arc<Opus>,
        quota: Arc<dyn Quota>,
    ) -> Self {
        Self {
            sanctum,
            compendium,
            opus,
            quota,
        }
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        todo!()
    }

    /// Starts Aqua's own consumers and the runner of each thread.
    pub fn start(&self) {
        todo!()
    }
}
