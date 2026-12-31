// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A scope is erased where it was found to be erased, and nowhere else.

use arca::{PurgeCap, WriteTx};

fn erase<'a, 'b>(other: &WriteTx<'b>, gone: PurgeCap<'a>) {
    other.purge(&gone);
}

fn main() {}
