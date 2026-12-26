// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Erasing an athanor or a shared thread that is being erased. Every domain
//! deletes what it keeps there, unread, and Sanctum deletes its own rows
//! and the athanor or the thread itself last. An athanor's go so many in one
//! commit.

use std::sync::Arc;
use std::time::Duration;

use arca::{Consumer, ConsumerSpec, Delivered, Lane, OutboxRecord, Reaction, StoreError, WriteTx};
use prima::task::{Exit, Token};
use prima::{Refusal, Revision, ScopeId};
use tokio::time::timeout;

use crate::Core;
use crate::events::{ATHANOR_PURGING, SHARED_THREAD_PURGING};
use crate::rows::{AthanorRow, AthanorState, Kept, SharedThreadRow, ThreadState};
use crate::tables::{RowsMut, SanctumTables};

/// How long the home keeps what nobody reads any more before it may be
/// erased: an athanor whose person was removed, and a shared thread nobody
/// sits in.
pub(crate) const RETENTION_MS: u64 = 30 * 24 * 60 * 60 * 1_000;

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: u64 = 500;

/// How often the shared threads that were kept long enough are looked for.
const SWEEP_EVERY: Duration = Duration::from_secs(60 * 60);

/// Begins erasing `athanor`: nobody enters it again, and every domain is owed
/// the record that has it delete what it keeps there.
pub(crate) fn begin(rows: &RowsMut<'_, '_>, mut athanor: AthanorRow) -> Kept<()> {
    athanor.state = AthanorState::Purging;
    athanor.rev += 1;
    rows.set_athanor(&athanor)?;
    let record = OutboxRecord {
        kind: ATHANOR_PURGING,
        source_id: athanor.id.to_string(),
        source_revision: Revision(athanor.rev),
        payload: serde_json::Value::Null,
    };
    rows.emit(athanor.id, record)
}

/// Begins erasing the shared threads that have been closed for as long as
/// the home keeps one and that open no more, and says how many. One sweep
/// begins a hundred at most, and the next goes on with the rest. It takes
/// authority away only, so a home whose storage is depleted still does it.
pub(crate) async fn sweep(core: &Arc<Core>) -> Result<usize, Refusal> {
    let held = core.clone();
    let due = core.store.read(move |tx| {
        let before = tx.now().0.saturating_sub(RETENTION_MS);
        Ok::<_, Refusal>(held.rows(tx).threads_over(before)?.len())
    });
    if due.await? == 0 {
        return Ok(0);
    }
    let held = core.clone();
    let swept = core.store.write(Lane::Control, move |tx| {
        let rows = held.rows_mut(tx);
        let before = tx.now().0.saturating_sub(RETENTION_MS);
        let mut erasing = 0;
        for mut thread in rows.threads_over(before)? {
            thread.state = ThreadState::Purging;
            thread.rev += 1;
            rows.set_thread(&thread)?;
            let record = OutboxRecord {
                kind: SHARED_THREAD_PURGING,
                source_id: thread.id.to_string(),
                source_revision: Revision(thread.rev),
                payload: serde_json::Value::Null,
            };
            rows.emit_shared(thread.id, record)?;
            erasing += 1;
        }
        Ok::<_, Refusal>(erasing)
    });
    swept.await
}

/// Looks for threads to erase when the home starts and every now and then
/// after, for as long as it is open.
pub(crate) async fn sweeps(core: Arc<Core>, token: Token) -> Exit {
    loop {
        // A home that is no longer this process's has another that looks.
        let swept = sweep(&core).await;
        if swept.is_err_and(|why| why == Refusal::from(StoreError::NotOwner)) {
            return Exit::Done;
        }
        if timeout(SWEEP_EVERY, token.cancelled()).await.is_ok() {
            return Exit::Done;
        }
    }
}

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
            return Ok(Reaction::Wait);
        }
        let rows = self.core.rows_mut(tx);
        match record.scope() {
            Some(ScopeId::Athanor(id)) => {
                // One that is not being erased is not erased by a record
                // that says it was.
                let erasing = |row: &AthanorRow| row.state == AthanorState::Purging;
                if let Some(athanor) = rows.athanor(id)?.filter(erasing)
                    && !rows.purge_athanor(athanor.id, athanor.person, BATCH)?
                {
                    return Ok(Reaction::More);
                }
            }
            Some(ScopeId::Shared(id)) => {
                let erasing = |row: &SharedThreadRow| row.state == ThreadState::Purging;
                if let Some(thread) = rows.thread(id)?.filter(erasing) {
                    rows.purge_thread(thread.id)?;
                }
            }
            None => {}
        }
        Ok(Reaction::Done)
    }
}

#[cfg(test)]
mod tests;
