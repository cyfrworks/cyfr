// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is forgotten is forgotten by a call the Gate let in.

use aqua_memory::ops::{MemoryForget, MemoryForgetArgs};

fn forge(args: MemoryForgetArgs) -> sanctum::Admitted<MemoryForget> {
    sanctum::Admitted { args }
}

fn main() {}
