// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A call made again under its key finds what the first one started, and
//! starts nothing itself.

use opus::ops::RunStart;
use sanctum::Repeat;

fn start(runs: &opus::Runs<'_>, call: Repeat<RunStart>) {
    let _ = runs.start(call);
}

fn main() {}
