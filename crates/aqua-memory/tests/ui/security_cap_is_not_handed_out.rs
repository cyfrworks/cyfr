// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The capability that opens the security tables is Sanctum's alone.

fn takes(base: sanctum::Foundation) -> arca::SecurityCap {
    base.cap
}

fn makes() -> arca::SecurityCap {
    arca::SecurityCap {}
}

fn main() {}
