// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where what a release ships for a person's Aqua comes from. `aqua.fill`
//! asks for it as an athanor is made, and writes what it is given.

use prima::task::BoxFuture;
use prima::{AthanorId, Refusal};

use crate::crew::Seeding;

/// Brings what a new athanor is given of Aqua: the soul, the rules and the
/// files of its scrolls.
pub trait AthanorSeeder: Send + Sync + 'static {
    /// What `athanor` is to be given, read and staged outside any
    /// transaction: bytes are on the disk before a row takes them. None is
    /// nothing to bring.
    fn stage(&self, athanor: AthanorId) -> BoxFuture<'_, Result<Option<Seeding>, Refusal>>;
}

/// Brings nothing, for a test that fills no athanor.
#[cfg(feature = "testkit")]
pub struct NoSeed;

#[cfg(feature = "testkit")]
impl AthanorSeeder for NoSeed {
    fn stage(&self, _athanor: AthanorId) -> BoxFuture<'_, Result<Option<Seeding>, Refusal>> {
        Box::pin(async { Ok(None) })
    }
}
