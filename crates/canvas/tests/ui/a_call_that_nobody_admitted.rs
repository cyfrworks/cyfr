// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A batch and an act are done for whoever the Gate let in. What they say is
//! no call by itself.

use canvas::Canvas;
use canvas::ops::{CanvasActArgs, CanvasApplyArgs, CanvasHandlers};

async fn calls(canvas: &Canvas, batch: CanvasApplyArgs, act: CanvasActArgs) {
    let _ = canvas.apply(batch).await;
    let _ = canvas.act(act).await;
}

fn main() {}
