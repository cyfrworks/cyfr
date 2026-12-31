// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is not copied.
use prima::Secret;

fn main() {
    let secret = Secret::new(b"sk-1".to_vec());
    let _ = secret.clone();
}
