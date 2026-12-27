// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! No operation is written before the rules have read it.

use canvas::ops::CanvasApplyArgs;
use canvas::testkit::{Passage, commit_own, commit_shared};
use prima::ThreadId;

fn own(rows: &arca::AthanorTx<'_, '_>, thread: ThreadId, args: CanvasApplyArgs) {
    let _ = commit_own(rows, thread, args.ops);
}

fn shared<'x>(rows: &arca::SharedTx<'_, 'x>, pass: Passage<'x>, args: CanvasApplyArgs) {
    let _ = commit_shared(rows, pass, args.ops);
}

fn main() {}
