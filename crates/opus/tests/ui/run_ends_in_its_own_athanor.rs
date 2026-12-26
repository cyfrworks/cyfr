// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run is ended with its athanor's rows open, and never from a thread its
//! person sits in with others.

use arca::SharedTx;
use prima::RunId;

fn end(runs: &opus::Runs<'_>, tx: &SharedTx<'_, '_>, run: RunId) {
    let _ = runs.end(tx, run);
}

fn main() {}
