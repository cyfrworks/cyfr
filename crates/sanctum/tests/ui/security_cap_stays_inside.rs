// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Nothing hands out the capability, or the rows it opens.

fn take(base: sanctum::Foundation) -> arca::SecurityCap {
    base.cap
}

fn rows<'t, 'x>(
    home: &'t sanctum::Sanctum,
    tx: &'t arca::WriteTx<'x>,
) -> arca::SecurityTx<'t, 'x> {
    tx.security(&home.core.cap)
}

fn main() {}
