// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A snapshot that is read beside a write is another transaction.

use arca::{ReadTx, SeatCheck};

fn beside<'a, 'b>(snapshot: &ReadTx<'b>, seat: SeatCheck<'a>) {
    snapshot.shared(&seat);
}

fn main() {}
