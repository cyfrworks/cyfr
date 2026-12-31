// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An athanor that was entered in one transaction opens nothing in another.

use sanctum::ops::ChannelPair;

fn sibling<'x, 'y>(
    one: &arca::WriteTx<'x>,
    other: &arca::WriteTx<'y>,
    call: &sanctum::Admitted<ChannelPair>,
) {
    let grant = call.enter(one).unwrap();
    let _ = other.athanor(&grant);
}

fn main() {}
