// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is secret is neither printed nor copied nor written out: Aqua is
//! handed the names of what a vault holds, and nothing of it.

use prima::Secret;

fn prints(secret: &Secret<Vec<u8>>) -> String {
    format!("{secret:?}")
}

fn copies(secret: &Secret<Vec<u8>>) -> Secret<Vec<u8>> {
    secret.clone()
}

fn writes(secret: &Secret<Vec<u8>>) -> String {
    serde_json::to_string(secret).unwrap()
}

fn main() {}
