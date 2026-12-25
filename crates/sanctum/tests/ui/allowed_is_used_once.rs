// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One approval is one call: what uses it takes it.

use sanctum::cards::Allowed;
use sanctum::{Attach, Custody};

async fn twice(custody: &Custody, allowed: Allowed, one: Attach, other: Attach) {
    let _ = custody.send(allowed, one).await;
    let _ = custody.send(allowed, other).await;
}

fn main() {}
