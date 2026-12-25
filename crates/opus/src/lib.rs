// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Running things: a reagent's runs, their attempts, and what each host
//! call of one may do.
//!
//! `locus` is the one place a Locus wire is spoken.
#![forbid(unsafe_code)]
#![expect(
    dead_code,
    unused_variables,
    reason = "a signature whose body is `todo!()` uses neither its arguments nor its fields"
)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("opus's `testkit` feature is for tests: a release build must not enable it");

mod handlers;
mod locus;
#[path = "gen.rs"]
pub mod ops;
pub mod ports;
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

pub use locus::{LocusClient, LocusEndpoint};
pub use ports::{PackMount, PackSource};
pub use runs::{RunEnd, RunEvent, RunState, RunView, Runs};

/// Opus's tables, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::OpusTables>();

/// The entry a host call is answered under, which `serve_host` alone
/// serves.
pub const HOST_API: prima::AdmissionEntry = prima::AdmissionEntry::HostApi;

pub struct Opus {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    locus: Arc<LocusClient>,
    packs: Arc<dyn PackSource>,
    quota: Arc<dyn Quota>,
    engine: runs::Engine,
}

impl Opus {
    pub fn new(
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        locus: Arc<LocusClient>,
        packs: Arc<dyn PackSource>,
        quota: Arc<dyn Quota>,
    ) -> Self {
        Self {
            sanctum,
            compendium,
            locus,
            packs,
            quota,
            engine: runs::Engine::Locus,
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
        todo!()
    }

    /// Settles what the last opening left undone. It runs before the Gate
    /// opens.
    pub fn settle(&self) -> BoxFuture<'_, Result<(), Refusal>> {
        todo!()
    }

    /// Starts Opus's own consumers.
    pub fn start(&self) {
        todo!()
    }
}
