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
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, StoreError};
use prima::op::CameTo;
use prima::{Class, Refusal};

use crate::Core;
use crate::rates::Counted;
use crate::rows::{DecisionRow, Through};

/// How many rows one caller has in an hour, and how many of subscriptions.
pub(crate) const ROWS: u64 = 100;

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: usize = 500;

/// Whose rows, and whether they are of subscriptions.
type Whose = (Counted, bool);

/// What is counted as one: what a caller asked for by a name, and the class it
/// was refused with or what it came to. There are no more
/// names than the catalog has, and one for all it does not.
#[derive(Clone, PartialEq, Eq, Hash)]
struct Alike {
    by: Whose,
    named: String,
    class: Option<Class>,
    came_to: Option<CameTo>,
    /// Whom its card is asked of, where that is one device or session alone.
    asked_of: Option<Through>,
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
pub(crate) struct Tallies {
    hour: Mutex<Hour>,
    /// How many are at work at something that may come to be counted
    /// (`Unsaid`).
    unsaid: AtomicUsize,
}

impl Tallies {
    fn held(&self) -> MutexGuard<'_, Hour> {
        // Nothing panics while it holds this lock.
        self.hour.lock().unwrap_or_else(PoisonError::into_inner)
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

    /// Whether anything is on its way that may come to be counted. Whatever
    /// was before this says that there is none is counted by then.
    pub(crate) fn waits(&self) -> bool {
        self.unsaid.load(Ordering::Acquire) > 0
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

/// A refusal as it is written down, with its class alone: of several that were
/// not told the same.
fn without_a_sentence(refusal: &str) -> Option<String> {
    let refusal: Refusal = serde_json::from_str(refusal).ok()?;
    let refusal = Refusal {
        message: "".into(),
        ..refusal
    };
    serde_json::to_string(&refusal).ok()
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
                let refusal = if first.refusal == then.refusal {
                    first.refusal
                } else {
                    first.refusal.as_deref().and_then(without_a_sentence)
                };
                DecisionRow {
                    refusal,
                    more: first.more + then.more + 1,
                    ended_at: Some(first.ended_at.map_or(until, |at| at.max(until))),
                    // Nobody else is told of any while the last goes on.
                    card: then.card,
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
    /// What there is to say.
    rows: Vec<(Alike, DecisionRow)>,
    is_said: AtomicBool,
}

impl Unsaid {
    pub(crate) fn of(
        core: &Arc<Core>,
        by: Counted,
        (class, asked_of): (Option<Class>, Option<Through>),
        row: DecisionRow,
    ) -> Self {
        let alike = Alike {
            by: (by, row.stream),
            named: row.named.clone(),
            class,
            came_to: row.came_to,
            asked_of,
        };
        Self::all(core, vec![(alike, row)])
    }

    fn all(core: &Arc<Core>, rows: Vec<(Alike, DecisionRow)>) -> Self {
        core.tallies.unsaid.fetch_add(1, Ordering::Relaxed);
        Self {
            core: core.clone(),
            rows,
            is_said: AtomicBool::new(false),
        }
    }

    /// A row says it, or whoever answers the call goes on to.
    pub(crate) fn said(&self) {
        self.is_said.store(true, Ordering::Relaxed);
    }

    /// Writes it down in `lane`. Where that comes to nothing it is counted by
    /// the time this answers, and it is all the same if nobody waits for that.
    async fn says(self, lane: Lane) -> Result<(), StoreError> {
        let store = self.core.store.clone();
        let written = store.write(lane, move |tx| {
            let to = self.core.rows_mut(tx);
            for (_, row) in &self.rows {
                to.add_decision(&mut row.clone())?;
            }
            tx.after_commit(move || self.said());
            Ok(())
        });
        written.await
    }
}

impl Drop for Unsaid {
    fn drop(&mut self) {
        let tallies = &self.core.tallies;
        if !*self.is_said.get_mut() {
            let mut hour = tallies.held();
            for (alike, row) in self.rows.drain(..) {
                hour.adds(alike, row);
            }
        }
        tallies.unsaid.fetch_sub(1, Ordering::Release);
    }
}

/// Writes `row` down for `by`, or counts it: past what they have in an hour,
/// and where it cannot be written, though they have gone by then. Whether the
/// home has room for it is asked where it is written, however long it waited
/// to be.
pub(crate) async fn keeps(
    core: &Arc<Core>,
    by: Counted,
    alike: (Option<Class>, Option<Through>),
    row: DecisionRow,
) {
    let takes = core.tallies.takes((by, row.stream));
    let unsaid = Unsaid::of(core, by, alike, row);
    if takes {
        // One that failed is counted already.
        let _: Result<(), StoreError> = unsaid.says(Lane::Audit).await;
    }
}

/// Writes down in `lane` what was only counted, one row for each caller, name
/// and way it ended, and says how many there were: each caller has as many
/// rows again. What cannot be written is kept for the next time.
pub(crate) async fn write(core: &Arc<Core>, lane: Lane) -> Result<usize, Refusal> {
    let counted = core.tallies.take();
    let mut wrote = Ok(counted.len());
    let some = counted.chunks(BATCH).map(<[_]>::to_vec);
    let some: Vec<_> = some.map(|rows| Unsaid::all(core, rows)).collect();
    for unsaid in some {
        if let Err(why) = unsaid.says(lane).await {
            wrote = Err(Refusal::from(why));
        }
    }
    wrote
}
