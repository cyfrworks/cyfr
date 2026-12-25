// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every protocol by which anything outside a home reaches it.
//!
//! Emissary reads what came and says who presented what. Sanctum decides,
//! and whoever owns the name answers: Emissary calls every domain by name
//! and holds none of the ones that are not its own business.
#![forbid(unsafe_code)]
#![expect(
    dead_code,
    unused_variables,
    reason = "a signature whose body is `todo!()` uses neither its arguments nor its fields"
)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("emissary's `testkit` feature is for tests: a release build must not enable it");

mod chat;
pub mod routes;
pub mod sync;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;

use std::sync::Arc;
use std::time::Instant;

use compendium::Compendium;
use opus::Opus;
use prima::AcceptedIngress;
use prima::chat::ChatBridge;
use prima::task::Tasks;
use sanctum::Sanctum;
use tokio::io::{AsyncRead, AsyncWrite};

/// Emissary's table, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::EmissaryTables>();

/// A connection a listener accepted.
pub trait AsyncConn: AsyncRead + AsyncWrite + Send + Unpin + 'static {}

impl<C: AsyncRead + AsyncWrite + Send + Unpin + 'static> AsyncConn for C {}

pub struct Emissary {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    chat: chat::Gateway,
    tasks: Arc<dyn Tasks>,
}

impl Emissary {
    pub fn new(
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        opus: Arc<Opus>,
        bridges: Vec<Box<dyn ChatBridge>>,
        tasks: Arc<dyn Tasks>,
    ) -> Self {
        let chat = chat::Gateway::new(sanctum.clone(), bridges);
        Self {
            sanctum,
            compendium,
            opus,
            chat,
            tasks,
        }
    }

    /// Answers whatever comes over one connection, until it closes.
    pub async fn serve<C: AsyncConn>(&self, accepted: AcceptedIngress<C>) {
        todo!()
    }

    /// Carries every paired chat, until it is told to stop. `cyfrd` runs it
    /// as one long-lived task, beside `serve`'s one for each connection.
    pub async fn run_chat(&self) {
        todo!()
    }

    /// Takes nothing new, and ends by `deadline` what is open.
    pub async fn drain(&self, deadline: Instant) {
        todo!()
    }
}
