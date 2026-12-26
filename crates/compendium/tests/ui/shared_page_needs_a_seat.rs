// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A shared thread's page is read with a seat in it, and no athanor's rows
//! open it.

fn read(frames: &compendium::Frames, rows: &arca::AthanorTx<'_, '_>) {
    let _ = frames.page(rows);
}

fn main() {}
