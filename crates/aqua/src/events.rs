// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `thread.events`: a thread's messages and the changes of its turns, each
//! at its place, from its rows and from nothing else.
//!
//! A turn has one place, that of its last change: whoever comes back for
//! what they missed is told where a turn is, and not where it was.
//!
//! A chat that reads a thread, its person's own or a shared one, is told what
//! was said and done from that very chat, and what came of it. What its person
//! asks their Aqua in CYFR, beside a shared thread or in another chat is
//! answered there, what a schedule has it say is said there, and what others
//! say in a shared thread is said to who sits there: a chat's app reads all
//! that is said to the chat, and an answer may repeat what it was asked.

use std::collections::VecDeque;
use std::sync::Arc;

use arca::{EitherRead, ScopedRead, Store, StoreError, Value};
use prima::op::Stream as _;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, Seq, StandingId, ThreadRef};
use sanctum::{Event, Grant, Items, Source};
use tokio::sync::watch;

use crate::engine::either;
use crate::ops::ThreadEvents;
use crate::ops::thread::{
    Attached, Author, By, PlacedTile, PostedMessage, ThreadEvent, TurnChange, TurnChangeState,
    Unanswered,
};
use crate::tables::{
    ATTACHED_AFTER, AttachmentRow, ByRow, CHANGES_AFTER, CHANGES_OF, ChangeRow, EVENTS,
    MESSAGES_AFTER, MESSAGES_OF, MessageRow, PAUSED, TILES_BY, TURN, TURNED_BY, TileRow, TurnRow,
    Who, integer,
};
use crate::threads::{self, Threads};
use crate::tiles::Tiles;
use crate::unanswered;

/// How many are read at once.
const PAGE: u64 = 100;

const GAP: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("replay_gap"),
    "Too much has happened here since. Read the thread again.",
);

struct Events {
    store: Store,
    grant: Arc<Grant<ThreadEvents>>,
    /// The place of the last one that was read.
    after: Seq,
    read: VecDeque<Event<ThreadEvent>>,
    head: watch::Receiver<u64>,
}

/// The events of `grant`'s thread from after `after`, or from as far back as
/// the stream goes. Whoever comes back missed something only where the first they
/// would be told is further back than that. A chat is told what was said and done
/// from it alone, and misses nothing by all else that happened here.
pub(crate) async fn open(
    store: Store,
    grant: Grant<ThreadEvents>,
    after: Option<Seq>,
) -> Result<Source<Event<ThreadEvent>>, Refusal> {
    let grant = Arc::new(grant);
    // Before the first reading, so that nothing falls between the two.
    let head = store.signal(EVENTS);
    let held = grant.clone();
    let after = store.read(move |tx| {
        let (rows, thread) = (held.read(tx)?, held.subject().thread);
        if let ThreadRef::Own(thread) = thread {
            Threads::get(&rows, thread)?;
        }
        let window = u64::from(ThreadEvents::DECL.replay_items);
        let first = threads::head(&rows, thread)?.0.saturating_sub(window);
        match after {
            None => Ok(Seq(first)),
            Some(after) if after.0 >= first => Ok(after),
            Some(after) => {
                let next = page(&rows, &held, after)?.into_iter().next();
                let is_missed = next.is_some_and(|event| event.seq.0 <= first);
                if is_missed { Err(GAP) } else { Ok(after) }
            }
        }
    });
    let after = after.await?;
    let events = Events {
        store,
        grant,
        after,
        read: VecDeque::new(),
        head,
    };
    Ok(Source::new(events).after(after))
}

impl Items<Event<ThreadEvent>> for Events {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<ThreadEvent>>> {
        Box::pin(async move {
            loop {
                // Nothing goes out once the right has ended.
                if self.grant.revoked().is_cancelled() {
                    return None;
                }
                if let Some(event) = self.read.pop_front() {
                    self.after = event.seq;
                    return Some(event);
                }
                self.head.borrow_and_update();
                let (grant, after) = (self.grant.clone(), self.after);
                let page = self
                    .store
                    .read(move |tx| page(&grant.read(tx)?, &grant, after));
                // Whoever reads comes back for what they missed.
                self.read = page.await.ok()?.into();
                if self.read.is_empty() {
                    either(self.head.changed(), self.grant.revoked().cancelled()).await;
                }
            }
        })
    }
}

/// Everything of one page, as the rows have it: what was said, how turns
/// changed and which tiles were placed, each in order.
type Read = (Vec<MessageRow>, Vec<ChangeRow>, Vec<TileRow>);

/// What there is of `thread` after `after`, for whoever reads all of it.
fn whole(rows: &EitherRead<'_, '_>, thread: ThreadRef, after: Seq) -> Result<Read, Refusal> {
    let id = thread.to_string();
    let of = [
        ("thread", Value::Text(&id)),
        ("after", integer(after.0)),
        ("limit", integer(PAGE)),
    ];
    let changed = match thread {
        ThreadRef::Own(_) => rows.many(CHANGES_AFTER, of)?,
        ThreadRef::Shared(_) => Vec::new(),
    };
    let placed = Tiles::after(rows, thread, after, PAGE)?;
    Ok((rows.many(MESSAGES_AFTER, of)?, changed, placed))
}

/// The same of what was said and done from `chat`, and what came of it. No
/// other row counts against how many are read at once.
fn from_chat(
    rows: &EitherRead<'_, '_>,
    thread: ThreadRef,
    after: Seq,
    chat: StandingId,
) -> Result<Read, Refusal> {
    let (id, chat) = (thread.to_string(), chat.to_string());
    let of = [
        ("thread", Value::Text(&id)),
        ("after", integer(after.0)),
        ("standing", Value::Text(&chat)),
        ("limit", integer(PAGE)),
    ];
    let changed = match thread {
        ThreadRef::Own(_) => rows.many(CHANGES_OF, of)?,
        ThreadRef::Shared(_) => Vec::new(),
    };
    let placed = rows.many(TILES_BY, of)?;
    Ok((rows.many(MESSAGES_OF, of)?, changed, placed))
}

/// The next events of `grant`'s thread after `after`, in order.
fn page(
    rows: &EitherRead<'_, '_>,
    grant: &Grant<ThreadEvents>,
    after: Seq,
) -> Result<Vec<Event<ThreadEvent>>, Refusal> {
    let thread = grant.subject().thread;
    let id = thread.to_string();
    let (said, changed, placed) = match grant.standing() {
        Some(chat) => from_chat(rows, thread, after, chat)?,
        None => whole(rows, thread, after)?,
    };
    let through = said.last().map_or(after, |message| message.seq);
    let within = [
        ("thread", Value::Text(&id)),
        ("after", integer(after.0)),
        ("through", integer(through.0)),
    ];
    let mut attached: Vec<AttachmentRow> = rows.many(ATTACHED_AFTER, within)?;
    let mut events = Vec::new();
    for row in said {
        let (with, rest) = attached.into_iter().partition(|it| it.message == row.id);
        attached = rest;
        events.push(message(row, with));
    }
    for turn in changed {
        events.push(change(rows, &turn)?);
    }
    for tile in placed {
        let id = tile.turn.to_string();
        let by: Option<ByRow> = match thread {
            ThreadRef::Own(_) => rows.one(TURNED_BY, [("turn", Value::Text(&id))])?,
            ThreadRef::Shared(_) => None,
        };
        events.push(self::tile(tile, by.and_then(|ByRow(by)| by)));
    }
    events.sort_by_key(|event| event.seq);
    // Past its length a page of any kind may lack what comes between.
    events.truncate(PAGE as usize);
    Ok(events)
}

fn author(by: crate::tables::Author, person: prima::PersonId) -> Author {
    match by {
        crate::tables::Author::Person => Author::Person(person),
        crate::tables::Author::Aqua => Author::Aqua(person),
        crate::tables::Author::Home => Author::Home(person),
    }
}

/// Who of their person's crew it is by, as the thread says it.
fn by(who: Who) -> By {
    By {
        as_aqua: who.as_aqua,
        name: who.name,
        title: who.title,
    }
}

fn message(row: MessageRow, attached: Vec<AttachmentRow>) -> Event<ThreadEvent> {
    let attachments = attached.into_iter().map(|file| Attached {
        media_type: file.media_type,
        name: file.name,
        size: file.size,
    });
    let attachments: Vec<_> = attachments.collect();
    Event {
        seq: row.seq,
        data: ThreadEvent::Message(PostedMessage {
            at: row.at.0,
            attachments: (!attachments.is_empty()).then_some(attachments),
            author: author(row.author, row.person),
            body: row.body,
            by: row.by.map(by),
            id: row.id,
            pointing: row.pointing,
            waits: row.unbegun,
        }),
    }
}

fn tile(row: TileRow, who: Option<Who>) -> Event<ThreadEvent> {
    Event {
        seq: row.seq,
        data: ThreadEvent::Tile(PlacedTile {
            at: row.made_at.0,
            author: Author::Aqua(row.person),
            by: who.map(by),
            tile_kind: row.kind,
            id: row.id,
            title: row.title,
        }),
    }
}

/// Where a turn is now, and why it gave no answer where it failed.
fn change(rows: &EitherRead<'_, '_>, row: &ChangeRow) -> Result<Event<ThreadEvent>, StoreError> {
    let state = match row.shown.as_str() {
        "working" => TurnChangeState::Working,
        "waiting" => TurnChangeState::Waiting,
        PAUSED => TurnChangeState::Paused,
        "answered" => TurnChangeState::Answered,
        "stopped" => TurnChangeState::Stopped,
        "failed" => TurnChangeState::Failed,
        _ => return Err(StoreError::Corrupt { statement: "shown" }),
    };
    let turn: Option<TurnRow> = match state {
        TurnChangeState::Failed => {
            let id = row.turn.to_string();
            rows.one(TURN, [("turn", Value::Text(&id))])?
        }
        _ => None,
    };
    let why = turn
        .as_ref()
        .and_then(|turn| unanswered::why(&turn.state.phase));
    let says = turn
        .as_ref()
        .and_then(|turn| unanswered::says(&turn.state.phase));
    let is_installed = why == Some(Unanswered::ProgramInstalling);
    let program = turn
        .filter(|_| is_installed)
        .and_then(|it| it.brain_program);
    Ok(Event {
        seq: row.seq,
        data: ThreadEvent::Turn(TurnChange {
            by: row.by.clone().map(by),
            id: row.turn,
            program,
            says,
            state,
            why,
        }),
    })
}
