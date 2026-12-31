// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is read by `expose_secret` alone.

fn main() {
    let secret = prima::Secret::new(vec![1u8]);
    let _bytes: &[u8] = &secret;
}
