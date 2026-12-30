// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide for a consumer of records.

use super::*;
use crate::reactions::Reacting;
use crate::rows::{SharedThreadRow, ThreadState};

impl Reacting for Allow {
    /// A test's threads and people need no rows of a home: only a thread that
    /// a test has erased is none.
    fn ends(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
        _person: PersonId,
    ) -> Result<bool, Refusal> {
        let erased = |row: SharedThreadRow| row.state == ThreadState::Purging;
        Ok(!rows.thread(thread)?.is_some_and(erased))
    }
}

impl Reacting for Refuse {
    fn ends(
        &self,
        _rows: &Rows<'_, '_>,
        _thread: SharedThreadId,
        _person: PersonId,
    ) -> Result<bool, Refusal> {
        Err(self.why.clone())
    }
}
