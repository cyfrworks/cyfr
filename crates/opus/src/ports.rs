// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus answers for the crates below it, and what it asks of the one
//! above.

use std::sync::Arc;

use arca::{AthanorGrant, AthanorRead, BlobRef, ReadTx};
use compendium::{BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Toolchain};
use prima::task::BoxFuture;
use prima::{Generation, Refusal, RunId};
use sanctum::{ToolFacts, ToolProxy};

use crate::locus::LocusClient;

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

/// Which attempt of each run is open, by Opus's own rows. It holds nothing.
pub struct Fences;

impl Fences {
    /// Whether `run` is one of `rows` and `attempt` is the one it has open:
    /// not one that ended, was taken over, or never was.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        run: RunId,
        attempt: Generation,
    ) -> Result<bool, Refusal> {
        todo!()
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
        todo!()
    }
}

/// Runs Compendium's build orders on Locus.
pub struct BuildClient {
    locus: Arc<LocusClient>,
}

impl BuildClient {
    pub fn new(locus: Arc<LocusClient>) -> Self {
        Self { locus }
    }
}

impl BuildRunner for BuildClient {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        todo!()
    }

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        todo!()
    }
}
