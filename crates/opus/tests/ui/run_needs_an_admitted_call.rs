// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run is started by a call that was let in, and arguments nobody admitted
//! start none.

use opus::ops::RunStartArgs;

fn start(runs: &opus::Runs<'_>, args: RunStartArgs) {
    let _ = runs.start(args);
}

fn main() {}
