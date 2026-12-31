// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one transaction cleared is written by no other: by then somebody
//! else may sit there.

use canvas::testkit::{Drawn, Passage, commit_shared};

fn writes<'a, 'b>(
    rows: &arca::SharedTx<'_, 'a>,
    cleared_elsewhere: sanctum::Cleared<'b>,
    drawn: Drawn,
) {
    let _ = commit_shared(rows, Passage::Cleared(cleared_elsewhere), drawn);
}

fn main() {}
