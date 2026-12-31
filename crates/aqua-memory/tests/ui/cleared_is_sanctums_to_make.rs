// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What may be said in a shared thread is Sanctum's to clear.

use prima::SharedThreadId;
use prima::digest::Digest;

fn clears<'x>(thread: SharedThreadId, digest: Digest) -> sanctum::Cleared<'x> {
    sanctum::Cleared { thread, digest }
}

fn main() {}
