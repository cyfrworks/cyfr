// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Nothing is written where others read it but by a hand or a clearance.

use canvas::testkit::{Drawn, commit_shared};

fn writes(rows: &arca::SharedTx<'_, '_>, drawn: Drawn) {
    let _ = commit_shared(rows, drawn);
}

fn main() {}
