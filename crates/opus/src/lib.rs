// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Running things: a reagent's runs, their attempts, and what each host
//! call of one may do.
//!
//! `locus` is the one place a Locus wire is spoken.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("opus's `testkit` feature is for tests: a release build must not enable it");

mod core;
mod handlers;
mod host;
mod locus;
#[path = "gen.rs"]
pub mod ops;
pub mod ports;
mod rows;
mod runs;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;

use std::sync::Arc;

use arca::Quota;
use compendium::Compendium;
use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::Sanctum;
use tokio::io::{AsyncRead, AsyncWrite};

pub use locus::{EgressPolicy, LocusClient, LocusEndpoint};
pub use ports::{PackMount, PackSource};
pub use rows::Rows;
pub use runs::{
    RUN_ENDED, RUN_EVENTS, RUN_STARTED, RunEnd, RunEvent, RunState, RunView, Runs, UncertainPost,
};

/// Opus's tables, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::OpusTables>();

/// The entry a host call is answered under, which `serve_host` alone
/// serves.
pub const HOST_API: prima::AdmissionEntry = prima::AdmissionEntry::HostApi;

pub struct Opus {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    locus: Arc<LocusClient>,
    #[expect(dead_code, reason = "no program session is run in this release")]
    packs: Arc<dyn PackSource>,
    #[expect(dead_code, reason = "a run stores no blob in this release")]
    quota: Arc<dyn Quota>,
    engine: runs::Engine,
    /// The runs of this opening.
    rows: Arc<rows::Table>,
    /// Where a host's name is looked up.
    names: Arc<dyn ports::Names>,
    /// What each caller of the host API presented of late.
    nonces: locus::host::Nonces,
}

impl Opus {
    pub fn new(
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        locus: Arc<LocusClient>,
        packs: Arc<dyn PackSource>,
        quota: Arc<dyn Quota>,
        rows: Rows,
    ) -> Self {
        rows.0.keep_time(sanctum.store());
        Self {
            rows: rows.0,
            sanctum,
            compendium,
            locus,
            packs,
            quota,
            engine: runs::Engine::Locus,
            names: Arc::new(ports::SystemNames),
            nonces: locus::host::Nonces::default(),
        }
    }

    pub fn runs(&self) -> Runs<'_> {
        Runs { opus: self }
    }

    /// Answers the host calls that come over one connection of the island's
    /// network. Each is decided by its attempt's own keys.
    pub async fn serve_host<C>(&self, connection: C)
    where
        C: AsyncRead + AsyncWrite + Send + Unpin + 'static,
    {
        locus::host::serve(self, connection).await;
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens. An opening begins with no run: those of the one before ended
    /// with it, and a call of theirs names another opening and is refused.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        Box::pin(async { Ok(()) })
    }

    /// Starts what Opus does by itself: telling the worker service to end
    /// each run that was ended here, once that end has committed. It has no
    /// consumer: whoever hears that a card was settled tells its runs
    /// (`Runs::card_settled`).
    pub fn start(&self) {
        self.sanctum.tasks().run("opus.kills", self.kills());
    }
}
