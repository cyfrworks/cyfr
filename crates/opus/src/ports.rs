// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus answers for the crates below it, and what it asks of the one
//! above.

use std::net::IpAddr;
use std::sync::Arc;

use arca::{AthanorGrant, AthanorRead, BlobRef, ReadTx, ScopedRead};
use compendium::{BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Toolchain};
use prima::task::BoxFuture;
use prima::{Generation, Refusal, RunId};
use sanctum::{ToolFacts, ToolProxy};

use crate::locus::LocusClient;
use crate::rows::{Rows, Run};

/// Where a host's name is looked up before a request is pinned to one of
/// its addresses.
pub(crate) trait Names: Send + Sync {
    /// Every address of `host`, or none when it has none.
    fn lookup<'a>(&'a self, host: &'a str) -> BoxFuture<'a, Vec<IpAddr>>;
}

/// The machine's own resolver.
pub(crate) struct SystemNames;

impl Names for SystemNames {
    fn lookup<'a>(&'a self, host: &'a str) -> BoxFuture<'a, Vec<IpAddr>> {
        Box::pin(async move {
            let found = tokio::net::lookup_host((host, 0)).await;
            found.map_or_else(|_| Vec::new(), |found| found.map(|at| at.ip()).collect())
        })
    }
}

/// Files a program session sees and cannot change.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackMount {
    /// Where the session finds it.
    pub path: String,
    pub blob: BlobRef,
}

/// The packs of a session's person. Aqua implements it.
pub trait PackSource: Send + Sync {
    /// Reads in the transaction Opus holds. The grant is that transaction's
    /// own: a person's id opens nothing.
    fn packs<'x>(
        &self,
        tx: &ReadTx<'x>,
        grant: &AthanorGrant<'x>,
    ) -> Result<Vec<PackMount>, Refusal>;
}

/// Which attempt of each run is open, by the rows of one opening: the one
/// it was made with, and never another's.
#[derive(Clone)]
pub struct Fences {
    rows: Rows,
}

impl Fences {
    /// The fences of the opening whose runs are `rows`.
    pub fn new(rows: &Rows) -> Self {
        Self { rows: rows.clone() }
    }

    /// Whether `run` is one of `rows` and `attempt` is the one it has open:
    /// not one that ended, was taken over, or never was.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<bool, Refusal> {
        let open = |run: &mut Run| !run.ended() && run.fence == attempt;
        Ok(self.rows.0.of(rows.scope(), run, open) == Some(true))
    }
}

/// The tools outside servers offer, as each last declared them.
pub struct ToolTable;

impl ToolProxy for ToolTable {
    fn tool(
        &self,
        rows: &AthanorRead<'_, '_>,
        server: &str,
        tool: &str,
    ) -> Result<Option<ToolFacts>, Refusal> {
        // No outside server is connected in this release, so none offers
        // `tool`.
        let _ = (rows, server, tool);
        Ok(None)
    }
}

/// Runs Compendium's build orders on Locus. This release speaks its
/// runtime role alone, so every order is refused as one nothing builds.
pub struct BuildClient {
    #[expect(dead_code, reason = "the builds role is not spoken to in this release")]
    locus: Arc<LocusClient>,
}

impl BuildClient {
    pub fn new(locus: Arc<LocusClient>) -> Self {
        Self { locus }
    }
}

impl BuildRunner for BuildClient {
    fn run(&self, _order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        Box::pin(async { Err(BuildRefusal::Unavailable) })
    }

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        Box::pin(async { Err(BuildRefusal::Unavailable) })
    }
}
