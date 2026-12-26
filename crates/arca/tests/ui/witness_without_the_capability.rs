// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! No witness is minted, and no security table opened, without the capability.

use arca::{Access, AthanorGrant, StandingRev, WriteTx};

fn mint<'x>(tx: &WriteTx<'x>, athanor: prima::AthanorId, rev: StandingRev) {
    let _ = AthanorGrant::mint(tx, athanor, Access::Own, rev);
    tx.security();
}

fn main() {}
