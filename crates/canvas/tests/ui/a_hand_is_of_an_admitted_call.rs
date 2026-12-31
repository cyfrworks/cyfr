// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That a person draws by hand is read of the call the Gate admitted, and a
//! passage as a hand is made of nothing else.

use canvas::testkit::{ByHand, Passage};

fn forge() -> Passage<'static> {
    Passage::Hand(ByHand(()))
}

fn main() {}
