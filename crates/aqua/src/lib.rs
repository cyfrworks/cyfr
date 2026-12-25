// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One person's assistant: their threads, the messages in every thread, and
//! the turns that answer them.
//!
//! `aqua-core` decides what a turn does next. This crate commits each
//! decision, does it, and tells the core what came of it.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("aqua's `testkit` feature is for tests: a release build must not enable it");

mod aloud;
mod brain;
mod engine;
mod events;
mod hand;
mod handlers;
mod messages;
#[path = "gen.rs"]
pub mod ops;
pub mod ports;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;
mod turns;

use std::sync::Arc;

use arca::Quota;
use compendium::Compendium;
use opus::Opus;
use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::Sanctum;

use engine::Engine;
use hand::Hand;

pub use aloud::{Aloud, OpenStep};
pub use messages::Messages;

/// Aqua's tables, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::AquaTables>();

pub struct Aqua {
    engine: Engine,
    #[expect(
        dead_code,
        reason = "a page's state is Compendium's, and no turn writes one"
    )]
    compendium: Arc<Compendium>,
    #[expect(dead_code, reason = "what a message may attach is charged to it")]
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
            engine: Engine {
                sanctum,
                opus,
                hand: Hand::default(),
            },
            compendium,
            quota,
        }
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens, and nothing of Aqua's is owed then: a turn the home was closed
    /// on is its person's row, which nobody enters without their right. The
    /// next message in its thread, or the next stop of it, ends that turn.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts what Aqua does by itself, which is nothing: a turn is carried
    /// on from the message it answers.
    pub fn start(&self) {}
}
