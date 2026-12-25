// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Two ids of different kinds are not compared, whatever their text.

fn main() {
    let athanor = prima::AthanorId::mint(1, [0; 10]);
    let thread = prima::SharedThreadId::mint(1, [0; 10]);
    let _same = athanor == thread;
}
