// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which executions are open, asked of whoever owns each kind. Sanctum asks,
//! and names neither.

use arca::AthanorRead;
use prima::{Refusal, ScopeSet, Seq};
use sanctum::{BegunBy, Execution, ExecutionFences, OfTheCrew, Place};

/// The attempts Opus holds open, the builds Compendium does and the steps
/// Aqua does. It keeps no answer: each is read from their rows, in the
/// transaction it is asked in.
pub(crate) struct OwnersFences;

impl ExecutionFences for OwnersFences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        match execution {
            // A build order goes on as an attempt of whoever ordered it.
            Execution::Run { run, attempt } => Ok(opus::ports::Fences.holds(rows, run, attempt)?
                || compendium::ports::Fences.holds(rows, execution)?),
            Execution::Turn { turn, fence } => aqua::ports::Fences.holds(rows, turn, fence),
        }
    }

    fn asked_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Seq>, Refusal> {
        match execution {
            Execution::Run { run, attempt } => {
                let asked = opus::ports::Fences.asked_by(rows, run, attempt)?;
                asked.map_or_else(
                    || compendium::ports::Fences.asked_by(rows, execution),
                    |asked| Ok(Some(asked)),
                )
            }
            Execution::Turn { turn, fence } => aqua::ports::Fences.asked_by(rows, turn, fence),
        }
    }

    fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        match execution {
            Execution::Run { run, attempt } => opus::ports::Fences.read_scopes(rows, run, attempt),
            Execution::Turn { turn, fence } => aqua::ports::Fences.read_scopes(rows, turn, fence),
        }
    }

    fn place(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Place>, Refusal> {
        match execution {
            Execution::Run { .. } => Ok(None),
            Execution::Turn { turn, fence } => aqua::ports::Fences.place(rows, turn, fence),
        }
    }

    fn begun_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<BegunBy>, Refusal> {
        match execution {
            Execution::Run { run, attempt } => opus::ports::Fences.begun_by(rows, run, attempt),
            Execution::Turn { turn, fence } => aqua::ports::Fences.begun_by(rows, turn, fence),
        }
    }

    fn of_the_crew(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<OfTheCrew>, Refusal> {
        match execution {
            Execution::Run { .. } => Ok(None),
            Execution::Turn { turn, fence } => aqua::ports::Fences.of_the_crew(rows, turn, fence),
        }
    }
}
