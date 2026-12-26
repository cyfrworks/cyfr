// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus answers for the crates below it, and what it asks of the one
//! above.

use std::net::IpAddr;

use arca::{AthanorGrant, AthanorRead, BlobRef, ReadTx};
use prima::task::BoxFuture;
use prima::{Generation, Refusal, RunId};
use sanctum::{ToolFacts, ToolProxy};

pub use crate::builds::BuildClient;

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

/// Which attempt of each run is open, and what else goes on for a person by
/// itself, as the rows it is asked in say: a transfer of theirs, and asking a
/// tool server of theirs what it offers while that server is as it was.
pub struct Fences;

impl Fences {
    /// Whether `run` is one of `rows` and `attempt` is the one it has open
    /// at the time of the transaction `rows` are read in: not one that
    /// ended, was taken over, or never was, and not one nobody holds any
    /// more, whether or not anything has ended it yet. What a person's
    /// transfers go on as is open while there is one of theirs to see to, and
    /// a session of a program until it ended or another holds it.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<bool, Refusal> {
        Ok(crate::rows::holds(rows, run, attempt)?
            || crate::files::holds(rows, run, attempt)?
            || crate::programs::holds(rows, run, attempt)?
            || crate::toolservers::holds(rows, run, attempt)?)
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
        crate::toolservers::declared(rows, server, tool)
    }
}
