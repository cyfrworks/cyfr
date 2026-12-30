// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium's build orders, run on the builds role of the home's Locus.
//!
//! An order leaves no trace here: Compendium's own row says whether one is
//! still to be run, and the same order again is the same build.

use compendium::{BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Embedded, Toolchain};
use prima::AthanorId;
use prima::task::BoxFuture;

use crate::loci::Loci;

/// Runs Compendium's build orders on the home's Locus.
pub struct BuildClient {
    loci: Loci,
}

impl BuildClient {
    pub fn new(loci: impl Into<Loci>) -> Self {
        Self { loci: loci.into() }
    }
}

impl BuildRunner for BuildClient {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        Box::pin(async move {
            let locus = self.loci.runs_at(order.athanor).await;
            let locus = locus.map_err(|_| BuildRefusal::Unavailable)?;
            let made = locus.build(&order).await?;
            // The role is sent each library whole and by its digest, and
            // builds in exactly those or refuses the order. Its result says
            // nothing of them, nor what its toolchain hashes to.
            let embedded = |library: compendium::Library| Embedded {
                entry: library.entry,
                digest: library.digest,
            };
            Ok(BuildOutput {
                outputs: made.outputs,
                libraries: order.libraries.into_iter().map(embedded).collect(),
                toolchain: None,
                log: made.log,
            })
        })
    }

    fn toolchains(
        &self,
        athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        Box::pin(async move {
            let Some(locus) = self.loci.builds_now(athanor) else {
                return Ok(None);
            };
            locus.builds_with().await.map(Some)
        })
    }
}
