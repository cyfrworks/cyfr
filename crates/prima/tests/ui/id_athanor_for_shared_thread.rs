// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An athanor is not passed where a shared thread is asked for.

fn seated(_thread: prima::SharedThreadId) {}

fn main() {
    let athanor = prima::AthanorId::mint(1, [0; 10]);
    seated(athanor);
}
