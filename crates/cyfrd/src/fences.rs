// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which executions are open, asked of whoever owns each kind. Sanctum asks,
//! and names neither.

use arca::AthanorRead;
use prima::Refusal;
use sanctum::{Execution, ExecutionFences};

/// The attempts Opus holds open and the steps Aqua does. It keeps no answer:
/// each is read from their rows, in the transaction it is asked in.
pub(crate) struct OwnersFences {
    /// Opus's, of this opening's runs.
    pub(crate) runs: opus::ports::Fences,
}

impl ExecutionFences for OwnersFences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { run, attempt } => self.runs.holds(rows, run, attempt),
            Execution::Turn { turn, fence } => aqua::ports::Fences.holds(rows, turn, fence),
        }
    }
}
