// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The threads that are a person's own: one for each day, those they keep
//! for some work, and those with one of their crew. A shared thread is
//! Sanctum's, and has no row here.

use arca::{AthanorTx, ScopedRead, ScopedTx, Value};
use prima::{Class, Reason, Refusal, Seq, ThreadId, ThreadRef};
use sanctum::CallKey;

use crate::cards::DAY_MS;
use crate::tables::{
    ADD_THREAD, CARD_CHANGED, CardRow, ChangeRow, DAILY, DROP_WAITS, EVERY_THREAD, LAST_CARD,
    LAST_CHANGE, LAST_MESSAGES, LISTED, MessageRow, NamedRow, SET_THREAD, STOP_THREAD, THREAD,
    THREAD_MADE, THREADS, ThreadKind, ThreadRow, WAITING_THREADS, integer, maybe,
};

pub(crate) const NO_THREAD: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("thread_not_found"),
    "There is no such thread.",
);
const NO_RANDOM: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("random_unavailable"),
    "That could not be done just now.",
);
const NOT_RENAMED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("daily_thread_keeps_its_name"),
    "A day's thread is called by its day.",
);

/// How many threads are listed at once.
pub(crate) const PAGE: u64 = 50;
/// How many threads are named at once of those with something unread.
pub(crate) const UNREAD: usize = 500;

/// The random part of an id.
pub(crate) fn random() -> Result<[u8; 10], Refusal> {
    let mut bytes = [0; 10];
    getrandom::fill(&mut bytes).map_err(|_| NO_RANDOM)?;
    Ok(bytes)
}

/// The place of the last thing that happened in `thread`: a message, a
/// change of a turn, or a card that was put there. Turns are of a person's own threads alone.
pub(crate) fn head(rows: &impl ScopedRead, thread: ThreadRef) -> Result<Seq, Refusal> {
    let id = thread.to_string();
    let of = [("thread", Value::Text(&id))];
    let last = [("thread", Value::Text(&id)), ("limit", integer(1))];
    let said: Option<MessageRow> = rows.one(LAST_MESSAGES, last)?;
    let placed: Option<CardRow> = rows.one(LAST_CARD, of)?;
    let changed: Option<ChangeRow> = match thread {
        ThreadRef::Own(_) => rows.one(LAST_CHANGE, of)?,
        ThreadRef::Shared(_) => None,
    };
    let places = [
        said.map(|it| it.seq),
        placed.map(|it| it.seq),
        changed.map(|it| it.seq),
    ];
    Ok(places.into_iter().flatten().max().unwrap_or_default())
}

/// The place of whatever happens in `thread` next.
pub(crate) fn next(rows: &impl ScopedRead, thread: ThreadRef) -> Result<Seq, Refusal> {
    head(rows, thread).map(|Seq(last)| Seq(last + 1))
}

/// A thread about to be made.
pub struct NewThread<'a> {
    pub title: &'a str,
    /// The one of the crew it is with. Without one, it is a workspace.
    pub member: Option<&'a str>,
}

/// What of a thread may be changed. None of either leaves it as it is.
#[derive(Default)]
pub struct ThreadChange<'a> {
    pub title: Option<&'a str>,
    pub archived: Option<bool>,
}

pub struct Threads;

/// The thread `id` of the person `rows` are of.
pub(crate) fn find(rows: &impl ScopedRead, id: ThreadId) -> Result<Option<ThreadRow>, Refusal> {
    let id = id.to_string();
    Ok(rows.one(THREAD, [("thread", Value::Text(&id))])?)
}

impl Threads {
    /// The thread `id` of this person's own, or that there is none.
    pub(crate) fn get(rows: &impl ScopedRead, id: ThreadId) -> Result<ThreadRow, Refusal> {
        find(rows, id)?.ok_or(NO_THREAD)
    }

    /// Holds back all that was said in `thread` by now: none of it begins a
    /// turn.
    pub(crate) fn stops(rows: &AthanorTx<'_, '_>, thread: ThreadId) -> Result<(), Refusal> {
        let (id, at) = (thread.to_string(), head(rows, ThreadRef::Own(thread))?);
        rows.run(
            STOP_THREAD,
            [("thread", Value::Text(&id)), ("at", integer(at.0))],
        )?;
        let of = ThreadRef::Own(thread).to_string();
        rows.run(DROP_WAITS, [("thread", Value::Text(&of))])?;
        Ok(())
    }

    /// Those in which something is to be done and no turn goes on.
    pub(crate) fn waiting(rows: &impl ScopedRead) -> Result<Vec<ThreadId>, Refusal> {
        let waiting: Vec<NamedRow<_>> = rows.many(WAITING_THREADS, ())?;
        Ok(waiting.into_iter().map(|NamedRow(id)| id).collect())
    }

    /// Today's Daily thread, made if this is the first that is said in it.
    /// A day is one of UTC.
    pub(crate) fn daily(rows: &AthanorTx<'_, '_>) -> Result<ThreadId, Refusal> {
        let at = rows.now();
        let day = integer(at.0 / DAY_MS);
        if let Some(thread) = rows.one::<_, ThreadRow>(DAILY, [("day", day)])? {
            return Ok(thread.id);
        }
        let thread = ThreadId::mint(at.0, random()?);
        let id = thread.to_string();
        let row = [
            ("thread_id", Value::Text(&id)),
            ("kind", Value::Text(ThreadKind::Daily.name())),
            ("day", integer(at.0 / DAY_MS)),
            ("title", Value::Text("")),
            ("archived", integer(0)),
            ("member", Value::Null),
            ("idem", Value::Null),
            ("at", integer(at.0)),
        ];
        rows.run(ADD_THREAD, row)?;
        rows.signal(LISTED.within(rows.scope()));
        Ok(thread)
    }

    /// Makes a thread for some work, or with one of the crew. The same call
    /// twice makes one: its key names the thread.
    pub(crate) fn make(
        rows: &AthanorTx<'_, '_>,
        new: &NewThread<'_>,
        key: Option<&CallKey>,
    ) -> Result<ThreadId, Refusal> {
        if let Some(made) = key.map(|key| Self::made(rows, key)).transpose()?.flatten() {
            return Ok(made);
        }
        let at = rows.now();
        let thread = ThreadId::mint(at.0, random()?);
        let id = thread.to_string();
        let kind = match new.member {
            None => ThreadKind::Workspace,
            Some(_) => ThreadKind::Crew,
        };
        let row = [
            ("thread_id", Value::Text(&id)),
            ("kind", Value::Text(kind.name())),
            ("day", Value::Null),
            ("title", Value::Text(new.title)),
            ("archived", integer(0)),
            ("member", maybe(new.member)),
            ("idem", maybe(key.map(CallKey::key))),
            ("at", integer(at.0)),
        ];
        rows.run(ADD_THREAD, row)?;
        rows.signal(CARD_CHANGED);
        rows.signal(LISTED.within(rows.scope()));
        Ok(thread)
    }

    /// The thread the call of `key` made, if it made one.
    pub(crate) fn made(rows: &impl ScopedRead, key: &CallKey) -> Result<Option<ThreadId>, Refusal> {
        let made: Option<ThreadRow> = rows.one(THREAD_MADE, [("idem", Value::Text(key.key()))])?;
        Ok(made.map(|thread| thread.id))
    }

    /// The newest threads made before `before`, of those put away or of
    /// those that are not.
    pub(crate) fn list(
        rows: &impl ScopedRead,
        before: Option<ThreadId>,
        archived: bool,
    ) -> Result<Vec<ThreadRow>, Refusal> {
        // Past every id there is.
        let last = format!("{}~", ThreadId::PREFIX);
        let before = before.map_or(last, |id| id.to_string());
        let of = [
            ("archived", integer(archived.into())),
            ("before", Value::Text(&before)),
            ("limit", integer(PAGE + 1)),
        ];
        Ok(rows.many(THREADS, of)?)
    }

    /// Every one there is, those put away among them.
    pub(crate) fn every(rows: &impl ScopedRead) -> Result<Vec<ThreadRow>, Refusal> {
        Ok(rows.many(EVERY_THREAD, ())?)
    }

    pub(crate) fn change(
        rows: &AthanorTx<'_, '_>,
        id: ThreadId,
        change: &ThreadChange<'_>,
    ) -> Result<ThreadRow, Refusal> {
        let mut thread = Self::get(rows, id)?;
        if let Some(title) = change.title {
            if thread.kind == ThreadKind::Daily {
                return Err(NOT_RENAMED);
            }
            title.clone_into(&mut thread.title);
        }
        thread.archived = change.archived.unwrap_or(thread.archived);
        let id = id.to_string();
        let row = [
            ("thread", Value::Text(&id)),
            ("title", Value::Text(&thread.title)),
            ("archived", integer(thread.archived.into())),
        ];
        rows.run(SET_THREAD, row)?;
        rows.signal(CARD_CHANGED);
        rows.signal(LISTED.within(rows.scope()));
        Ok(thread)
    }
}
