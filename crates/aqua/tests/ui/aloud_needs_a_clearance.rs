// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Nothing is said where others read without the clearance of its words:
//! a seat alone says nothing for a turn.

use aqua_core::NewMessage;

fn says(writes: &arca::SharedTx<'_, '_>, step: &aqua::OpenStep, line: NewMessage) {
    let _ = aqua::Aloud::say(writes, writes.person(), step, line);
}

fn main() {}
