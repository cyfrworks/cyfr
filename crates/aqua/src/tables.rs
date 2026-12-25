// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach.

use std::str::FromStr;

use aqua_core::TurnState;
use arca::{Head, Record, Row, StoreError, Value, WallTime};
use prima::{
    Generation, MessageId, PersonId, RunId, ScopeSet, Seq, StandingId, ThreadId, ThreadRef, TurnId,
};
use serde::Serialize;
use serde::de::DeserializeOwned;

/// Marks a statement as this crate's.
pub(crate) enum AquaTables {}

arca::domain! {
    AquaTables, prefix = "aqua_", after = ["sanctum_", "compendium_", "opus_"];
    migrations = "migrations/";
    tables {
        aqua_threads: Athanor,
        aqua_messages: Either,
        aqua_turns: Athanor,
        aqua_steps: Athanor,
    }
}

arca::statements! { AquaTables;
    THREAD = query "SELECT t.thread_id FROM own_aqua_threads t WHERE t.thread_id = :thread";
    DAILY = query "SELECT t.thread_id FROM own_aqua_threads t WHERE t.day = :day";
    ADD_THREAD = insert aqua_threads (thread_id, kind, day, at);

    ADD_MESSAGE = insert aqua_messages (
        thread_id, seq, message_id, person_id, standing_id, author, body, turn_id, source_scopes,
        idem, at
    );
    MESSAGE = query "SELECT m.* FROM own_aqua_messages m WHERE m.message_id = :message";
    SENT = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.person_id = :person AND m.idem = :idem";
    LAST_MESSAGES = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread ORDER BY m.seq DESC LIMIT :limit";
    MESSAGES_AFTER = query "SELECT m.* FROM own_aqua_messages m
        WHERE m.thread_id = :thread AND m.seq > :after ORDER BY m.seq LIMIT :limit";

    ADD_TURN = insert aqua_turns (
        turn_id, thread_id, person_id, seq, asked, fence, live, shown, state, at
    );
    SAVE_TURN = update aqua_turns
        set "seq = :seq, fence = :fence, live = :live, shown = :shown, state = :state, at = :at"
        where "turn_id = :turn";
    TURN = query "SELECT t.* FROM own_aqua_turns t WHERE t.turn_id = :turn";
    LAST_TURN = query "SELECT t.* FROM own_aqua_turns t
        WHERE t.thread_id = :thread ORDER BY t.asked DESC LIMIT 1";
    OPEN_FENCE = query "SELECT t.fence FROM own_aqua_turns t
        WHERE t.turn_id = :turn AND (t.live = 1 OR EXISTS (
            SELECT 1 FROM own_aqua_steps s
            WHERE s.turn_id = t.turn_id AND s.outcome = 'leaving'
        ))";
    LAST_CHANGE = query "SELECT t.seq, t.turn_id, t.shown FROM own_aqua_turns t
        WHERE t.thread_id = :thread ORDER BY t.seq DESC LIMIT 1";
    CHANGES_AFTER = query "SELECT t.seq, t.turn_id, t.shown FROM own_aqua_turns t
        WHERE t.thread_id = :thread AND t.seq > :after ORDER BY t.seq LIMIT :limit";

    ADD_STEP = insert aqua_steps (turn_id, seq, decision, call_id, idem, run_id, outcome, at);
    LAST_STEP = query "SELECT s.* FROM own_aqua_steps s
        WHERE s.turn_id = :turn ORDER BY s.seq DESC LIMIT 1";
    PENDING_STEPS = query "SELECT s.* FROM own_aqua_steps s
        WHERE s.turn_id = :turn AND s.outcome = 'pending' ORDER BY s.seq";
    SETTLE_STEP = update aqua_steps set "outcome = :outcome"
        where "turn_id = :turn AND seq = :seq";
    LEAVE = update aqua_steps set "outcome = 'dropped'"
        where "turn_id = :turn AND outcome = 'leaving'";
    NOTE_RUN = update aqua_steps set "run_id = :run" where "turn_id = :turn AND seq = :seq";
}

/// Rises with everything `thread.events` tells of.
pub(crate) const EVENTS: Head = Head::new("aqua.thread.events");

/// A number as a column holds it. None of these comes near a column's end.
pub(crate) fn integer(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

pub(crate) fn maybe(text: Option<&str>) -> Value<'_> {
    text.map_or(Value::Null, Value::Text)
}

pub(crate) fn json<T: Serialize>(value: &T) -> Result<String, StoreError> {
    serde_json::to_string(value).map_err(|_| StoreError::Internal)
}

const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

fn number(row: &Row<'_>, column: &'static str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(column)?).map_err(|_| corrupt(column))
}

fn parsed<T: FromStr>(row: &Row<'_>, column: &'static str) -> Result<T, StoreError> {
    row.text(column)?.parse().map_err(|_| corrupt(column))
}

fn read_json<T: DeserializeOwned>(row: &Row<'_>, column: &'static str) -> Result<T, StoreError> {
    serde_json::from_str(row.text(column)?).map_err(|_| corrupt(column))
}

/// A column that may hold nothing.
fn unless_null<T>(
    row: &Row<'_>,
    column: &'static str,
    read: impl FnOnce() -> Result<T, StoreError>,
) -> Result<Option<T>, StoreError> {
    match row.get(column)? {
        Value::Null => Ok(None),
        Value::Integer(_) | Value::Text(_) | Value::Blob(_) => read().map(Some),
    }
}

impl Record for ThreadRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        parsed(row, "thread_id").map(Self)
    }
}

pub(crate) struct ThreadRow(pub(crate) ThreadId);

pub(crate) struct MessageRow {
    pub(crate) thread: ThreadRef,
    pub(crate) seq: Seq,
    pub(crate) id: MessageId,
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    pub(crate) by_aqua: bool,
    pub(crate) body: String,
    pub(crate) source_scopes: ScopeSet,
    pub(crate) at: WallTime,
}

impl Record for MessageRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            thread: parsed(row, "thread_id")?,
            seq: Seq(number(row, "seq")?),
            id: parsed(row, "message_id")?,
            person: parsed(row, "person_id")?,
            standing: unless_null(row, "standing_id", || parsed(row, "standing_id"))?,
            by_aqua: row.text("author")? == "aqua",
            body: row.text("body")?.to_owned(),
            source_scopes: read_json(row, "source_scopes")?,
            at: WallTime(number(row, "at")?),
        })
    }
}

fn generation(row: &Row<'_>) -> Result<Generation, StoreError> {
    Generation::new(number(row, "fence")?).ok_or(corrupt("fence"))
}

pub(crate) struct TurnRow {
    pub(crate) id: TurnId,
    pub(crate) thread: ThreadId,
    pub(crate) person: PersonId,
    pub(crate) seq: Seq,
    pub(crate) asked: Seq,
    pub(crate) fence: Generation,
    pub(crate) live: bool,
    pub(crate) shown: String,
    pub(crate) state: TurnState,
}

impl Record for TurnRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            id: parsed(row, "turn_id")?,
            thread: parsed(row, "thread_id")?,
            person: parsed(row, "person_id")?,
            seq: Seq(number(row, "seq")?),
            asked: Seq(number(row, "asked")?),
            fence: generation(row)?,
            live: row.integer("live")? == 1,
            shown: row.text("shown")?.to_owned(),
            state: read_json(row, "state")?,
        })
    }
}

pub(crate) struct FenceRow(pub(crate) Generation);

impl Record for FenceRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        generation(row).map(Self)
    }
}

pub(crate) struct ChangeRow {
    pub(crate) seq: Seq,
    pub(crate) turn: TurnId,
    pub(crate) shown: String,
}

impl Record for ChangeRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            seq: Seq(number(row, "seq")?),
            turn: parsed(row, "turn_id")?,
            shown: row.text("shown")?.to_owned(),
        })
    }
}

pub(crate) struct StepRow {
    pub(crate) seq: u64,
    pub(crate) call: Option<String>,
    pub(crate) idem: String,
    pub(crate) run: Option<RunId>,
}

impl Record for StepRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            seq: number(row, "seq")?,
            call: unless_null(row, "call_id", || row.text("call_id").map(str::to_owned))?,
            idem: row.text("idem")?.to_owned(),
            run: unless_null(row, "run_id", || parsed(row, "run_id"))?,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_statement_is_of_these_tables() {
        arca::testkit::check::<AquaTables>();
    }
}
