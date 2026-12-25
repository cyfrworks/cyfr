// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much of something there may be. Each meaning is a type of its own,
//! and none converts to another.

/// How much one person, or the home, may hold at once.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CapacityCeiling {
    /// Said outright: nothing leaves it out.
    Unlimited,
    /// At zero, nothing may start.
    At(u64),
}
