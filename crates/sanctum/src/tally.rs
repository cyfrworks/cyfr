// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home writes down of the calls that no rate holds back.
//!
//! Most of what is let in is counted (`rates`), and so are the rows of it.
//! What is refused is not, nor is a subscription, nor what only takes
//! authority away, which is let in however often it is asked for. Of each of
//! those a caller has so many rows an hour. The next is kept in memory with
//! how many came after it, and is one row once the hour is over
//! (`purge::sweeps`): nobody fills the home's disk by asking, and nothing
//! they asked goes unsaid.
//!
//! While the home's storage is depleted, what is left of it is for taking
//! authority away. Whatever is let in then has the same number of rows, and
//! no more of them until there is room, and the rest is counted alone.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, ReserveState};
use prima::Refusal;

use crate::Core;
use crate::rates::Counted;
use crate::rows::DecisionRow;

/// How many rows of each sort one caller has in an hour.
pub(crate) const ROWS: u64 = 100;

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: usize = 500;

/// What of a caller's is held to so many rows, each sort by itself: whoever
/// is refused again and again hides nothing they had taken away.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum Sort {
    Refused,
    /// A subscription that was let in.
    Opened,
    /// A call that was let in and is counted by no rate.
    LetIn,
}

/// Whose rows, and of which sort.
pub(crate) type Whose = (Counted, Sort);

#[derive(Default)]
struct Tally {
    /// How many of its rows were written.
    written: u64,
    /// The first that was not, with how many there were after it.
    rest: Option<DecisionRow>,
}

/// What each caller had written down and what was only counted, since the
/// last was written (`write`). It has as many callers at most as the home
/// has people, devices and standings.
#[derive(Default)]
pub(crate) struct Tallies(Mutex<HashMap<Whose, Tally>>);

impl Tallies {
    fn held(&self) -> MutexGuard<'_, HashMap<Whose, Tally>> {
        // Nothing panics while it holds this lock.
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether a home whose storage is as `reserve` says writes one more row
    /// of `whose`, which is one of theirs then. What it does not is counted
    /// (`counts`).
    pub(crate) fn takes(&self, whose: Whose, reserve: ReserveState) -> bool {
        let most = match (reserve, whose.1) {
            (ReserveState::Ok, _) | (ReserveState::Depleted, Sort::LetIn) => ROWS,
            (ReserveState::Depleted, Sort::Refused | Sort::Opened) => 0,
        };
        let mut held = self.held();
        let tally = held.entry(whose).or_default();
        let takes = tally.written < most;
        tally.written += u64::from(takes);
        takes
    }

    /// Counts `row`, which is not written, among what `whose` did. It holds
    /// no key: whoever makes the call again makes another.
    pub(crate) fn counts(&self, whose: Whose, row: DecisionRow) {
        let row = DecisionRow {
            idem: None,
            keyed: false,
            ..row
        };
        let mut held = self.held();
        let rest = &mut held.entry(whose).or_default().rest;
        *rest = Some(match rest.take() {
            None => row,
            Some(rest) => {
                let (first, then) = if row.at < rest.at {
                    (row, rest)
                } else {
                    (rest, row)
                };
                let until = then.ended_at.unwrap_or(then.at);
                DecisionRow {
                    more: first.more + then.more + 1,
                    ended_at: Some(first.ended_at.map_or(until, |at| at.max(until))),
                    ..first
                }
            }
        });
    }

    /// What was only counted, and by whom, the earliest first. Everyone
    /// begins anew.
    fn take(&self) -> Vec<(Whose, DecisionRow)> {
        let taken = std::mem::take(&mut *self.held());
        let rest = |(whose, tally): (Whose, Tally)| Some((whose, tally.rest?));
        let mut rest: Vec<_> = taken.into_iter().filter_map(rest).collect();
        rest.sort_by_key(|(_, row)| row.at);
        rest
    }

    /// Forgets what anyone had written down and what was counted, as the
    /// turn of an hour does.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn forget(&self) {
        self.held().clear();
    }
}

/// Writes down what was only counted, one row for each caller and sort, and
/// says how many there were: each caller has as many rows again. What cannot
/// be written is kept for the next time, and so is all of it while the
/// home's storage is depleted.
pub(crate) async fn write(core: &Arc<Core>) -> Result<usize, Refusal> {
    if core.store.reserve() == ReserveState::Depleted {
        return Ok(0);
    }
    let counted = core.tallies.take();
    let mut wrote = Ok(counted.len());
    for some in counted.chunks(BATCH) {
        let (held, rows) = (core.clone(), some.to_vec());
        let written = core.store.write(Lane::Audit, move |tx| {
            let to = held.rows_mut(tx);
            rows.into_iter()
                .try_for_each(|(_, mut row)| to.add_decision(&mut row))
        });
        if let Err(why) = written.await {
            for (whose, row) in some {
                core.tallies.counts(*whose, row.clone());
            }
            wrote = Err(Refusal::from(why));
        }
    }
    wrote
}
