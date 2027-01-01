// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The drivers of a person's programs, as a test plays them on a
//! `FakeBackends`.

pub mod brain;

/// The word of each driver whose program does not take `tools` whole.
pub fn takes_not(tools: &[crate::BrainTool]) -> Vec<&'static str> {
    crate::programs::brain::takes_not(tools)
}
