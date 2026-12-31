// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is not shown.

fn main() {
    let secret = prima::Secret::new(String::from("key"));
    println!("{secret}");
}
