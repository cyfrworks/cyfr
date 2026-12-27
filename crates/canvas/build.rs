// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

#[path = "../build/index.rs"]
mod index;

fn main() {
    index::fragments();
    index::migrations();
}
