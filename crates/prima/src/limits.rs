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
//! | `ResourceLimit` | refused where it is declared | the platform's own |
//! | `PlatformCeiling` | cannot be written | cannot be written |
//! | `CapacityCeiling` | nothing may start | `Unlimited`, said outright |
//! | `DepthCap` | no call may make another | cannot be written |
//! | `InvocationBudget` | spent | `Unlimited`, said outright |

use std::num::NonZeroU64;

/// How much one piece of work may use: the memory of a run, the bytes of an
/// answer. There is no limit of nothing: `new` refuses it where it is
/// declared. One left out is `Option::None`, and the platform's own stands
/// for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ResourceLimit(NonZeroU64);

impl ResourceLimit {
    /// The limit `value` declares: none for zero.
    pub const fn new(value: u64) -> Option<Self> {
        match NonZeroU64::new(value) {
            Some(value) => Some(Self(value)),
            None => None,
        }
    }

    pub const fn get(self) -> u64 {
        self.0.get()
    }
}

/// The most any limit may ask for. A platform always has one, and it is
/// never nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct PlatformCeiling(NonZeroU64);

impl PlatformCeiling {
    pub const fn new(value: NonZeroU64) -> Self {
        Self(value)
    }

    pub const fn get(self) -> u64 {
        self.0.get()
    }

    /// Whether `limit` asks for no more than this.
    pub const fn admits(self, limit: ResourceLimit) -> bool {
        limit.get() <= self.get()
    }
}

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

/// What one root invocation may still spend, over everything it starts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InvocationBudget {
    /// Said outright: nothing leaves it out.
    Unlimited,
    /// At zero it is spent, and nothing more is paid for.
    Left(u64),
}

impl InvocationBudget {
    pub const fn is_spent(self) -> bool {
        matches!(self, Self::Left(0))
    }

    /// What is left once `cost` is paid: none where it cannot be, and
    /// nothing is taken then.
    pub const fn spend(self, cost: u64) -> Option<Self> {
        match self {
            Self::Unlimited => Some(Self::Unlimited),
            Self::Left(left) => match left.checked_sub(cost) {
                Some(left) => Some(Self::Left(left)),
                None => None,
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_limit_of_nothing_is_refused_and_a_ceiling_holds_the_rest() {
        assert_eq!(ResourceLimit::new(0), None);
        let ceiling = PlatformCeiling::new(NonZeroU64::new(8).unwrap());
        for (asked, admitted) in [(1, true), (8, true), (9, false), (u64::MAX, false)] {
            let limit = ResourceLimit::new(asked).unwrap();
            assert_eq!(limit.get(), asked);
            assert_eq!(ceiling.admits(limit), admitted, "{asked}");
        }
    }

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

    #[test]
    fn a_budget_pays_for_what_it_has_and_nothing_past_it() {
        let budget = InvocationBudget::Left(3);
        assert_eq!(budget.spend(3), Some(InvocationBudget::Left(0)));
        assert_eq!(budget.spend(4), None);
        assert!(InvocationBudget::Left(0).is_spent());
        assert_eq!(
            InvocationBudget::Left(0).spend(0),
            Some(InvocationBudget::Left(0))
        );
        assert_eq!(InvocationBudget::Left(0).spend(1), None);
        let unlimited = InvocationBudget::Unlimited;
        assert!(!unlimited.is_spent());
        assert_eq!(unlimited.spend(u64::MAX), Some(unlimited));
    }
}
