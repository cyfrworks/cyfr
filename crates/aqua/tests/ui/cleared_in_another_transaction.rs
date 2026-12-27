// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one transaction cleared is said by no other: by then somebody else
//! may sit there.

use aqua_core::NewMessage;

fn says<'a, 'b>(
    writes: &arca::SharedTx<'_, 'a>,
    cleared_elsewhere: sanctum::Cleared<'b>,
    step: &aqua::OpenStep,
    line: NewMessage,
) {
    let _ = aqua::Aloud::say(writes, cleared_elsewhere, step, line);
}

fn main() {}
