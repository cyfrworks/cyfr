// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Nor is one put together, or the capability, from the parts of another.

use arca::{AthanorGrant, SeatCheck, SecurityCap};

fn athanor<'x>(grant: AthanorGrant<'x>, athanor: prima::AthanorId) -> AthanorGrant<'x> {
    AthanorGrant { athanor, ..grant }
}

fn seat<'x>(seat: SeatCheck<'x>, person: prima::PersonId) -> SeatCheck<'x> {
    SeatCheck { person, ..seat }
}

fn capability(of: SecurityCap) -> SecurityCap {
    SecurityCap { ..of }
}

fn main() {}
