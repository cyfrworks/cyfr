// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium's build orders, run on Locus.

use std::sync::Arc;

use compendium::{BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Toolchain};
use prima::task::BoxFuture;

use crate::locus::LocusClient;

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
