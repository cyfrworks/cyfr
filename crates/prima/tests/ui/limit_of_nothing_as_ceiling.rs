// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A ceiling of nothing cannot be written.

use prima::limits::PlatformCeiling;

fn main() {
    let _none = PlatformCeiling::new(0);
}
