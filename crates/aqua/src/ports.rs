// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Aqua answers for others. Each holds nothing, and reads through the
//! transaction it is given.

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use arca::{AthanorGrant, AthanorRead, ScopedRead, SeatCheck, Value, WriteTx};
use opus::ports::Called;
use prima::{Generation, MessageId, Refusal, Revision, RunId, ScopeSet, Seq, ThreadId, TurnId};
use sanctum::{BegunBy, OfTheCrew, Place};

use crate::engine::TURN_MS;
use crate::messages;
use crate::tables::{
    Author, FenceRow, LIVE_TURN, OPEN_FENCE, STEP_OF_RUN, StepRow, TURN, ThreadKind, TurnRow,
};
use crate::tiles::dated;

/// The threads people have of their own, for what is drawn on one.
pub struct Threads;

impl canvas::OwnThreads for Threads {
    fn thread(
        &self,
        rows: &AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<canvas::OwnThread>, Refusal> {
        let row = crate::threads::find(rows, thread)?;
        Ok(row.map(|row| canvas::OwnThread {
            kind: match row.kind {
                ThreadKind::Daily => canvas::OwnThreadKind::Daily,
                ThreadKind::Workspace => canvas::OwnThreadKind::Workspace,
                ThreadKind::Crew => canvas::OwnThreadKind::Crew,
            },
            archived: row.archived,
        }))
    }
}

/// Which turns wait for a run, and what a thread is called, by Aqua's own rows.
pub struct Readers;

impl opus::ports::RunReaders for Readers {
    /// A turn that goes on waits for the run that does its step until the
    /// step is done, whoever carries it by then.
    fn waits(&self, rows: &AthanorRead<'_, '_>, run: RunId) -> Result<bool, Refusal> {
        let run = run.to_string();
        let step: Option<StepRow> = rows.one(STEP_OF_RUN, [("run", Value::Text(&run))])?;
        Ok(step.is_some())
    }

    /// The turn that goes on in `thread` waits its hour, from when it began or
    /// was last taken up.
    fn waits_until(
        &self,
        rows: &AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<u64>, Refusal> {
        let thread = thread.to_string();
        let live: Option<TurnRow> = rows.one(LIVE_TURN, [("thread", Value::Text(&thread))])?;
        Ok(live.map(|turn| turn.since.saturating_add(TURN_MS)))
    }

    /// A Daily one by its day, any other by its title, and one with somebody of the crew by
    /// them as well.
    fn called(
        &self,
        rows: &AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<Called>, Refusal> {
        let Some(row) = crate::threads::find(rows, thread)? else {
            return Ok(None);
        };
        if let Some(day) = row.day {
            return Ok(Some(Called::Daily(format!("Daily, {}", dated(day)))));
        }
        let title = match row.title.trim() {
            "" => "No title",
            title => title,
        };
        Ok(Some(Called::Titled(match row.member {
            Some(member) => match crate::Crew::title(rows, &member)? {
                Some(called) => format!("{title}, with {called}"),
                None => title.to_owned(),
            },
            None => title.to_owned(),
        })))
    }
}

/// Who carries each turn on, by Aqua's own rows.
pub struct Fences;

impl Fences {
    /// The row of `turn` while it goes on and `fence` is of whoever carries
    /// it now.
    fn open(
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<Option<FenceRow>, Refusal> {
        let id = turn.to_string();
        let open: Option<FenceRow> = rows.one(OPEN_FENCE, [("turn", Value::Text(&id))])?;
        Ok(open.filter(|row| row.fence == fence))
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
        Ok(Self::open(rows, turn, fence)?.is_some())
    }

    /// The place among the home's records of what last asked for `turn`, while
    /// `fence` is of whoever carries it.
    pub fn asked_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<Option<Seq>, Refusal> {
        Ok(Self::open(rows, turn, fence)?.map(|row| row.record))
    }

    /// Everything `turn` has drawn on so far, while `fence` is of whoever
    /// carries it: what a call of the turn writes was written from these.
    pub fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<Option<ScopeSet>, Refusal> {
        Ok(Self::open(rows, turn, fence)?.map(|row| row.read_scopes))
    }

    /// Where `turn` may act, while `fence` is of whoever carries it: the
    /// thread it is of, and the shared thread it was asked beside, if any.
    pub fn place(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<Option<Place>, Refusal> {
        let open = Self::open(rows, turn, fence)?;
        Ok(open.map(|row| Place::new(row.thread, row.beside)))
    }

    /// What began `turn`, while `fence` is of whoever carries it.
    pub fn begun_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<Option<BegunBy>, Refusal> {
        let open = Self::open(rows, turn, fence)?;
        Ok(open.map(|row| row.standing.into()))
    }

    /// Who of its person's crew answers `turn`, while `fence` is of whoever carries
    /// it. None where that was not kept: it is their Aqua then.
    pub fn of_the_crew(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<Option<OfTheCrew>, Refusal> {
        let who = Self::open(rows, turn, fence)?.and_then(|row| row.by);
        Ok(who.map(|who| OfTheCrew {
            called: who.title,
            as_aqua: who.as_aqua,
        }))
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
