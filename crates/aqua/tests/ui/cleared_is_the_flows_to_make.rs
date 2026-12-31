// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Only the flow rule clears what is said where others read.

use prima::SharedThreadId;
use prima::digest::Digest;

fn forge<'x>(thread: SharedThreadId, digest: Digest) -> sanctum::Cleared<'x> {
    sanctum::Cleared { thread, digest }
}

fn main() {}
