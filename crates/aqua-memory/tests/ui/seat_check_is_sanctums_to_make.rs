// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A thread's memory is opened by a seat that Sanctum found, and not by one
//! that is said here.

use arca::{SeatCheck, StandingRev, WriteTx};
use prima::{PersonId, Revision, SharedThreadId};

fn sits<'x>(
    home: &sanctum::Sanctum,
    tx: &WriteTx<'x>,
    thread: SharedThreadId,
    person: PersonId,
) -> SeatCheck<'x> {
    SeatCheck::mint(&home.core.cap, tx, thread, person, StandingRev(Revision(1)))
}

fn main() {}
