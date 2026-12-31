// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The states of a run and of its attempt, and what ends with what.
//!
//! ```text
//! run      admitted ─► running ⇄ parked ─► ended
//! attempt  assigned ─► attached ─► open ─► complete | fail | exited | lost
//! ```

/// Where an attempt is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Attempt {
    /// It was given out, and no runner has claimed it.
    Assigned,
    /// A runner claimed it, and has asked for nothing yet.
    Attached,
    /// Its runner is at work.
    Open,
    Closed(Closed),
}

/// How an attempt closed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Closed {
    /// Its runner said what its function returned,
    Complete,
    /// or that it returned nothing.
    Fail,
    /// Its worker service said that its runner is gone.
    Exited,
    /// Nobody holds it any more, or it was ended here.
    Lost,
}

/// What happens to an attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Event {
    /// A runner claims it.
    Attach,
    /// Its runner asks for something.
    Call,
    Close(Closed),
}

impl Attempt {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Assigned => "assigned",
            Self::Attached => "attached",
            Self::Open => "open",
            Self::Closed(Closed::Complete) => "complete",
            Self::Closed(Closed::Fail) => "fail",
            Self::Closed(Closed::Exited) => "exited",
            Self::Closed(Closed::Lost) => "lost",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        let closed = [Closed::Complete, Closed::Fail, Closed::Exited, Closed::Lost];
        let all = [Self::Assigned, Self::Attached, Self::Open]
            .into_iter()
            .chain(closed.map(Self::Closed));
        all.into_iter().find(|state| state.name() == name)
    }

    /// Where it is after `event`, or none where it cannot happen to it. One
    /// that closed stays as it did, whatever comes after.
    pub(crate) const fn step(self, event: Event) -> Option<Self> {
        match (self, event) {
            (Self::Assigned, Event::Attach) => Some(Self::Attached),
            // The claim asked again, when its answer was lost.
            (Self::Attached, Event::Attach) => Some(Self::Attached),
            (Self::Attached | Self::Open, Event::Call) => Some(Self::Open),
            // Its runner alone closes it with what came of it.
            (Self::Assigned, Event::Close(Closed::Complete | Closed::Fail)) => None,
            (Self::Assigned | Self::Attached | Self::Open, Event::Close(how)) => {
                Some(Self::Closed(how))
            }
            (Self::Closed(_), _) | (Self::Assigned, Event::Call) | (Self::Open, Event::Attach) => {
                None
            }
        }
    }
}

/// One run of a tree, as whoever ends some of it finds it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Node<I> {
    pub(crate) id: I,
    /// The run that asked for it, if one did.
    pub(crate) parent: Option<I>,
    pub(crate) ended: bool,
}

/// The runs of `tree` that end with `target`: every one it asked for, and
/// every one they did, that has not ended. Those that asked come before
/// those they asked for, and `target` before them all. It is among them
/// unless it had ended itself.
pub(crate) fn close<I: Copy + PartialEq>(tree: &[Node<I>], target: I) -> Vec<I> {
    let mut under = vec![target];
    let mut at = 0;
    while let Some(asked) = under.get(at).copied() {
        let next = tree
            .iter()
            .filter(|node| node.parent == Some(asked) && !under.contains(&node.id));
        let next: Vec<I> = next.map(|node| node.id).collect();
        under.extend(next);
        at += 1;
    }
    let is_open = |id: &I| tree.iter().any(|node| node.id == *id && !node.ended);
    under.retain(is_open);
    under
}

#[cfg(test)]
mod tests {
    use super::*;

    const CLOSED: [Closed; 4] = [Closed::Complete, Closed::Fail, Closed::Exited, Closed::Lost];

    #[test]
    fn an_attempt_goes_only_forward_and_closes_once() {
        use Attempt::{Assigned, Attached, Open};
        let closes = |state: Attempt| CLOSED.map(|how| state.step(Event::Close(how)));
        for (state, attach, call) in [
            (Assigned, Some(Attached), None),
            (Attached, Some(Attached), Some(Open)),
            (Open, None, Some(Open)),
        ] {
            assert_eq!(state.step(Event::Attach), attach, "{state:?}");
            assert_eq!(state.step(Event::Call), call, "{state:?}");
        }
        assert_eq!(
            closes(Assigned),
            [
                None,
                None,
                Some(Attempt::Closed(Closed::Exited)),
                Some(Attempt::Closed(Closed::Lost))
            ]
        );
        for state in [Attached, Open] {
            assert_eq!(closes(state), CLOSED.map(|how| Some(Attempt::Closed(how))));
        }
        for how in CLOSED {
            let closed = Attempt::Closed(how);
            assert_eq!(closed.step(Event::Attach), None);
            assert_eq!(closed.step(Event::Call), None);
            assert_eq!(closes(closed), [None; 4]);
        }
    }

    #[test]
    fn an_attempt_is_read_as_it_was_written() {
        use Attempt::{Assigned, Attached, Open};
        let all = [Assigned, Attached, Open]
            .into_iter()
            .chain(CLOSED.map(Attempt::Closed));
        for state in all {
            assert_eq!(Attempt::from_name(state.name()), Some(state));
        }
        assert_eq!(Attempt::from_name("closed"), None);
    }

    #[test]
    fn whatever_a_run_asked_for_ends_with_it_and_nothing_else_does() {
        let node = |id: u8, parent: Option<u8>, ended: bool| Node { id, parent, ended };
        // 1 asked for 2 and 3, 2 for 4 and 5, 5 for 6; 7 is another's.
        let tree = [
            node(1, None, false),
            node(2, Some(1), false),
            node(3, Some(1), true),
            node(4, Some(2), true),
            node(5, Some(2), false),
            node(6, Some(5), false),
            node(7, None, false),
        ];
        assert_eq!(close(&tree, 1), [1, 2, 5, 6]);
        assert_eq!(close(&tree, 2), [2, 5, 6]);
        assert_eq!(close(&tree, 5), [5, 6]);
        assert_eq!(close(&tree, 6), [6]);
        assert_eq!(close(&tree, 7), [7]);
        // One that had ended ends no other way, and what it left does.
        assert_eq!(close(&tree, 3), Vec::<u8>::new());
        assert_eq!(close(&tree, 4), Vec::<u8>::new());
        let left = [node(1, None, true), node(2, Some(1), false)];
        assert_eq!(close(&left, 1), [2]);
        // One that is nowhere, and one that is said to have asked for itself.
        assert_eq!(close(&tree, 9), Vec::<u8>::new());
        assert_eq!(close(&[node(1, Some(1), false)], 1), [1]);
    }
}
