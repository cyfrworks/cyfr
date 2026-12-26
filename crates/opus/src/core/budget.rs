// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run and everything it started may take in all. It is counted
//! against the root of the tree, so a run that starts others has no more
//! than one that starts none.
//!
//! Its runner bounds what is its own to see: the requests, the redirects
//! and the sleep of one run (`FETCHES`, `REDIRECTS`). What several runs of a
//! tree take is bounded here.

use prima::limits::DepthCap;

/// How deep one run may be under another. The root is at 0.
pub(crate) const DEPTH: DepthCap = DepthCap::new(8);

/// Something a tree has only so much of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum Kind {
    /// The runs it has open under its root at once, and has started in all.
    Children,
    /// The tools it is calling at once, and has called in all.
    ToolCalls,
    /// What it has said.
    Emits,
}

impl Kind {
    pub(crate) const ALL: [Self; 3] = [Self::Children, Self::ToolCalls, Self::Emits];

    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Children => "children",
            Self::ToolCalls => "tool_calls",
            Self::Emits => "emits",
        }
    }

    /// How many a tree may hold at once, and how many it may take in all.
    pub(crate) const fn most(self) -> Taken {
        match self {
            Self::Children => Taken { held: 8, spent: 64 },
            Self::ToolCalls => Taken {
                held: 8,
                spent: 256,
            },
            Self::Emits => Taken {
                held: 0,
                spent: 4_096,
            },
        }
    }
}

/// How much of a kind is held now, and how much was ever taken.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct Taken {
    pub(crate) held: u64,
    pub(crate) spent: u64,
}

/// What a tree that has taken `taken` of `kind` has once it takes one more,
/// which it holds until it is let go of. None when it may not.
pub(crate) fn hold(kind: Kind, taken: Taken) -> Option<Taken> {
    let next = Taken {
        held: taken.held + 1,
        spent: taken.spent + 1,
    };
    let most = kind.most();
    (next.held <= most.held && next.spent <= most.spent).then_some(next)
}

/// The same of `count` that are over as soon as they are taken.
pub(crate) fn spend(kind: Kind, taken: Taken, count: u64) -> Option<Taken> {
    let spent = taken.spent.checked_add(count)?;
    (spent <= kind.most().spent).then_some(Taken { spent, ..taken })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tree_holds_so_many_at_once_and_takes_so_many_in_all() {
        for kind in [Kind::Children, Kind::ToolCalls] {
            let most = kind.most();
            let mut taken = Taken::default();
            for n in 1..=most.held {
                taken = hold(kind, taken).unwrap();
                assert_eq!((taken.held, taken.spent), (n, n));
            }
            assert_eq!(hold(kind, taken), None, "{kind:?}");
            // One that is over makes room for another, until none is left.
            for _ in most.held..most.spent {
                taken.held -= 1;
                taken = hold(kind, taken).unwrap();
            }
            taken.held = 0;
            assert_eq!(taken.spent, most.spent);
            assert_eq!(hold(kind, taken), None, "{kind:?}");
        }
    }

    #[test]
    fn what_is_said_is_counted_and_never_held() {
        let most = Kind::Emits.most().spent;
        let all = spend(Kind::Emits, Taken::default(), most).unwrap();
        assert_eq!(
            all,
            Taken {
                held: 0,
                spent: most
            }
        );
        assert_eq!(spend(Kind::Emits, all, 1), None);
        assert_eq!(spend(Kind::Emits, all, 0), Some(all));
        assert_eq!(spend(Kind::Emits, all, u64::MAX), None);
        assert_eq!(hold(Kind::Emits, Taken::default()), None);
    }

    #[test]
    fn a_run_is_only_so_deep_under_its_root() {
        assert!(DEPTH.permits_child(0));
        assert!(DEPTH.permits_child(DEPTH.get() - 1));
        assert!(!DEPTH.permits_child(DEPTH.get()));
    }
}
