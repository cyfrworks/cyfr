// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A domain has Sanctum, and never what Sanctum mints a grant with.

use arca::{Access, AthanorGrant, StandingRev, WriteTx};
use prima::{AthanorId, Revision};

fn mint<'x>(home: &sanctum::Sanctum, tx: &WriteTx<'x>, athanor: AthanorId) -> AthanorGrant<'x> {
    let standing = StandingRev(Revision(1));
    AthanorGrant::mint(&home.core.cap, tx, athanor, Access::Own, standing)
}

fn main() {}
