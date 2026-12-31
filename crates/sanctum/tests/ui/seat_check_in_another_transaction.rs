// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A seat that was read in one transaction opens nothing in another.

use prima::SharedThreadId;
use sanctum::ops::ChannelPair;

fn sibling<'x, 'y>(
    one: &arca::WriteTx<'x>,
    other: &arca::WriteTx<'y>,
    call: &sanctum::Admitted<ChannelPair>,
    thread: SharedThreadId,
) {
    let seat = call.seat(one, thread).unwrap();
    let _ = other.shared(&seat);
}

fn main() {}
