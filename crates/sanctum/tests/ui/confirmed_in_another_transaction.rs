// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A signature that was used up in one transaction confirms nothing that is
//! done in another.

use sanctum::cards::{Cards, Definition};
use sanctum::ops::ChannelPair;

fn sibling<'x, 'y>(
    one: &arca::WriteTx<'x>,
    other: &arca::WriteTx<'y>,
    call: &sanctum::Admitted<ChannelPair>,
    cards: &Cards,
    definition: &Definition,
) {
    let signed = call.consume_confirmation(one).unwrap();
    let _ = cards.define(other, call, signed, definition);
}

fn main() {}
