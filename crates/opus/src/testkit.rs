// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opus for another crate's tests: runs that end as a test says, with no
//! Locus behind them.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use compendium::Compendium;
use prima::json::Value;
use prima::{Class, EntryRef, Reason, Refusal, RunId, ScopeId, ScopeSet};
use sanctum::testing::{NoQuota, athanor_of, numbered};
use sanctum::{Admitted, CallKey, Repeat, Sanctum};

use crate::ops::RunStart;
use crate::runs::{Engine, RunEnd, RunState, RunView};
use crate::{LocusClient, Opus, PackMount, PackSource};

/// A run a test's Opus was asked to start.
#[derive(Debug, Clone, PartialEq)]
pub struct Started {
    pub run: RunId,
    pub entry: EntryRef,
    pub function: String,
    pub input: Value,
}

#[derive(Default)]
struct Script {
    next: VecDeque<Result<RunState, Refusal>>,
    started: Vec<Started>,
    runs: BTreeMap<RunId, RunView>,
    /// The run each keyed call started.
    by_key: BTreeMap<CallKey, RunId>,
}

/// Runs that go as a test says. Each start takes the next state of the
/// script, and is refused once there is none.
#[derive(Clone, Default)]
pub struct Scripted(Arc<Mutex<Script>>);

const UNSCRIPTED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("locus_unavailable"),
    "Nothing can run just now.",
);

impl Scripted {
    fn script(&self) -> MutexGuard<'_, Script> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The next run started is at once in `state`, or refused.
    pub fn then(self, state: Result<RunState, Refusal>) -> Self {
        self.script().next.push_back(state);
        self
    }

    /// Ends a run that was started, as a run ends by itself.
    pub fn ends(&self, run: RunId, end: RunEnd) {
        if let Some(view) = self.script().runs.get_mut(&run) {
            // The first end stands.
            if !matches!(view.state, RunState::Ended(_)) {
                view.state = RunState::Ended(end);
            }
        }
    }

    /// Every run started so far, in order.
    pub fn started(&self) -> Vec<Started> {
        self.script().started.clone()
    }

    pub fn view(&self, run: RunId) -> Option<RunView> {
        self.script().runs.get(&run).cloned()
    }

    pub(crate) fn stop(&self, run: RunId) {
        self.ends(run, RunEnd::Stopped);
    }

    pub(crate) fn start(&self, op: &Admitted<RunStart>) -> Result<RunId, Refusal> {
        let mut script = self.script();
        let state = script.next.pop_front().unwrap_or(Err(UNSCRIPTED))?;
        let args = op.args();
        let run = RunId::mint(1, numbered(script.started.len() as u64));
        script.started.push(Started {
            run,
            entry: args.entry.clone(),
            function: args.function.clone(),
            input: args.input.value().clone(),
        });
        let view = RunView {
            id: run,
            entry: args.entry.clone(),
            function: args.function.clone(),
            state,
            read_scopes: ScopeSet::from_iter([ScopeId::Athanor(athanor_of(op.person()))]),
        };
        script.runs.insert(run, view);
        if let Some(key) = op.key() {
            script.by_key.insert(key.clone(), run);
        }
        Ok(run)
    }

    pub(crate) fn started_by(&self, op: &Repeat<RunStart>) -> Result<RunId, Refusal> {
        let run = self.script().by_key.get(op.key()).copied();
        run.ok_or(Repeat::<RunStart>::unanswerable())
    }

    /// An Opus whose runs go so.
    pub fn opus(&self, sanctum: Arc<Sanctum>, compendium: Arc<Compendium>) -> Opus {
        let locus = Arc::new(LocusClient::new(None));
        let built = Opus::new(
            sanctum,
            compendium,
            locus,
            Arc::new(NoPacks),
            Arc::new(NoQuota),
        );
        Opus {
            engine: Engine::Scripted(self.clone()),
            ..built
        }
    }
}

/// Nobody has a pack.
pub struct NoPacks;

impl PackSource for NoPacks {
    fn packs<'x>(
        &self,
        _tx: &arca::ReadTx<'x>,
        _grant: &arca::AthanorGrant<'x>,
    ) -> Result<Vec<PackMount>, Refusal> {
        Ok(Vec::new())
    }
}
