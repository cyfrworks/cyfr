// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The threads that are a person's own, and the messages of every thread.

use aqua_core::NewMessage;
use arca::{AthanorTx, ScopedRead, ScopedTx, Value};
use prima::{
    Actor, Class, MessageId, PersonId, Reason, Refusal, ScopeSet, Seq, StandingId, ThreadId,
    ThreadRef, TurnId,
};
use sanctum::{Admitted, CallKey};

use crate::ops::MessageSend;
use crate::tables::{
    ADD_MESSAGE, ADD_THREAD, ChangeRow, DAILY, EVENTS, LAST_CHANGE, LAST_MESSAGES, MessageRow,
    SENT, THREAD, ThreadRow, integer, json, maybe,
};

const NO_THREAD: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("thread_not_found"),
    "There is no such thread.",
);
const NO_RANDOM: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("random_unavailable"),
    "That could not be done just now.",
);

/// The random part of an id.
pub(crate) fn random() -> Result<[u8; 10], Refusal> {
    let mut bytes = [0; 10];
    getrandom::fill(&mut bytes).map_err(|_| NO_RANDOM)?;
    Ok(bytes)
}

/// Fails unless `thread` is one of this person's own.
pub(crate) fn holds(rows: &impl ScopedRead, thread: ThreadId) -> Result<(), Refusal> {
    let id = thread.to_string();
    let found = rows.one::<_, ThreadRow>(THREAD, [("thread", Value::Text(&id))])?;
    found.map(drop).ok_or(NO_THREAD)
}

/// Today's Daily thread, made if this is the first that is said in it. A day
/// is one of UTC.
fn daily(rows: &AthanorTx<'_, '_>) -> Result<ThreadId, Refusal> {
    const DAY_MS: u64 = 24 * 60 * 60 * 1_000;
    let at = rows.now();
    let day = integer(at.0 / DAY_MS);
    if let Some(ThreadRow(thread)) = rows.one(DAILY, [("day", day)])? {
        return Ok(thread);
    }
    let thread = ThreadId::mint(at.0, random()?);
    let id = thread.to_string();
    let row = [
        ("thread_id", Value::Text(&id)),
        ("kind", Value::Text("daily")),
        ("day", day),
        ("at", integer(at.0)),
    ];
    rows.run(ADD_THREAD, row)?;
    Ok(thread)
}

/// The newest `limit` messages of `thread`, the newest first.
pub(crate) fn latest(
    rows: &impl ScopedRead,
    thread: ThreadRef,
    limit: u64,
) -> Result<Vec<MessageRow>, Refusal> {
    let id = thread.to_string();
    let of = [("thread", Value::Text(&id)), ("limit", integer(limit))];
    Ok(rows.many(LAST_MESSAGES, of)?)
}

/// The place of the last thing that happened in `thread`. Turns are of a
/// person's own threads alone.
pub(crate) fn head(rows: &impl ScopedRead, thread: ThreadRef) -> Result<Seq, Refusal> {
    let said = latest(rows, thread, 1)?.pop().map(|message| message.seq);
    let changed = match thread {
        ThreadRef::Own(thread) => {
            let id = thread.to_string();
            rows.one::<_, ChangeRow>(LAST_CHANGE, [("thread", Value::Text(&id))])?
        }
        ThreadRef::Shared(_) => None,
    };
    let changed = changed.map(|turn| turn.seq);
    Ok(said.max(changed).unwrap_or_default())
}

/// The place of whatever happens in `thread` next.
pub(crate) fn next(rows: &impl ScopedRead, thread: ThreadRef) -> Result<Seq, Refusal> {
    head(rows, thread).map(|Seq(last)| Seq(last + 1))
}

/// Who says a message, and from what.
pub(crate) enum By<'a> {
    /// Whoever makes this call.
    Caller(&'a Admitted<MessageSend>),
    /// Their Aqua, in a turn that drew on these.
    Aqua(PersonId, TurnId, &'a ScopeSet),
}

/// What acts for its person in `call`, when they are not there.
fn standing(call: &Admitted<MessageSend>) -> Option<StandingId> {
    match call.actor() {
        Actor::Standing { id, .. } => Some(id),
        Actor::Person(_) | Actor::Run { .. } | Actor::Turn { .. } | Actor::Home => None,
    }
}

pub(crate) fn add(
    rows: &impl ScopedTx,
    thread: ThreadRef,
    by: &By<'_>,
    message: &NewMessage,
) -> Result<MessageId, Refusal> {
    let at = rows.now();
    let id = MessageId::mint(at.0, random()?);
    let nothing = ScopeSet::new();
    let (author, person, turn, sources) = match by {
        By::Caller(call) => ("person", call.person(), None, &nothing),
        By::Aqua(person, turn, read) => ("aqua", *person, Some(turn.to_string()), *read),
    };
    let (key, standing) = match by {
        By::Caller(call) => (call.key(), standing(call).map(|id| id.to_string())),
        By::Aqua(..) => (None, None),
    };
    let (thread_id, message_id) = (thread.to_string(), id.to_string());
    let (person, sources) = (person.to_string(), json(sources)?);
    let row = [
        ("thread_id", Value::Text(&thread_id)),
        ("seq", integer(next(rows, thread)?.0)),
        ("message_id", Value::Text(&message_id)),
        ("person_id", Value::Text(&person)),
        ("standing_id", maybe(standing.as_deref())),
        ("author", Value::Text(author)),
        ("body", Value::Text(&message.body)),
        ("turn_id", maybe(turn.as_deref())),
        ("source_scopes", Value::Text(&sources)),
        ("idem", maybe(key.map(CallKey::key))),
        ("at", integer(at.0)),
    ];
    rows.run(ADD_MESSAGE, row)?;
    rows.signal(EVENTS);
    Ok(id)
}

/// What the call of `key` said, if it was made in this scope.
pub(crate) fn sent(rows: &impl ScopedRead, key: &CallKey) -> Result<Option<MessageRow>, Refusal> {
    let person = key.person().to_string();
    let of = [
        ("person", Value::Text(&person)),
        ("idem", Value::Text(key.key())),
    ];
    Ok(rows.one(SENT, of)?)
}

/// Says in `thread` what the call says, once however often it is made.
pub(crate) fn say(
    rows: &impl ScopedTx,
    thread: ThreadRef,
    op: &Admitted<MessageSend>,
    message: &NewMessage,
) -> Result<MessageId, Refusal> {
    if let Some(key) = op.key()
        && let Some(said) = sent(rows, key)?
    {
        return Ok(said.id);
    }
    add(rows, thread, &By::Caller(op), message)
}

pub struct Messages;

impl Messages {
    /// Posts what the call says in the thread of its person's own that it
    /// names, or in today's Daily one. The same call twice posts once: its
    /// key names the message.
    pub fn post(
        tx: &AthanorTx<'_, '_>,
        op: &Admitted<MessageSend>,
        message: NewMessage,
    ) -> Result<MessageId, Refusal> {
        let thread = match op.args().thread {
            None => daily(tx)?,
            Some(ThreadRef::Own(thread)) => {
                holds(tx, thread)?;
                thread
            }
            Some(ThreadRef::Shared(_)) => return Err(NO_THREAD),
        };
        say(tx, ThreadRef::Own(thread), op, &message)
    }
}
