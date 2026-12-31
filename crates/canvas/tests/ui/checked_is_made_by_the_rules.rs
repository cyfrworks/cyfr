// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A batch is one that passed every rule, and nobody says so of their own.

use canvas::ops::CanvasApplyArgs;
use canvas::testkit::Checked;

fn forge(args: CanvasApplyArgs) -> Checked {
    Checked {
        base: args.base,
        ops: args.ops,
        known: Default::default(),
    }
}

fn main() {}
