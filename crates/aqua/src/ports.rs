// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Aqua answers for others. Each holds nothing, and reads through the
//! transaction it is given.

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use arca::{AthanorGrant, AthanorRead, ReadTx, ScopedRead, SeatCheck, Value, WriteTx};
use compendium::ports::{OwnThreads, ThreadFacts};
use opus::{PackMount, PackSource};
use prima::{Generation, MessageId, Refusal, Revision, ScopeSet, ThreadId, TurnId};

use crate::crew::Crew;
use crate::messages;
use crate::tables::{Author, FenceRow, OPEN_FENCE, TURN, ThreadKind, TurnRow};

/// The packs a person's program sessions see: every file of their scrolls
/// and packs, by its path, and nobody else's.
pub struct Packs;

impl PackSource for Packs {
    fn packs<'x>(
        &self,
        tx: &ReadTx<'x>,
        grant: &AthanorGrant<'x>,
    ) -> Result<Vec<PackMount>, Refusal> {
        let files = Crew::files(&tx.athanor(grant))?;
        let mounts = files.into_iter();
        Ok(mounts
            .map(|(path, blob)| PackMount { path, blob })
            .collect())
    }
}

/// The threads people have of their own, for a canvas that draws one.
pub struct Threads;

impl OwnThreads for Threads {
    fn thread(
        &self,
        rows: &AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<ThreadFacts>, Refusal> {
        let row = crate::threads::find(rows, thread)?;
        Ok(row.map(|row| ThreadFacts {
            kind: match row.kind {
                ThreadKind::Daily => compendium::ports::ThreadKind::Daily,
                ThreadKind::Workspace => compendium::ports::ThreadKind::Workspace,
                ThreadKind::Crew => compendium::ports::ThreadKind::Crew,
            },
            title: row.title,
        }))
    }
}

/// Who carries each turn on, by Aqua's own rows.
pub struct Fences;

impl Fences {
    fn open(rows: &AthanorRead<'_, '_>, turn: TurnId) -> Result<Option<FenceRow>, Refusal> {
        let id = turn.to_string();
        Ok(rows.one(OPEN_FENCE, [("turn", Value::Text(&id))])?)
    }

    /// Whether `turn` is one of `rows` that goes on, and `fence` is of
    /// whoever carries it now: not of one it was taken over from, and not of
    /// one that never was. A turn that has ended has none.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<bool, Refusal> {
        let open = Self::open(rows, turn)?;
        Ok(open.is_some_and(|FenceRow(open, _)| open == fence))
    }

    /// Everything `turn` has drawn on so far, while `fence` is of whoever
    /// carries it: what a call of the turn writes was written from these.
    pub fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<Option<ScopeSet>, Refusal> {
        let open = Self::open(rows, turn)?;
        Ok(open
            .filter(|FenceRow(open, _)| *open == fence)
            .map(|it| it.1))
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
            // One that went on from a card ends at the fence of whoever
            // carried it last.
            revision: Revision(row.fence.get()),
            text: row.state.summary(),
            waits: row.state.phase == aqua_core::Phase::Ended(aqua_core::EndReason::Waiting),
            source_scopes: row.state.read_scopes,
        }))
    }
}

fn message(rows: &impl ScopedRead, id: MessageId) -> Result<Option<CapturedMessage>, Refusal> {
    Ok(messages::get(rows, id)?.map(|row| CapturedMessage {
        id: row.id,
        // What was said is never said otherwise.
        revision: Revision(1),
        kind: match row.author {
            Author::Person => MessageKind::Person,
            Author::Aqua => MessageKind::Aqua,
            Author::Home => MessageKind::Home,
        },
        text: row.body,
        source_scopes: row.source_scopes,
    }))
}
