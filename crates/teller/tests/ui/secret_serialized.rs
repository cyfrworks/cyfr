// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is not written to a wire or a file.
use prima::Secret;

fn main() {
    let secret = Secret::new("sk-1".to_owned());
    let _ = serde_json::to_vec(&secret);
}
