// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An athanor that was entered in one transaction opens nothing in another.

use arca::{AthanorGrant, WriteTx};

fn reuse<'a, 'b>(other: &WriteTx<'b>, grant: AthanorGrant<'a>) {
    other.athanor(&grant);
}

fn main() {}
