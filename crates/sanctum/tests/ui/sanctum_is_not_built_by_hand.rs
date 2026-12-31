// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum is what a foundation opens into, and nothing else is one.

fn forge(gate: sanctum::Gate) -> sanctum::Sanctum {
    sanctum::Sanctum { gate }
}

fn main() {}
