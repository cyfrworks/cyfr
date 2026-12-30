// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Erasing an athanor or a shared thread that is being erased. Every domain
//! deletes what it keeps there, unread, and Sanctum deletes its own rows
//! and the athanor or the thread itself last. An athanor's go so many in one
//! commit, and so do the decisions the home has kept long enough and the
//! invitations whose time is up.
//!
//! What was only counted of an hour's calls is written down as often as those
//! are looked for (`tally`).

use std::sync::Arc;
use std::time::Duration;

use arca::{Consumer, ConsumerSpec, Delivered, Lane, OutboxRecord, Reaction, StoreError, WriteTx};
use prima::task::{Exit, Token};
use prima::{PersonId, Reason, Refusal, Revision, ScopeId};
use tokio::time::{sleep, timeout};

use crate::Core;
use crate::events::{ATHANOR_PURGING, SHARED_THREAD_PURGING};
use crate::gate::{IDEMPOTENCY_RETENTION_MS, RecordId};
use crate::rows::{AthanorRow, AthanorState, Kept, SharedThreadRow, ThreadState};
use crate::tables::{Rows, RowsMut, SanctumTables};
use crate::tally;

/// How long the home keeps what nobody reads any more before it may be
/// erased: an athanor whose person was removed, and a shared thread nobody
/// sits in.
pub(crate) const RETENTION_MS: u64 = 30 * 24 * 60 * 60 * 1_000;

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: u64 = 500;

/// How often the shared threads and the decisions that were kept long enough,
/// and the invitations whose time is up, are looked for, and what was only
/// counted is written down.
const SWEEP_EVERY: Duration = Duration::from_secs(60 * 60);

/// How long a home that closes has to write down what was only counted, and how
/// long it waits between two tries. Whatever else ends with the home has
/// the rest of its time.
const CLOSES_WITHIN: Duration = Duration::from_secs(5);
const AGAIN_IN: Duration = Duration::from_millis(100);

/// What was only counted of the last hour is in no row.
const COUNT_LOST: Reason = Reason::new("decision_count_lost");

/// Has `person` be at another revision: what they kept is no more what an
/// administrator was shown of it, and whoever says yes to that is told so
/// (`door::allow`).
fn is_other(rows: &RowsMut<'_, '_>, person: PersonId) -> Kept<()> {
    if let Some(mut row) = rows.person(person)? {
        row.rev += 1;
        rows.set_person(&row)?;
    }
    Ok(())
}

/// Begins erasing `athanor`: nobody enters it again, and every domain is owed
/// the record that has it delete what it keeps there.
pub(crate) fn begin(rows: &RowsMut<'_, '_>, mut athanor: AthanorRow) -> Kept<()> {
    athanor.state = AthanorState::Purging;
    athanor.rev += 1;
    rows.set_athanor(&athanor)?;
    is_other(rows, athanor.person)?;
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

/// Drops every decision that was made `IDEMPOTENCY_RETENTION_MS` ago, with
/// the key its caller chose and the scopes its answer was read from, and says
/// how many went. One whose call is still being answered stays until that is
/// over, and one that was interrupted goes with the rest. They go so many in
/// one commit, and no other is begun once `token` is cancelled. It gives
/// nobody anything, so a home whose storage is depleted still does it.
pub(crate) async fn forget(core: &Arc<Core>, token: &Token) -> Result<usize, Refusal> {
    let mut gone = 0;
    while !token.is_cancelled() {
        let held = core.clone();
        let due = core
            .store
            .read(move |tx| Ok::<_, Refusal>(over(&held, &held.rows(tx), tx.now().0)?.len()));
        if due.await? == 0 {
            break;
        }
        let held = core.clone();
        let dropped = core.store.write(Lane::Control, move |tx| {
            let rows = held.rows_mut(tx);
            let over = over(&held, &rows, tx.now().0)?;
            for id in &over {
                rows.drop_decision(*id)?;
            }
            Ok::<_, Refusal>(over.len())
        });
        gone += dropped.await?;
    }
    Ok(gone)
}

/// Drops every invitation whose time is up, and says how many went: so many in
/// one commit, and no other is begun once `token` is cancelled. A home whose
/// storage is depleted still does it.
pub(crate) async fn lapse(core: &Arc<Core>, token: &Token) -> Result<u64, Refusal> {
    let mut gone = 0;
    while !token.is_cancelled() {
        let held = core.clone();
        let due = core
            .store
            .read(move |tx| Ok::<_, Refusal>(held.rows(tx).invitations_over(tx.now().0)?));
        if due.await? == 0 {
            break;
        }
        let held = core.clone();
        let dropped = core.store.write(Lane::Control, move |tx| {
            let rows = held.rows_mut(tx);
            Ok::<_, Refusal>(rows.drop_invitations_over(tx.now().0, BATCH)?)
        });
        gone += dropped.await?;
    }
    Ok(gone)
}

/// The decisions that go at `now`, as many as go in one commit.
fn over(core: &Core, rows: &Rows<'_, '_>, now: u64) -> Kept<Vec<u64>> {
    let Some(before) = now.checked_sub(IDEMPOTENCY_RETENTION_MS) else {
        return Ok(Vec::new());
    };
    // Behind however many are still being answered.
    let most = BATCH + core.at_work.count();
    let mut over = rows.decisions_over(before, most)?;
    over.retain(|id| !core.at_work.has(RecordId(*id)));
    over.truncate(BATCH as usize);
    Ok(over)
}

/// Looks for threads to erase, and for decisions and invitations to drop, and
/// writes down what was only counted, when the home starts and every now and
/// then after, for as long as it is open: the last of it as the home closes.
pub(crate) async fn sweeps(core: Arc<Core>, token: Token) -> Exit {
    let looks = async {
        loop {
            // A home that is no longer this process's has another that looks.
            let swept = [
                sweep(&core).await.map(drop),
                forget(&core, &token).await.map(drop),
                lapse(&core, &token).await.map(drop),
                tally::write(&core, Lane::Audit).await.map(drop),
            ];
            for swept in swept {
                if swept.is_err_and(|why| why == Refusal::from(StoreError::NotOwner)) {
                    return Exit::Done;
                }
            }
            sleep(SWEEP_EVERY).await;
        }
    };
    // Whatever it is at then is let go of. What of that waits for the writer
    // is done all the same, and `closes` waits for what may come to be counted.
    tokio::select! {
        biased;
        () = token.cancelled() => closes(&core).await,
        done = looks => done,
    }
}

/// Writes down the last of what was only counted, which is lost with this
/// opening otherwise: though there be no room, since it is little, and again
/// for as long as a home that closes has for it. What is on its way is waited
/// for as long: a refusal that waits for the writer may come to be counted.
async fn closes(core: &Arc<Core>) -> Exit {
    let writes = async {
        loop {
            let is_all = !core.tallies.waits();
            match tally::write(core, Lane::Control).await {
                Ok(_) if is_all => return Exit::Done,
                Err(why) if why == Refusal::from(StoreError::NotOwner) => break,
                Ok(_) | Err(_) => sleep(AGAIN_IN).await,
            }
        }
        Exit::Fault(COUNT_LOST)
    };
    let written = timeout(CLOSES_WITHIN, writes).await;
    written.unwrap_or(Exit::Fault(COUNT_LOST))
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
        undone: "Something that is being erased is still stored.",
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
                if let Some(athanor) = rows.athanor(id)?.filter(erasing) {
                    if !rows.purge_athanor(athanor.id, athanor.person, BATCH)? {
                        return Ok(Reaction::More);
                    }
                    is_other(&rows, athanor.person)?;
                    tx.forgets_parked(record)?;
                }
            }
            Some(ScopeId::Shared(id)) => {
                let erasing = |row: &SharedThreadRow| row.state == ThreadState::Purging;
                if let Some(thread) = rows.thread(id)?.filter(erasing) {
                    rows.purge_thread(thread.id)?;
                    tx.forgets_parked(record)?;
                }
            }
            None => {}
        }
        Ok(Reaction::Done)
    }
}

#[cfg(test)]
mod tests;
