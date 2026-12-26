// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Erasing an athanor or a shared thread that is being erased. Every domain
//! deletes what it keeps there, unread, and Sanctum deletes its own rows
//! and the athanor or the thread itself last.

use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use prima::{Refusal, ScopeId};

use crate::Core;
use crate::events::{ATHANOR_PURGING, SHARED_THREAD_PURGING};
use crate::rows::{AthanorState, ThreadState};
use crate::tables::SanctumTables;

/// Sanctum's own consumer of the records that say a scope is being erased.
/// It waits until every other consumer of the record has passed it: what
/// they delete is found by the athanor or the thread Sanctum still keeps.
pub(crate) struct Purge {
    pub(crate) core: Arc<Core>,
}

impl Consumer for Purge {
    type Domain = SanctumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "sanctum.purge",
        subscribes: &[ATHANOR_PURGING, SHARED_THREAD_PURGING],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
    };
    /// It deletes, and does nothing else.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        if !record.passed_by_others(tx, &Self::SPEC)? {
            return Ok(Reaction::Again);
        }
        let rows = self.core.rows_mut(tx);
        match record.scope() {
            Some(ScopeId::Athanor(id)) => {
                // One that is not being erased is not erased by a record
                // that says it was.
                let erasing = |row: &crate::rows::AthanorRow| row.state == AthanorState::Purging;
                if let Some(athanor) = rows.athanor(id)?.filter(erasing) {
                    rows.purge_athanor(athanor.id, athanor.person)?;
                }
            }
            Some(ScopeId::Shared(id)) => {
                let erasing =
                    |row: &crate::rows::SharedThreadRow| row.state == ThreadState::Purging;
                if let Some(thread) = rows.thread(id)?.filter(erasing) {
                    rows.purge_thread(thread.id)?;
                }
            }
            None => {}
        }
        Ok(Reaction::Done)
    }
}
