// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A verified body is held to one delivery.

fn twice(verified: sanctum::Verified) -> (sanctum::Verified, sanctum::Verified) {
    (verified.clone(), verified)
}

fn main() {}
