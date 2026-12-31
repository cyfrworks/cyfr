// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret is read from a wire by `secret::from_wire` alone.

fn main() {
    let _read: Result<prima::Secret<Vec<u8>>, _> = serde_json::from_str("[1]");
}
