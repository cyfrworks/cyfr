// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What was learned in a thread is found with a seat there. The id of the
//! thread finds nothing.

use aqua_memory::{Memory, RecallQuery};
use arca::AthanorRead;
use prima::SharedThreadId;

fn finds(own: &AthanorRead<'_, '_>, thread: SharedThreadId, query: &RecallQuery) {
    let _ = Memory::recall(own, &[thread], |_| true, query);
}

fn main() {}
