// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A thing is ended where it was found open, and nowhere else.

use arca::{Domain, EndingCap, StoreError, WriteTx};

fn end<'a, 'b, D: Domain>(tx: &WriteTx<'b>, cap: EndingCap<'a, D>) -> Result<(), StoreError> {
    tx.end(cap)
}

fn main() {}
