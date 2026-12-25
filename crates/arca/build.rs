// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

#[path = "../build/index.rs"]
mod index;

fn main() {
    // Arca has no domain of its own: this is what its test's domain embeds.
    index::migrations();
}
