// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's Aqua remembers: what was said and done, captured once it
//! is committed and recalled under the rights its person has now.
//!
//! It names no part of `aqua`. What it captures comes through
//! `CaptureSource`, once the record that says so is there to react to. It is
//! written down in that commit, made findable behind it, and found through
//! the seats its person has as they ask.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("aqua-memory's `testkit` feature is for tests: a release build must not enable it");

mod capture;
mod consumers;
mod embed;
mod handlers;
mod learned;
mod memory;
#[path = "gen.rs"]
pub mod ops;
mod publish;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;
mod words;

use std::sync::Arc;

use arca::{Consumer, Quota};
use opus::Opus;
use prima::Refusal;
use prima::task::{BoxFuture, Exit};
use sanctum::Sanctum;

use consumers::{Capture, Purge, Ran};
use publish::Publish;

pub use capture::{CaptureScope, CaptureSource};
pub use consumers::MESSAGE_POSTED;
pub use embed::{Embedder, Meaning};
pub use learned::Kind;
pub use memory::{MAX_HITS, Memory, MemoryHit, RecallQuery};

/// Memory's tables and what it hears of in the home's outbox, for
/// `Store::open`. It says nothing there itself.
pub const DOMAIN: arca::DomainSpec =
    arca::DomainSpec::of::<tables::AquaMemoryTables>().consuming(&[
        <Capture as Consumer>::SPEC,
        <Publish as Consumer>::SPEC,
        <Purge as Consumer>::SPEC,
    ]);

pub struct AquaMemory {
    sanctum: Arc<Sanctum>,
    runs: Arc<dyn Ran>,
    source: Arc<dyn CaptureSource>,
    embedder: Option<Arc<dyn Embedder>>,
}

impl AquaMemory {
    /// What is remembered is rows and no blob, so `quota` is asked nothing.
    pub fn new(
        sanctum: Arc<Sanctum>,
        opus: Arc<Opus>,
        source: Arc<dyn CaptureSource>,
        _quota: Arc<dyn Quota>,
    ) -> Self {
        Self::of(sanctum, opus, source)
    }

    fn of(sanctum: Arc<Sanctum>, runs: Arc<dyn Ran>, source: Arc<dyn CaptureSource>) -> Self {
        Self {
            sanctum,
            runs,
            source,
            embedder: None,
        }
    }

    /// The same, which finds by what `embedder` says things mean too. What
    /// was published without it is found by its words.
    #[must_use]
    pub fn embedded_by(mut self, embedder: Arc<dyn Embedder>) -> Self {
        self.embedder = Some(embedder);
        self
    }

    fn capture(&self) -> Capture {
        Capture {
            sanctum: self.sanctum.clone(),
            runs: self.runs.clone(),
            source: self.source.clone(),
        }
    }

    fn publish(&self) -> Publish {
        Publish::new(self.sanctum.clone(), self.embedder.clone())
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens, and nothing of Memory's is owed then: what was captured and
    /// not published is published once the home is open (`start`).
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts what Memory does by itself: it writes down what is said and
    /// done, publishes that, and deletes what an erased scope left.
    pub fn start(&self) {
        self.sanctum.consumes(self.capture());
        self.sanctum.consumes(Purge(self.sanctum.clone()));
        let (publish, store) = (Arc::new(self.publish()), self.sanctum.store().clone());
        let publishes = move |token| -> BoxFuture<'static, Exit> {
            let (publish, store) = (publish.clone(), store.clone());
            Box::pin(async move {
                publish.run(store, token).await;
                Exit::Done
            })
        };
        let tasks = self.sanctum.tasks();
        tasks.run(<Publish as Consumer>::SPEC.name, Box::new(publishes));
    }
}
