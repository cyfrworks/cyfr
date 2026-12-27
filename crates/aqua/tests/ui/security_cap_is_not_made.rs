// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The capability is made once as a home opens, and by nothing here.

fn forge(store: &arca::Store) -> arca::SecurityCap {
    arca::SecurityCap::of(store)
}

fn main() {}
