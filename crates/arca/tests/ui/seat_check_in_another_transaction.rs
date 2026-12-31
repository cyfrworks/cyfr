// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A seat that was read in one transaction opens nothing in another.

use arca::{SeatCheck, WriteTx};

fn reuse<'a, 'b>(other: &WriteTx<'b>, seat: SeatCheck<'a>) {
    other.shared(&seat);
}

fn main() {}
