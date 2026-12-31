// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Two secrets are compared by `eq_ct` alone.

fn main() {
    let (a, b) = (prima::Secret::new(vec![1u8]), prima::Secret::new(vec![1u8]));
    let _same = a == b;
}
