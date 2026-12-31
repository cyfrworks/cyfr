// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a piece of work asks for is not taken for the most it may ask.

use prima::limits::{PlatformCeiling, ResourceLimit};

fn most(_ceiling: PlatformCeiling) {}

fn main() {
    let asked = ResourceLimit::new(1).unwrap();
    most(asked);
}
