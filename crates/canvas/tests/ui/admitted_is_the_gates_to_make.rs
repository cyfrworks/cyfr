// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Only the Gate makes an admitted call.

use canvas::ops::{CanvasApply, CanvasApplyArgs};

fn forge(args: CanvasApplyArgs) -> sanctum::Admitted<CanvasApply> {
    sanctum::Admitted { args }
}

fn main() {}
