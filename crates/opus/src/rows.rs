// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runs of a home, each with the one attempt it has open.
//!
//! They are kept in the memory of the process that opened the home, one
//! table for each opening: an opening begins with none, and a
//! run ends with the opening that started it. A run is found by its id
//! only in its own opening's table, and there only where the scope it is
//! read in is its own.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};

use arca::Store;

use compendium::Runnable;
use prima::digest::Digest;
use prima::json::{Members, Value};
use prima::{CardId, Class, Generation, PersonId, Reason, Refusal, RunId, ScopeId, ScopeSet};
use sanctum::CallKey;
use tokio::sync::Notify;

use crate::core::{Line, Url};
use crate::runs::{RunEnd, RunEvent, RunState, RunView, UncertainPost};

const EXPIRED: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("attempt_expired"),
    "What ran this stopped answering.",
);

/// Who holds the run's one attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Claim {
    /// Given out, and no runner has attached.
    Assigned,
    /// The runner that attached. Its calls alone are the attempt's.
    Attached { runner: String },
}

pub(crate) struct Run {
    pub(crate) id: RunId,
    pub(crate) scope: ScopeId,
    pub(crate) person: PersonId,
    /// What it runs, as its athanor held it when the run was admitted.
    pub(crate) runnable: Runnable,
    pub(crate) reagent: Arc<[u8]>,
    pub(crate) function: String,
    pub(crate) state: RunState,
    /// The key it was asked for under.
    pub(crate) key: Option<CallKey>,
    /// Its open attempt, counted from 1.
    pub(crate) fence: Generation,
    pub(crate) claim: Claim,
    /// Each guarded call, by its number.
    pub(crate) lines: BTreeMap<u64, Line>,
    /// Where each pin it holds goes, by the pin's id.
    pub(crate) pins: BTreeMap<String, Url>,
    pub(crate) events: Vec<RunEvent>,
    /// Each bucket's window: when it began, and how often it was taken.
    pub(crate) rates: BTreeMap<String, (u64, u64)>,
    /// Whether a credential was attached for it.
    pub(crate) holds_credential: bool,
    /// How its attempt closed, and what the close was answered.
    pub(crate) closed: Option<Closed>,
    /// Until when a runner may still claim the attempt, and, once one has,
    /// until when the attempt is its runner's without a renewal. Both are
    /// the store's time, in Unix milliseconds.
    pub(crate) claim_until: u64,
    pub(crate) lease_until: u64,
    /// The posts whose effect nobody knows, in the order they were learned.
    pub(crate) uncertain: Vec<UncertainPost>,
    /// Whether its worker service is still to be told to end it.
    pub(crate) kill_owed: bool,
}

/// The close of a run's attempt, kept so that the same close asked again
/// after a lost answer is answered the same.
#[derive(Clone)]
pub(crate) struct Closed {
    /// Of the outcome the runner posted.
    pub(crate) outcome: Digest,
    pub(crate) answer: Result<Value, (&'static str, Members)>,
}

impl Run {
    pub(crate) fn ended(&self) -> bool {
        matches!(self.state, RunState::Ended(_))
    }

    /// Ends it, unless it has ended: the first end stands.
    pub(crate) fn end(&mut self, end: RunEnd) {
        if !self.ended() {
            self.state = RunState::Ended(end);
        }
    }

    /// Ends it when nobody holds its attempt any more at `now`: no runner
    /// claimed it in time, or the one that did let its lease run out.
    pub(crate) fn lapse(&mut self, now: u64) {
        let until = match self.claim {
            Claim::Assigned => self.claim_until,
            Claim::Attached { .. } => self.lease_until,
        };
        if !self.ended() && now > until {
            self.end(RunEnd::Failed(EXPIRED));
            self.kill_owed = true;
        }
    }

    /// Writes down a post whose effect nobody knows, once.
    pub(crate) fn unsure(&mut self, post: UncertainPost) {
        if !self.uncertain.contains(&post) {
            self.uncertain.push(post);
        }
    }

    /// The card it waits at, if any of its calls waits at one.
    pub(crate) fn park(&mut self) {
        if self.ended() {
            return;
        }
        let open = self.lines.values().find_map(|line| match line.state {
            crate::core::Asked::Open(card) => Some(card),
            _ => None,
        });
        self.state = open.map_or(RunState::Running, RunState::Parked);
    }

    pub(crate) fn view(&self) -> RunView {
        RunView {
            id: self.id,
            entry: self.runnable.entry.clone(),
            function: self.function.clone(),
            state: self.state.clone(),
            read_scopes: ScopeSet::from_iter([self.scope]),
            uncertain_posts: self.uncertain.clone(),
        }
    }
}

#[derive(Default)]
struct Home {
    runs: BTreeMap<RunId, Run>,
    by_key: BTreeMap<(ScopeId, CallKey), RunId>,
}

/// The runs of one opening of a store.
#[derive(Default)]
pub(crate) struct Table {
    home: Mutex<Home>,
    /// The store of this opening, whose time a run's deadlines are read
    /// against. Opus sets it when it is made, before any run is.
    clock: OnceLock<Store>,
    /// Rises whenever a run of this opening changes.
    pub(crate) wake: Notify,
}

/// The runs of one opening, for whoever makes the parts that share them: a
/// home makes one, and hands it to Opus and to what answers the Gate for it.
/// Two that were made apart share nothing, whatever ids their openings
/// share.
#[derive(Clone, Default)]
pub struct Rows(pub(crate) Arc<Table>);

impl Table {
    fn home(&self) -> MutexGuard<'_, Home> {
        self.home.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Reads time from `store` from now on.
    pub(crate) fn keep_time(&self, store: &Store) {
        // The first store it is given is its opening's.
        let _ = self.clock.set(store.clone());
    }

    /// The time, as a transaction opened now has it.
    pub(crate) fn now(&self) -> u64 {
        self.clock.get().map_or(0, |store| store.now().0)
    }

    /// The runs whose worker service is still to be told to end them, each
    /// handed out once.
    pub(crate) fn owed_kills(&self) -> Vec<RunId> {
        let mut home = self.home();
        let owed = home.runs.values_mut().filter(|run| run.kill_owed);
        owed.map(|run| {
            run.kill_owed = false;
            run.id
        })
        .collect()
    }

    pub(crate) fn insert(&self, run: Run) {
        let mut home = self.home();
        if let Some(key) = &run.key {
            home.by_key.insert((run.scope, key.clone()), run.id);
        }
        home.runs.insert(run.id, run);
    }

    /// `f` over the run `id`, when it is one of `scope`'s. Whoever waits
    /// for a run of this opening looks again when `f` ended it.
    pub(crate) fn of<T>(
        &self,
        scope: ScopeId,
        id: RunId,
        f: impl FnOnce(&mut Run) -> T,
    ) -> Option<T> {
        let now = self.now();
        let (found, ended) = {
            let mut home = self.home();
            let run = home.runs.get_mut(&id).filter(|run| run.scope == scope)?;
            let was = run.ended();
            // A run nobody holds any more is found ended.
            run.lapse(now);
            (f(run), run.ended() != was)
        };
        if ended {
            self.wake.notify_waiters();
        }
        Some(found)
    }

    /// The run of `scope` that was asked for under `key`.
    pub(crate) fn by_key(&self, scope: ScopeId, key: &CallKey) -> Option<RunId> {
        self.home().by_key.get(&(scope, key.clone())).copied()
    }

    /// Every run of this opening with a call that waits at `card`,
    /// answered so.
    pub(crate) fn settle(&self, card: CardId, allowed: bool) {
        use crate::core::Asked;
        for run in self.home().runs.values_mut() {
            let waiting = run.lines.values_mut();
            let mut settled = false;
            for line in waiting.filter(|line| line.state == Asked::Open(card)) {
                line.state = Asked::Answered { allowed };
                settled = true;
            }
            if settled {
                run.park();
            }
        }
        self.wake.notify_waiters();
    }

    /// Ends the run whose attempt at `fence` the runner `runner` held, or
    /// had been given, when it exited.
    pub(crate) fn exited(&self, id: RunId, fence: u64, runner: &str, end: RunEnd) {
        if let Some(run) = self.home().runs.get_mut(&id) {
            let held = match &run.claim {
                Claim::Assigned => true,
                Claim::Attached { runner: holder } => holder == runner,
            };
            if held && run.fence.get() == fence {
                run.end(end);
            }
        }
        self.wake.notify_waiters();
    }
}
