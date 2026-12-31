// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Only a card's answer makes an `Allowed`.

use prima::digest::Digest;
use sanctum::cards::Allowed;

fn forge(line: Digest) -> Allowed {
    Allowed {
        line,
        credential: None,
        lent: None,
        disclosure: None,
    }
}

fn main() {}
