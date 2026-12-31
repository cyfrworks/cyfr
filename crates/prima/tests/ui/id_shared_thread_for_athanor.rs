// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A shared thread is not passed where an athanor is asked for.

fn entered(_athanor: prima::AthanorId) {}

fn main() {
    let thread = prima::SharedThreadId::mint(1, [0; 10]);
    entered(thread);
}
