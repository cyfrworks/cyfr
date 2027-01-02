// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much of something there may be. Each meaning is a type of its own,
//! and none converts to another.
//!
//! What zero means, and what leaving one out means, differs for each. A
//! type says both, so no reader decides it again:
//!
//! | Type | Zero | Left out |
//! |---|---|---|
//! | `CapacityCeiling` | nothing may start | `Unlimited`, said outright |
//! | `DepthCap` | no call may make another | cannot be written |

/// How much one person, or the home, may hold at once.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CapacityCeiling {
    /// Said outright: nothing leaves it out.
    Unlimited,
    /// At zero, nothing may start.
    At(u64),
}

impl CapacityCeiling {
    /// Whether one more may start beside the `held` there already are.
    pub const fn has_room(self, held: u64) -> bool {
        match self {
            Self::Unlimited => true,
            Self::At(most) => held < most,
        }
    }
}

/// How deep calls may nest under one root. At zero no call makes another.
/// Every chain of calls has one: it is never left out.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DepthCap(u32);

impl DepthCap {
    pub const fn new(depth: u32) -> Self {
        Self(depth)
    }

    pub const fn get(self) -> u32 {
        self.0
    }

    /// Whether a call `depth` calls below the root may make another. The
    /// root is at depth zero.
    pub const fn permits_child(self, depth: u32) -> bool {
        depth < self.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_capacity_of_nothing_starts_nothing() {
        assert!(!CapacityCeiling::At(0).has_room(0));
        assert!(CapacityCeiling::At(2).has_room(1));
        assert!(!CapacityCeiling::At(2).has_room(2));
        assert!(CapacityCeiling::Unlimited.has_room(u64::MAX));
    }

    #[test]
    fn a_depth_of_nothing_lets_no_call_make_another() {
        assert!(!DepthCap::new(0).permits_child(0));
        let cap = DepthCap::new(2);
        assert_eq!(
            [0, 1, 2, 3].map(|depth| cap.permits_child(depth)),
            [true, true, false, false]
        );
    }
}
