// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A seat is read by Sanctum, with the capability nobody else holds: no
//! shared thread is opened by a seat somebody wrote down.

use prima::{PersonId, SharedThreadId};

fn forge<'x>(thread: SharedThreadId, person: PersonId) -> arca::SeatCheck<'x> {
    arca::SeatCheck { thread, person }
}

fn opens<'t, 'x>(tx: &'t arca::WriteTx<'x>, home: &sanctum::Sanctum) -> arca::SecurityTx<'t, 'x> {
    tx.security(&home.core.cap)
}

fn main() {}
