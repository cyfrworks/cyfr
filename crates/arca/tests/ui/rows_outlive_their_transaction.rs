// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Rows are shown for as long as their transaction, whoever holds the witness.

use arca::{AthanorGrant, AthanorTx, ReadTx, SeatCheck, SharedRead, WriteTx};

fn written<'x>(tx: &WriteTx<'x>, grant: &AthanorGrant<'x>) -> AthanorTx<'static, 'x> {
    tx.athanor(grant)
}

fn read<'x>(tx: &ReadTx<'x>, seat: &SeatCheck<'x>) -> SharedRead<'static, 'x> {
    tx.shared(seat)
}

fn main() {}
