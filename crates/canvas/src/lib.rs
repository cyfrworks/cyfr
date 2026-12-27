// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a thread draws on: one document of things that have an address, which
//! people and their Aquas read, point at and change together.
//!
//! The document is data. Nothing in it runs, loads an address or carries
//! authority. `scene` has its rules, with nothing under them. Every handler
//! reaches a canvas's rows through the one door of `open`, and `commit` alone
//! writes them.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("canvas's `testkit` feature is for tests: a release build must not enable it");

mod act;
mod answers;
mod apply;
mod asset;
mod changes;
mod commit;
mod inspect;
mod open;
#[expect(
    clippy::large_enum_variant,
    reason = "an answer is made once and written out, and never kept in number"
)]
#[path = "gen.rs"]
pub mod ops;
mod ports;
mod presence;
mod purge;
mod read;
mod rows;
mod scene;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;
mod told;

use std::sync::Arc;

use arca::{AthanorTx, Blobs, Quota, Store};
use prima::task::BoxFuture;
use prima::{Refusal, Revision, Seq, ThreadId};
use sanctum::{Admitted, Event, Grant, Repeat, Sanctum, Source};
use tokio::sync::Semaphore;

use asset::Line;
use ops::canvas::{Change, Present};
use ops::{
    CanvasAct, CanvasActAnswer, CanvasApply, CanvasApplyAnswer, CanvasAsset, CanvasAssetAnswer,
    CanvasChanges, CanvasHandlers, CanvasPresence, CanvasRead, CanvasReadAnswer, CanvasTell,
    CanvasTellAnswer,
};
use presence::Presence;

pub use ports::{FileAt, Files, OwnThread, OwnThreadKind, OwnThreads};
pub use scene::act::{Answer, Said};
pub use told::{ACTED, Acted, Told};

/// Canvas's tables, what it says in the home's outbox and what it hears of
/// there, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::CanvasTables>()
    .emitting(&[ACTED])
    .consuming(&[<purge::Purge as arca::Consumer>::SPEC]);

/// How many files are looked into at once: each is held whole meanwhile.
const INSPECTED_AT_ONCE: usize = 2;

/// Every thread's canvas.
#[derive(Clone)]
pub struct Canvas {
    parts: Arc<Parts>,
}

/// What each handler works with.
struct Parts {
    sanctum: Arc<Sanctum>,
    files: Arc<dyn Files>,
    threads: Arc<dyn OwnThreads>,
    blobs: Blobs,
    inspecting: Arc<Semaphore>,
    line: Arc<Line>,
    presence: Arc<Presence>,
}

impl Parts {
    fn store(&self) -> &Store {
        self.sanctum.store()
    }
}

impl Canvas {
    /// Every one of these has to be there: a home whose canvas could not tell
    /// a thread of its own does not compile.
    pub fn new(
        sanctum: Arc<Sanctum>,
        files: Arc<dyn Files>,
        threads: Arc<dyn OwnThreads>,
        quota: Arc<dyn Quota>,
    ) -> Self {
        let blobs = sanctum.store().blobs(quota);
        Self {
            parts: Arc::new(Parts {
                sanctum,
                files,
                threads,
                blobs,
                inspecting: Arc::new(Semaphore::new(INSPECTED_AT_ONCE)),
                line: Arc::default(),
                presence: Arc::default(),
            }),
        }
    }

    /// Starts what Canvas does by itself.
    pub fn start(&self) {
        let sanctum = &self.parts.sanctum;
        sanctum.consumes(purge::Purge(sanctum.clone()));
    }

    /// What a person did at `revision` of `thread`, once: its row goes with
    /// it. It is for whoever is owed the record that said so, in the
    /// transaction that passes that.
    pub fn take_told(
        &self,
        rows: &AthanorTx<'_, '_>,
        thread: ThreadId,
        revision: Revision,
    ) -> Result<Option<Told>, Refusal> {
        told::take(rows, thread, revision)
    }
}

impl CanvasHandlers for Canvas {
    fn act(&self, call: Admitted<CanvasAct>) -> BoxFuture<'_, Result<CanvasActAnswer, Refusal>> {
        Box::pin(act::act(&self.parts, call))
    }

    fn act_repeat(
        &self,
        call: Repeat<CanvasAct>,
    ) -> BoxFuture<'_, Result<CanvasActAnswer, Refusal>> {
        Box::pin(act::repeat(&self.parts, call))
    }

    fn apply(
        &self,
        call: Admitted<CanvasApply>,
    ) -> BoxFuture<'_, Result<CanvasApplyAnswer, Refusal>> {
        Box::pin(apply::apply(&self.parts, call))
    }

    fn apply_repeat(
        &self,
        call: Repeat<CanvasApply>,
    ) -> BoxFuture<'_, Result<CanvasApplyAnswer, Refusal>> {
        Box::pin(apply::repeat(&self.parts, call))
    }

    fn asset(
        &self,
        call: Admitted<CanvasAsset>,
    ) -> BoxFuture<'_, Result<CanvasAssetAnswer, Refusal>> {
        Box::pin(asset::piece(&self.parts, call))
    }

    fn read(&self, call: Admitted<CanvasRead>) -> BoxFuture<'_, Result<CanvasReadAnswer, Refusal>> {
        Box::pin(read::read(&self.parts, call))
    }

    fn tell(&self, call: Admitted<CanvasTell>) -> BoxFuture<'_, Result<CanvasTellAnswer, Refusal>> {
        Box::pin(presence::tell(&self.parts, call))
    }

    fn changes(
        &self,
        grant: Grant<CanvasChanges>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Change>>, Refusal>> {
        Box::pin(changes::open(&self.parts, grant, after))
    }

    fn presence(
        &self,
        grant: Grant<CanvasPresence>,
        _after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Present>>, Refusal>> {
        Box::pin(presence::open(&self.parts, grant))
    }
}
