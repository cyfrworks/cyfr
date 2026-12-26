// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A record is one Arca read, and is good in the transaction of its reaction.

use arca::{Consumer, Delivered, WriteTx};

fn spoof(kind: String) -> Delivered<'static> {
    Delivered { kind }
}

fn keep<'a, 'b, C: Consumer>(of: &C, tx: &WriteTx<'b>, record: &Delivered<'a>) {
    let _ = of.react(tx, record);
}

fn main() {}
