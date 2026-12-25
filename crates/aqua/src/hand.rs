// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What this opening has in hand of its turns: who carries which on, which
//! step is being called, and where a stop waits. It is no right and no
//! record. A home that opens has nothing in hand.

use std::collections::BTreeMap;
use std::sync::Arc;

use prima::{PersonId, ThreadId, TurnId};
use tokio::sync::watch;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Doing {
    /// Somebody carries the turn on.
    Carrying(TurnId),
    /// This step of the turn is being called, and what it started may not
    /// be written down yet.
    Calling(TurnId, u64),
    /// This person has asked that the turn in this thread stop, and that is
    /// not written yet.
    Stopping(PersonId, ThreadId),
}

/// Each thing in hand, and how many do it.
#[derive(Clone)]
pub(crate) struct Hand(Arc<watch::Sender<BTreeMap<Doing, usize>>>);

impl Default for Hand {
    fn default() -> Self {
        Self(Arc::new(watch::Sender::new(BTreeMap::new())))
    }
}

/// One who does it, for as long as this is kept.
pub(crate) struct Held {
    doing: Doing,
    of: Hand,
}

impl Hand {
    pub(crate) fn take(&self, doing: Doing) -> Held {
        self.0
            .send_modify(|held| *held.entry(doing).or_default() += 1);
        Held {
            doing,
            of: self.clone(),
        }
    }

    /// Takes it, unless somebody does it already.
    pub(crate) fn take_alone(&self, doing: Doing) -> Option<Held> {
        let taken = self.0.send_if_modified(|held| {
            let free = !held.contains_key(&doing);
            if free {
                held.insert(doing, 1);
            }
            free
        });
        taken.then(|| Held {
            doing,
            of: self.clone(),
        })
    }

    pub(crate) fn has(&self, doing: Doing) -> bool {
        self.0.borrow().contains_key(&doing)
    }

    /// Whether any step of `turn` is being called.
    pub(crate) fn calls(&self, turn: TurnId) -> bool {
        let steps = Doing::Calling(turn, 0)..=Doing::Calling(turn, u64::MAX);
        self.0.borrow().range(steps).next().is_some()
    }

    /// Ready once nobody does it.
    pub(crate) async fn done(&self, doing: Doing) {
        let mut held = self.0.subscribe();
        // The hand itself keeps the other end.
        let _ = held.wait_for(|held| !held.contains_key(&doing)).await;
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        self.of.0.send_modify(|held| {
            // The others who do the same go on doing it.
            if let Some(others) = held.get_mut(&self.doing).filter(|count| **count > 1) {
                *others -= 1;
            } else {
                held.remove(&self.doing);
            }
        });
    }
}
