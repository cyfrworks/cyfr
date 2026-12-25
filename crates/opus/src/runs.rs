// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Runs: one started thing, and what became of it.

use arca::{AthanorTx, ScopedRead};
use prima::json::Value;
use prima::{CardId, EntryRef, Refusal, RunId, ScopeSet, Seq};
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::ops::RunStart;

/// What runs a run: Locus, or a test's script.
pub(crate) enum Engine {
    Locus,
    #[cfg(feature = "testkit")]
    Scripted(crate::testkit::Scripted),
}

/// Where a run is.
#[derive(Debug, Clone, PartialEq)]
pub enum RunState {
    Running,
    /// It waits for its person at this card.
    Parked(CardId),
    Ended(RunEnd),
}

/// How a run ended.
#[derive(Debug, Clone, PartialEq)]
pub enum RunEnd {
    /// Its function returned this.
    Completed(Value),
    Failed(Refusal),
    /// Its person, or the turn it was for, ended it.
    Stopped,
    /// It stopped at a question nobody was watching.
    Lapsed,
    /// It may have done what it was asked. Nobody asks again.
    Uncertain,
}

/// A run as its person sees it.
#[derive(Debug, Clone, PartialEq)]
pub struct RunView {
    pub id: RunId,
    /// At the version it ran.
    pub entry: EntryRef,
    pub function: String,
    pub state: RunState,
    /// Everything it drew on.
    pub read_scopes: ScopeSet,
}

/// One thing a run said while it ran.
#[derive(Debug, Clone, PartialEq)]
pub struct RunEvent {
    pub seq: Seq,
    pub event: Value,
}

pub struct Runs<'o> {
    pub(crate) opus: &'o Opus,
}

impl Runs<'_> {
    /// Starts a run. It is on its way once this answers, and its row holds
    /// the key it was asked for under.
    pub async fn start(&self, op: Admitted<RunStart>) -> Result<RunId, Refusal> {
        match &self.opus.engine {
            Engine::Locus => todo!(),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.start(self.opus.sanctum.store(), op).await,
        }
    }

    /// The run this very call started when it was first made, by the key its
    /// row holds. Nothing is started.
    pub async fn started(&self, op: Repeat<RunStart>) -> Result<RunId, Refusal> {
        match &self.opus.engine {
            Engine::Locus => todo!(),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.started_by(self.opus.sanctum.store(), op).await,
        }
    }

    /// The run, or none of this scope's.
    pub fn get(&self, rows: &impl ScopedRead, id: RunId) -> Result<Option<RunView>, Refusal> {
        match &self.opus.engine {
            Engine::Locus => todo!(),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => Ok(script.of(rows.scope(), id)),
        }
    }

    /// What it said after `after`, in order.
    pub fn events(
        &self,
        rows: &impl ScopedRead,
        id: RunId,
        after: Seq,
    ) -> Result<Vec<RunEvent>, Refusal> {
        todo!()
    }

    /// Ends a run in the transaction of whatever it was for. A run that has
    /// ended stays as it did.
    pub fn end(&self, tx: &AthanorTx<'_, '_>, id: RunId) -> Result<(), Refusal> {
        match &self.opus.engine {
            Engine::Locus => todo!(),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => {
                if script.of(tx.scope(), id).is_some() {
                    script.ends(id, RunEnd::Stopped);
                }
                Ok(())
            }
        }
    }
}
