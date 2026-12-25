// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runs of a home, each with the one attempt it has open.
//!
//! They are kept in the memory of the process that opened the home, which
//! is one process for one home: an opening begins with none, and a run
//! ends with the opening that started it. A run is found by its id only
//! where the scope it is read in is its own.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};

use compendium::Runnable;
use prima::{CardId, Generation, PersonId, RunId, ScopeId, ScopeSet};
use sanctum::CallKey;
use tokio::sync::Notify;

use crate::core::{Line, Url};
use crate::runs::{RunEnd, RunEvent, RunState, RunView};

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
}

impl Run {
    pub(crate) fn ended(&self) -> bool {
        matches!(self.state, RunState::Ended(_))
    }

    /// Ends it, unless it has ended: the first end stands.
    pub(crate) fn end(&mut self, end: RunEnd) {
        if !self.ended() {
            self.state = RunState::Ended(end);
            WAKE.notify_waiters();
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
        }
    }
}

#[derive(Default)]
struct Home {
    runs: BTreeMap<RunId, Run>,
    by_key: BTreeMap<(ScopeId, CallKey), RunId>,
}

static HOME: Mutex<Option<Home>> = Mutex::new(None);

/// Rises whenever a run ends or a card one waits at is settled.
pub(crate) static WAKE: Notify = Notify::const_new();

fn home<T>(f: impl FnOnce(&mut Home) -> T) -> T {
    let mut home = HOME.lock().unwrap_or_else(PoisonError::into_inner);
    f(home.get_or_insert_default())
}

pub(crate) fn insert(run: Run) {
    home(|home| {
        if let Some(key) = &run.key {
            home.by_key.insert((run.scope, key.clone()), run.id);
        }
        home.runs.insert(run.id, run);
    });
}

/// `f` over the run `id`, when it is one of `scope`'s.
pub(crate) fn of<T>(scope: ScopeId, id: RunId, f: impl FnOnce(&mut Run) -> T) -> Option<T> {
    home(|home| {
        home.runs
            .get_mut(&id)
            .filter(|run| run.scope == scope)
            .map(f)
    })
}

/// The run of `scope` that was asked for under `key`.
pub(crate) fn by_key(scope: ScopeId, key: &CallKey) -> Option<RunId> {
    home(|home| home.by_key.get(&(scope, key.clone())).copied())
}

/// Every run with a call that waits at `card`, answered so.
pub(crate) fn settle(card: CardId, allowed: bool) {
    use crate::core::Asked;
    home(|home| {
        for run in home.runs.values_mut() {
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
    });
    WAKE.notify_waiters();
}

/// Ends the run whose attempt at `fence` the runner `runner` held, or had
/// been given, when it exited.
pub(crate) fn exited(id: RunId, fence: u64, runner: &str, end: RunEnd) {
    home(|home| {
        let Some(run) = home.runs.get_mut(&id) else {
            return;
        };
        let held = match &run.claim {
            Claim::Assigned => true,
            Claim::Attached { runner: holder } => holder == runner,
        };
        if held && run.fence.get() == fence {
            run.end(end);
        }
    });
}
