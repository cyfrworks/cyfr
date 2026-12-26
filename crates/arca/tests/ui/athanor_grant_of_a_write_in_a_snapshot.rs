// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A snapshot that is read beside a write is another transaction.

use arca::{AthanorGrant, ReadTx};

fn beside<'a, 'b>(snapshot: &ReadTx<'b>, grant: AthanorGrant<'a>) {
    snapshot.athanor(&grant);
}

fn main() {}
