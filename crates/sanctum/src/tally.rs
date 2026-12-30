// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home writes down of what no rate holds back and nothing came of.
//!
//! Most of what is let in is counted (`rates`), and so are the rows of it.
//! What takes authority away is not, and has a row for each time it does
//! (`taken`). Neither is what is refused, a call that takes away and finds
//! nothing to take, nor a subscription. Of those a caller has so many rows an
//! hour, and as many of subscriptions. The rest is counted in memory, by the
//! name of what was asked for and how it ended, and is one row for each once
//! the hour is over (`purge::sweeps`): nobody fills the home's disk by asking,
//! and whatever they tried is named.
//!
//! A home whose storage is depleted writes none of it until there is room,
//! but for the last as it closes: those are few, and are lost otherwise.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, StoreError};
use prima::{Class, Refusal};

use crate::Core;
use crate::rates::Counted;
use crate::rows::DecisionRow;

/// How many rows one caller has in an hour, and how many of subscriptions.
pub(crate) const ROWS: u64 = 100;

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: usize = 500;

/// Whose rows, and whether they are of subscriptions.
type Whose = (Counted, bool);

/// What is counted as one: what a caller asked for by a name, and the class it
/// was refused with or the name of what it was answered. There are no more
/// names than the catalog has, and one for all it does not.
#[derive(Clone, PartialEq, Eq, Hash)]
struct Alike {
    by: Whose,
    named: String,
    class: Option<Class>,
    answered: Option<String>,
}

#[derive(Default)]
struct Hour {
    /// How many rows of each caller were written.
    written: HashMap<Whose, u64>,
    /// The first of each that was not, with how many there were after it.
    rest: HashMap<Alike, DecisionRow>,
}

/// What each caller had written down and what was only counted, since the last
/// was written (`write`). It has as many callers at most as the home has
/// people, devices and standings, and begins with none as a home opens.
#[derive(Default)]
pub(crate) struct Tallies(Mutex<Hour>);

impl Tallies {
    fn held(&self) -> MutexGuard<'_, Hour> {
        // Nothing panics while it holds this lock.
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether one more row of `by` may be written, which is one of theirs
    /// then.
    fn takes(&self, by: Whose) -> bool {
        let mut hour = self.held();
        let written = hour.written.entry(by).or_insert(0);
        let takes = *written < ROWS;
        *written += u64::from(takes);
        takes
    }

    /// Counts `row`, which is not written, among what `by` did of the kind.
    fn counts(&self, by: Counted, class: Option<Class>, row: DecisionRow) {
        let alike = Alike {
            by: (by, row.stream),
            named: row.named.clone(),
            class,
            answered: row.answered.clone(),
        };
        self.held().adds(alike, row);
    }

    /// What was only counted, the earliest first. Everyone begins anew.
    fn take(&self) -> Vec<(Alike, DecisionRow)> {
        let mut rest: Vec<_> = std::mem::take(&mut *self.held()).rest.into_iter().collect();
        rest.sort_by_key(|(_, row)| row.at);
        rest
    }

    /// Forgets what anyone had written down and what was counted, as the
    /// turn of an hour does.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn forget(&self) {
        *self.held() = Hour::default();
    }
}

impl Hour {
    fn adds(&mut self, alike: Alike, row: DecisionRow) {
        let row = match self.rest.remove(&alike) {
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
        };
        self.rest.insert(alike, row);
    }
}

/// What nothing in the home's rows says yet. If nothing does by the time
/// nobody works at it any more, it is counted: whoever calls and goes is
/// written down too. A transaction that waits for the writer is still at work
/// though its caller has gone, and has this with it.
pub(crate) struct Unsaid {
    core: Arc<Core>,
    by: Counted,
    class: Option<Class>,
    /// What there is to say.
    row: DecisionRow,
    is_said: AtomicBool,
}

impl Unsaid {
    pub(crate) fn of(
        core: &Arc<Core>,
        by: Counted,
        class: Option<Class>,
        row: DecisionRow,
    ) -> Self {
        Self {
            core: core.clone(),
            by,
            class,
            row,
            is_said: AtomicBool::new(false),
        }
    }

    /// A row says it, or whoever answers the call goes on to.
    pub(crate) fn said(&self) {
        self.is_said.store(true, Ordering::Relaxed);
    }
}

impl Drop for Unsaid {
    fn drop(&mut self) {
        if !*self.is_said.get_mut() {
            let tallies = &self.core.tallies;
            tallies.counts(self.by, self.class, self.row.clone());
        }
    }
}

/// Writes `row` down for `by`, or counts it: past what they have in an hour,
/// and where it cannot be written, though they have gone by then. Whether the
/// home has room for it is asked where it is written, however long it waited
/// to be.
pub(crate) async fn keeps(core: &Arc<Core>, by: Counted, class: Option<Class>, row: DecisionRow) {
    let takes = core.tallies.takes((by, row.stream));
    let unsaid = Unsaid::of(core, by, class, row);
    if !takes {
        return;
    }
    let written = core.store.write(Lane::Audit, move |tx| {
        let mut row = unsaid.row.clone();
        unsaid.core.rows_mut(tx).add_decision(&mut row)?;
        tx.after_commit(move || unsaid.said());
        Ok(())
    });
    // One that failed is counted already.
    let _: Result<(), StoreError> = written.await;
}

/// Writes down in `lane` what was only counted, one row for each caller, name
/// and way it ended, and says how many there were: each caller has as many
/// rows again. What cannot be written is kept for the next time.
pub(crate) async fn write(core: &Arc<Core>, lane: Lane) -> Result<usize, Refusal> {
    let counted = core.tallies.take();
    let mut wrote = Ok(counted.len());
    for some in counted.chunks(BATCH) {
        let (held, rows) = (core.clone(), some.to_vec());
        let written = core.store.write(lane, move |tx| {
            let to = held.rows_mut(tx);
            rows.into_iter()
                .try_for_each(|(_, mut row)| to.add_decision(&mut row))
        });
        if let Err(why) = written.await {
            let mut hour = core.tallies.held();
            for (alike, row) in some {
                hour.adds(alike.clone(), row.clone());
            }
            drop(hour);
            wrote = Err(Refusal::from(why));
        }
    }
    wrote
}
