// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is not printed.

fn main() {
    let secret = prima::Secret::new(vec![1u8]);
    println!("{secret:?}");
}
