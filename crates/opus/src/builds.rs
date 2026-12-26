// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium's build orders, run on the builds role of the home's Locus.
//!
//! An order leaves no trace here: Compendium's own row says whether one is
//! still to be run, and the same order again is the same build.

use std::sync::Arc;

use compendium::{BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Embedded, Toolchain};
use prima::HomeId;
use prima::task::BoxFuture;

use crate::locus::LocusClient;

/// Runs Compendium's build orders on the home's Locus.
pub struct BuildClient {
    locus: Arc<LocusClient>,
    /// Whose orders these are, as a Locus of several homes tells them apart.
    home: HomeId,
}

impl BuildClient {
    pub fn new(locus: Arc<LocusClient>, home: HomeId) -> Self {
        Self { locus, home }
    }
}

impl BuildRunner for BuildClient {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        Box::pin(async move {
            let made = self.locus.build(self.home, &order).await?;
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

    fn toolchains(&self) -> BoxFuture<'_, Result<Vec<Toolchain>, BuildRefusal>> {
        Box::pin(self.locus.builds_with())
    }
}
