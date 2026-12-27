// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What others read is written with a seat among them, and not with the rows
//! of whoever writes it.

use canvas::testkit::{Drawn, Passage, commit_shared};

fn writes(own: &arca::AthanorTx<'_, '_>, pass: Passage<'_>, drawn: Drawn) {
    let _ = commit_shared(own, pass, drawn);
}

fn main() {}
