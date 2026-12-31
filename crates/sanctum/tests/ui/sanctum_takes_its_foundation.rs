// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opening Sanctum takes its foundation whole: the capability has one
//! holder, before and after.

use sanctum::{Foundation, Ports};

fn twice(base: Foundation, ports: Ports) {
    let _home = base.open(ports);
    let _ = base.quota();
}

fn main() {}
