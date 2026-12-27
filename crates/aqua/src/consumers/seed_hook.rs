// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where what a release ships for a person's Aqua comes from. `aqua.fill`
//! asks for it as an athanor is made and as it follows a release, and writes
//! what it is given.

use arca::AthanorTx;
use prima::task::BoxFuture;
use prima::{AthanorId, Refusal};

#[cfg(feature = "testkit")]
use crate::crew::NOT_STAGED;
use crate::crew::Seeding;

/// Brings what an athanor is given of Aqua: the soul, the rules and the files
/// of its scrolls.
pub trait AthanorSeeder: Send + Sync + 'static {
    /// Which files of this release `rows` still need the bytes of, by their
    /// paths, told by their digests: nothing is staged to find out. None is
    /// where they hold all of it, and nothing it dropped.
    fn lacks(&self, rows: &AthanorTx<'_, '_>) -> Result<Option<Vec<String>>, Refusal>;

    /// What `athanor` is to be given, with the bytes of those it `lacks` and
    /// of no other: they are staged outside any transaction, to be on the disk
    /// before a row takes them, and cost nothing where there are none.
    fn stage(
        &self,
        athanor: AthanorId,
        lacks: Vec<String>,
    ) -> BoxFuture<'_, Result<Seeding, Refusal>>;
}

/// Brings nothing, for a test that fills no athanor.
#[cfg(feature = "testkit")]
pub struct NoSeed;

#[cfg(feature = "testkit")]
impl AthanorSeeder for NoSeed {
    fn lacks(&self, _rows: &AthanorTx<'_, '_>) -> Result<Option<Vec<String>>, Refusal> {
        Ok(None)
    }

    fn stage(
        &self,
        _athanor: AthanorId,
        _lacks: Vec<String>,
    ) -> BoxFuture<'_, Result<Seeding, Refusal>> {
        Box::pin(async { Err(NOT_STAGED) })
    }
}
