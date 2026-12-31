// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What was said is read by a witness of the same transaction, and never by
//! a bare id.

use aqua_memory::CaptureScope;
use prima::AthanorId;

fn opens(athanor: &AthanorId) -> CaptureScope<'_, '_> {
    CaptureScope::Athanor(athanor)
}

fn main() {}
