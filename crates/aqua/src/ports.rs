// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Aqua answers for others. Each holds nothing, and reads through the
//! transaction it is given.

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use arca::{AthanorGrant, AthanorRead, ReadTx, ScopedRead, SeatCheck, Value, WriteTx};
use opus::{PackMount, PackSource};
use prima::{Generation, MessageId, Refusal, Revision, TurnId};

use crate::tables::{FenceRow, MESSAGE, MessageRow, OPEN_FENCE, TURN, TurnRow};

/// The packs a person's program sessions see.
pub struct Packs;

impl PackSource for Packs {
    fn packs<'x>(
        &self,
        _tx: &ReadTx<'x>,
        _grant: &AthanorGrant<'x>,
    ) -> Result<Vec<PackMount>, Refusal> {
        // No table of Aqua's holds one.
        Ok(Vec::new())
    }
}

/// Which step of each turn is open, by Aqua's own rows.
pub struct Fences;

impl Fences {
    /// Whether `turn` is one of `rows` and `fence` is the step it has open:
    /// not one that landed, was taken over, or never was. A turn that has
    /// ended has none, and never will.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<bool, Refusal> {
        let id = turn.to_string();
        let open = rows.one::<_, FenceRow>(OPEN_FENCE, [("turn", Value::Text(&id))])?;
        Ok(open.is_some_and(|FenceRow(open)| open == fence))
    }
}

/// What was said and done, for whoever remembers it. `cyfrd` hands it to
/// Memory, which names no part of this crate.
pub struct Capture;

impl Capture {
    /// A message of a person's own thread, or none when it is gone.
    pub fn message<'x>(
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        message(&tx.athanor(grant), id)
    }

    /// A message of a shared thread, or none when it is gone.
    pub fn shared_message<'x>(
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        message(&tx.shared(seat), id)
    }

    pub fn turn<'x>(
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: TurnId,
    ) -> Result<Option<CapturedTurn>, Refusal> {
        let id = id.to_string();
        let row: Option<TurnRow> = tx.athanor(grant).one(TURN, [("turn", Value::Text(&id))])?;
        // One that goes on has nothing to be remembered of it yet.
        Ok(row.filter(|row| !row.live).map(|row| CapturedTurn {
            id: row.id,
            revision: Revision(row.fence.get()),
            text: row.state.summary(),
            waits: row.state.phase == aqua_core::Phase::Ended(aqua_core::EndReason::Waiting),
            source_scopes: row.state.read_scopes,
        }))
    }
}

fn message(rows: &impl ScopedRead, id: MessageId) -> Result<Option<CapturedMessage>, Refusal> {
    let id = id.to_string();
    let row: Option<MessageRow> = rows.one(MESSAGE, [("message", Value::Text(&id))])?;
    Ok(row.map(|row| CapturedMessage {
        id: row.id,
        // What was said is never said otherwise.
        revision: Revision(1),
        kind: if row.by_aqua {
            MessageKind::Aqua
        } else {
            MessageKind::Person
        },
        text: row.body,
        source_scopes: row.source_scopes,
    }))
}
