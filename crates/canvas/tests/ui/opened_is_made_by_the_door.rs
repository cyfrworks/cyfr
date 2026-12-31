// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That a canvas is open says that its caller was let in there. Whoever has
//! the rows has not asked.

use canvas::testkit::Opened;
use prima::ThreadId;

fn forge<'t, 'x>(rows: arca::AthanorTx<'t, 'x>, thread: ThreadId) -> Opened<'t, 'x> {
    Opened::Own(rows, thread)
}

fn main() {}
