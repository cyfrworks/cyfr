// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and streams Aqua owns.

use std::sync::Arc;

use aqua_core::{Asks, MAX_RESULT_BYTES, Mark, NewMessage, links};
use arca::{Lane, ScopedRead, StoreError, Tx as _, WriteTx};
use prima::json::Document;
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{Actor, Class, Reason, Refusal, ScopeId, Seq, ThreadRef, TileId};
use sanctum::{Admitted, CallKey, Event, Execution, Grant, Repeat, Source};

use crate::crew::Crew;
use crate::engine::Engine;
use crate::hand::Doing;
use crate::lists::News;
use crate::messages::{self, Attaching, By, Messages};
use crate::notes::{self, NoteBy, Notes};
use crate::ops::note::{Note, NoteBy as Wrote};
use crate::ops::thread::{Lists, Thread, ThreadEvent, ThreadKind as Kind, Unread};
use crate::ops::tile::{
    Answered, Now, Tile, TileActRefusedReason, TileAsks, TileMark, TileOpenLinkRefusedReason,
    TileStands,
};
use crate::ops::{
    CrewHandlers, CrewInspect, CrewInspectAnswer, CrewList, CrewListAnswer, CrewMakeAqua,
    CrewMakeAquaAnswer, CrewSet, CrewSetAnswer, MessageAttachment, MessageAttachmentAnswer,
    MessageHandlers, MessageSend, MessageSendAnswer, NoteAdd, NoteAddAnswer, NoteHandlers,
    NoteList, NoteListAnswer, NoteRemove, NoteRemoveAnswer, ThreadChanges, ThreadCreate,
    ThreadCreateAnswer, ThreadEvents, ThreadHandlers, ThreadList, ThreadListAnswer, ThreadSeen,
    ThreadSeenAnswer, ThreadStop, ThreadStopAnswer, ThreadUnread, ThreadUnreadAnswer, ThreadUpdate,
    ThreadUpdateAnswer, TileAct, TileActAnswer, TileHandlers, TileList, TileListAnswer,
    TileOpenLink, TileOpenLinkAnswer, TileOpenLinkArgs, TilesChanges, TilesHandlers,
};
use crate::tables::{MessageRow, StandsRow, ThreadKind, ThreadRow, TileRow, json as written};
use crate::threads::{self, NewThread, ThreadChange, Threads};
use crate::tiles::{Acted, NO_TILE, Reach, Tiles};
use crate::turns::{self, Begun};
use crate::{Aqua, canvas, events, lists};

const NOT_ASIDE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("aside_needs_a_shared_thread"),
    "Only a message beside a shared thread can go to your Aqua alone.",
);
const NOT_BASE64: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("attachment_malformed"),
    "An attached file couldn't be read.",
);
const NO_PIECE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("piece_invalid"),
    "You can't read from there. Continue from the point the last piece gave.",
);
const NO_NOTE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("note_name_malformed"),
    "Name a note by its number.",
);

const NO_THREAD_NAMED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_unnamed"),
    "Say which thread's tiles you want.",
);

/// The most bytes of an attached file one answer has.
const PIECE_BYTES: usize = 32 * 1024;

fn sent(message: &MessageRow) -> MessageSendAnswer {
    MessageSendAnswer::Sent {
        message: message.id,
        seq: message.seq.0,
        thread: message.thread,
    }
}

/// The message `id`, which `rows` holds.
fn posted(rows: &impl ScopedRead, id: prima::MessageId) -> Result<MessageRow, Refusal> {
    Ok(messages::get(rows, id)?.ok_or(StoreError::Internal)?)
}

/// Posts what `call` says and, in a thread of its person's own, begins the
/// turn that answers it. Nobody's Aqua answers in a shared one. What is
/// said aside goes to its person's own Aqua, beside the shared thread it
/// names, and is read by nobody else.
fn receive(
    engine: &Engine,
    tx: &WriteTx<'_>,
    call: &Admitted<MessageSend>,
    files: Vec<Attaching>,
) -> Result<(MessageSendAnswer, Option<Begun>), Refusal> {
    let args = call.args();
    let message = NewMessage {
        body: args.body.clone(),
    };
    let beside = match (args.thread, args.aside.unwrap_or(false)) {
        (Some(at @ ThreadRef::Shared(thread)), false) => {
            let rows = tx.shared(&call.seat(tx, thread)?);
            let (id, first) = messages::say(tx, (&rows, at), call, None, &message)?;
            if first {
                messages::attach(&rows, id, files)?;
            }
            return Ok((sent(&posted(&rows, id)?), None));
        }
        (Some(ThreadRef::Shared(thread)), true) => {
            // They sit there now, or they ask nothing beside it.
            drop(call.seat(tx, thread)?);
            Some(thread)
        }
        (Some(ThreadRef::Own(_)) | None, true) => return Err(NOT_ASIDE),
        (Some(ThreadRef::Own(_)) | None, false) => None,
    };
    let rows = tx.athanor(&call.enter(tx)?);
    let (id, first) = match beside {
        None => (Messages::post(tx, &rows, call, message)?, true),
        Some(_) => {
            let thread = ThreadRef::Own(Threads::daily(&rows, rows.now())?);
            messages::say(tx, (&rows, thread), call, beside, &message)?
        }
    };
    // What a repeated call attaches is there already, or was never taken.
    if first && messages::attached(&rows, id)?.is_empty() {
        messages::attach(&rows, id, files)?;
    }
    let said = posted(&rows, id)?;
    let turn = match said.thread {
        ThreadRef::Own(thread) => engine.turns(tx, &rows).answer(thread)?,
        ThreadRef::Shared(_) => None,
    };
    Ok((sent(&said), turn))
}

impl Aqua {
    /// Stages what `call` attaches, charged to its person, before the
    /// transaction that says it.
    async fn stages(&self, call: &Arc<Admitted<MessageSend>>) -> Result<Vec<Attaching>, Refusal> {
        let Some(attached) = call.args().attachments.as_ref().filter(|it| !it.is_empty()) else {
            return Ok(Vec::new());
        };
        let mut files = Vec::new();
        for file in attached {
            let bytes = prima::b64::decode(&file.base64).ok_or(NOT_BASE64)?;
            files.push((file.name.clone(), file.media_type.clone(), bytes));
        }
        // Where it is kept, as the call says now. It is asked again where
        // it is written.
        let of = call.clone();
        let placed = self.engine.store().read(move |tx| {
            let own = of.enter(tx)?.athanor();
            let scope = match (of.args().thread, of.args().aside.unwrap_or(false)) {
                (Some(ThreadRef::Shared(thread)), false) => {
                    ScopeId::Shared(of.seat(tx, thread)?.thread())
                }
                _ => ScopeId::Athanor(own),
            };
            Ok::<_, Refusal>((scope, own))
        });
        let (scope, payer) = placed.await?;
        let blobs = &self.engine.blobs;
        let total = files.iter().map(|(_, _, bytes)| bytes.len() as u64).sum();
        let mut charge = blobs.charge(payer, total).await?;
        let mut staged = Vec::new();
        for (name, media_type, bytes) in files {
            let part = charge.part(bytes.len() as u64)?;
            staged.push(Attaching {
                name,
                media_type,
                staged: blobs.stage(scope, &part, bytes).await?,
                charge: part,
            });
        }
        Ok(staged)
    }
}

impl MessageHandlers for Aqua {
    fn attachment(
        &self,
        call: Admitted<MessageAttachment>,
    ) -> BoxFuture<'_, Result<MessageAttachmentAnswer, Refusal>> {
        Box::pin(async move {
            let from = call.args().from.unwrap_or_default();
            let found = self.engine.store().read(move |tx| {
                let args = call.args();
                let (message, index) = (args.message, args.index);
                match args.thread {
                    at @ ThreadRef::Shared(thread) => {
                        // They sit there now, in what reads the row.
                        let rows = tx.shared(&call.seat(tx, thread)?);
                        messages::attachment(&rows, at, message, index)
                    }
                    at @ ThreadRef::Own(_) => {
                        let rows = tx.athanor(&call.enter(tx)?);
                        messages::attachment(&rows, at, message, index)
                    }
                }
            });
            let (file, blob) = found.await?;
            // No piece begins past the end, and nothing is read to say so.
            if from > 0 && from >= file.size {
                return Err(NO_PIECE);
            }
            let bytes = self.engine.blobs.read(&blob).await?;
            let from = usize::try_from(from).map_err(|_| NO_PIECE)?;
            let end = bytes.len().min(from + PIECE_BYTES);
            let piece = bytes.get(from..end).ok_or(NO_PIECE)?;
            Ok(MessageAttachmentAnswer::Piece {
                base64: prima::b64::encode(piece),
                media_type: file.media_type,
                name: file.name,
                next: (end < bytes.len()).then_some(end as u64),
                size: file.size,
            })
        })
    }

    fn send(
        &self,
        call: Admitted<MessageSend>,
    ) -> BoxFuture<'_, Result<MessageSendAnswer, Refusal>> {
        Box::pin(async move {
            let call = Arc::new(call);
            let files = self.stages(&call).await?;
            let engine = self.engine.clone();
            let received = move |tx: &WriteTx<'_>| receive(&engine, tx, &call, files);
            let (answer, turn) = self.engine.store().write(Lane::Normal, received).await?;
            if let Some(turn) = turn {
                self.engine.start(turn);
            }
            Ok(answer)
        })
    }

    fn send_repeat(
        &self,
        call: Repeat<MessageSend>,
    ) -> BoxFuture<'_, Result<MessageSendAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            // The rows the call reached, if its right stands and, where it
            // reached a shared thread, its person sits there still.
            let (rows, key, args) = (call.read(tx)?, call.key(), call.args());
            let said = match (args.thread, args.aside.unwrap_or(false)) {
                // What was said aside is kept among its person's own, and
                // was said beside that very thread.
                (Some(ThreadRef::Shared(thread)), true) => {
                    let own = tx.read_athanor(&call.enter(tx)?);
                    let said = messages::sent(&own, key.person(), key.key())?;
                    said.filter(|said| said.beside == Some(thread))
                }
                _ => messages::sent(&rows, key.person(), key.key())?,
            };
            let said = said.ok_or(Repeat::<MessageSend>::unanswerable())?;
            Ok(sent(&said))
        }))
    }
}

fn thread(rows: &impl ScopedRead, row: ThreadRow) -> Result<Thread, Refusal> {
    let member = row.member.as_deref();
    let answers = member
        .map(|name| Crew::answers_there(rows, name))
        .transpose()?;
    Ok(Thread {
        retired: answers.filter(|answers| !answers).map(|_| true),
        archived: row.archived,
        at: row.at.0,
        day: row.day,
        id: row.id,
        kind: match row.kind {
            ThreadKind::Daily => Kind::Daily,
            ThreadKind::Workspace => Kind::Workspace,
            ThreadKind::Crew => Kind::Crew,
        },
        member: row.member,
        title: row.title,
    })
}

impl ThreadHandlers for Aqua {
    fn create(
        &self,
        call: Admitted<ThreadCreate>,
    ) -> BoxFuture<'_, Result<ThreadCreateAnswer, Refusal>> {
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let args = call.args();
            if let Some(member) = &args.member {
                // It is with somebody there is.
                Crew::who(&rows, Some(member))?;
            }
            let new = NewThread {
                title: &args.title,
                member: args.member.as_deref(),
            };
            let thread = Threads::make(&rows, &new, call.key())?;
            Ok(ThreadCreateAnswer::Created { thread })
        }))
    }

    fn create_repeat(
        &self,
        call: Repeat<ThreadCreate>,
    ) -> BoxFuture<'_, Result<ThreadCreateAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let made = Threads::made(&call.read(tx)?, call.key())?;
            let thread = made.ok_or(Repeat::<ThreadCreate>::unanswerable())?;
            Ok(ThreadCreateAnswer::Created { thread })
        }))
    }

    fn list(&self, call: Admitted<ThreadList>) -> BoxFuture<'_, Result<ThreadListAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let args = call.args();
            let mut found = Threads::list(&rows, args.before, args.archived.unwrap_or(false))?;
            let more = found.len() as u64 > threads::PAGE;
            found.truncate(threads::PAGE as usize);
            let next = found.last().filter(|_| more).map(|thread| thread.id);
            let threads = found.into_iter().map(|row| thread(&rows, row));
            Ok(ThreadListAnswer::Threads {
                next,
                threads: threads.collect::<Result<_, _>>()?,
            })
        }))
    }

    fn update(
        &self,
        call: Admitted<ThreadUpdate>,
    ) -> BoxFuture<'_, Result<ThreadUpdateAnswer, Refusal>> {
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let args = call.args();
            let change = ThreadChange {
                title: args.title.as_deref(),
                archived: args.archived,
            };
            let changed = Threads::change(&rows, args.thread, &change)?;
            Ok(ThreadUpdateAnswer::Updated {
                thread: thread(&rows, changed)?,
            })
        }))
    }

    fn stop(&self, call: Admitted<ThreadStop>) -> BoxFuture<'_, Result<ThreadStopAnswer, Refusal>> {
        let engine = self.engine.clone();
        Box::pin(async move {
            let (person, thread) = (call.person(), call.args().thread);
            // An answer that is being committed is first, and the stop comes
            // after it. From here on none is, until this is written or
            // refused; and it is written before whatever else waits to be.
            let stopping = Doing::Stopping(person, thread);
            let committing = Doing::Committing(person, thread);
            let stopping = engine.hand.take_after(stopping, committing).await;
            let store = self.engine.store();
            let stopped = store.write(Lane::Control, move |tx| {
                let _stopping = stopping;
                let rows = tx.athanor(&call.enter(tx)?);
                Threads::get(&rows, thread)?;
                let stopped = engine.turns(tx, &rows).stop(thread, call.standing())?;
                Ok(stopped.map_or(ThreadStopAnswer::Idle {}, |turn| {
                    ThreadStopAnswer::Stopped { turn }
                }))
            });
            stopped.await
        })
    }

    /// What goes on by now began after the stop, or was gone by then: the same
    /// stop ends nothing of it.
    fn stop_repeat(
        &self,
        call: Repeat<ThreadStop>,
    ) -> BoxFuture<'_, Result<ThreadStopAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            drop(call.read(tx)?);
            Ok(ThreadStopAnswer::Idle {})
        }))
    }

    fn unread(
        &self,
        call: Admitted<ThreadUnread>,
    ) -> BoxFuture<'_, Result<ThreadUnreadAnswer, Refusal>> {
        let shared_threads = self.engine.sanctum.shared_threads();
        Box::pin(self.engine.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let seats = call.seats(tx)?;
            let shared = seats.iter().map(|seat| (seat.thread(), tx.shared(seat)));
            let mut news = lists::unread(call.person(), &rows, shared)?;
            if let Some(after) = &call.args().after {
                news.retain(|news| news.thread.to_string() > *after);
            }
            let more = news.len() > threads::UNREAD;
            news.truncate(threads::UNREAD);
            let sits = |thread| seats.iter().find(|seat| seat.thread() == thread);
            let threads = news.into_iter().map(|News { thread, seq }| {
                let archived = match thread {
                    ThreadRef::Own(own) => Threads::get(&rows, own)?.archived,
                    ThreadRef::Shared(shared) => match sits(shared) {
                        Some(seat) => shared_threads.is_put_away(tx, seat)?,
                        None => false,
                    },
                };
                Ok(Unread {
                    archived,
                    seq: seq.0,
                    thread,
                })
            });
            let threads = threads.collect::<Result<_, Refusal>>()?;
            Ok(ThreadUnreadAnswer::Unread { more, threads })
        }))
    }

    fn seen(&self, call: Admitted<ThreadSeen>) -> BoxFuture<'_, Result<ThreadSeenAnswer, Refusal>> {
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let args = call.args();
            let rows = tx.athanor(&call.enter(tx)?);
            let last = match args.thread {
                // They sit there now, or have seen nothing of it.
                at @ ThreadRef::Shared(thread) => {
                    threads::head(&tx.shared(&call.seat(tx, thread)?), at)?
                }
                at @ ThreadRef::Own(thread) => {
                    Threads::get(&rows, thread)?;
                    threads::head(&rows, at)?
                }
            };
            lists::sees(&rows, args.thread, Seq(args.seq), last)?;
            Ok(ThreadSeenAnswer::Seen {})
        }))
    }

    fn changes(
        &self,
        grant: Grant<ThreadChanges>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Projected<Lists>>>, Refusal>> {
        Box::pin(lists::open(self.engine.store(), grant, after))
    }

    fn events(
        &self,
        grant: Grant<ThreadEvents>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<ThreadEvent>>, Refusal>> {
        Box::pin(events::open(self.engine.store().clone(), grant, after))
    }
}

impl CrewHandlers for Aqua {
    fn list(&self, call: Admitted<CrewList>) -> BoxFuture<'_, Result<CrewListAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let (aqua, members, next) = Crew::list(&rows, call.args().after.as_deref())?;
            let you = match call.execution() {
                Some(Execution::Turn { turn, .. }) => turns::by(&rows, turn)?,
                Some(Execution::Run { .. }) | None => None,
            };
            Ok(CrewListAnswer::Crew {
                aqua,
                members,
                next,
                you: you.map(|you| you.name),
            })
        }))
    }

    fn inspect(
        &self,
        call: Admitted<CrewInspect>,
    ) -> BoxFuture<'_, Result<CrewInspectAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let crew = Crew::inspect(&rows, &call.args().name)?;
            Ok(CrewInspectAnswer::Crew { crew })
        }))
    }

    fn make_aqua(
        &self,
        call: Admitted<CrewMakeAqua>,
    ) -> BoxFuture<'_, Result<CrewMakeAquaAnswer, Refusal>> {
        let engine = self.engine.clone();
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let made = Crew::make_aqua(&rows, call.args())?;
            // What was said while their Aqua was nobody may begin.
            let next = engine.turns(tx, &rows).looks_again()?;
            engine.starts_after(tx, next);
            Ok(made)
        }))
    }

    fn set(&self, call: Admitted<CrewSet>) -> BoxFuture<'_, Result<CrewSetAnswer, Refusal>> {
        let (engine, shipped) = (self.engine.clone(), self.shipped.clone());
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            let rows = tx.athanor(&grant);
            let used = |entry: &_| engine.sanctum.in_use(&tx.read_athanor(&grant), entry);
            let faces = shipped.as_deref().map(crate::seed::Shipped::faces);
            let set = Crew::set(&rows, call.args(), faces, used)?;
            // What waited for somebody who did not read, or for an Aqua that was
            // nobody, may begin.
            let next = engine.turns(tx, &rows).looks_again()?;
            engine.starts_after(tx, next);
            Ok(set)
        }))
    }
}

/// A note's name: its number among its person's.
fn numbered(name: &str) -> Result<u64, Refusal> {
    let digits = !name.is_empty() && name.bytes().all(|b| b.is_ascii_digit());
    name.parse().ok().filter(|_| digits).ok_or(NO_NOTE)
}

impl NoteHandlers for Aqua {
    fn add(&self, call: Admitted<NoteAdd>) -> BoxFuture<'_, Result<NoteAddAnswer, Refusal>> {
        let engine = self.engine.clone();
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let key = call.key().map(CallKey::key);
            let body = &call.args().body;
            // What a turn keeps is kept with all the turn drew on.
            let number = match (call.execution(), call.actor()) {
                (Some(Execution::Turn { turn, .. }), Actor::Turn { person, .. }) => {
                    let read = engine.turns(tx, &rows).turn(turn)?.state.read_scopes;
                    Notes::add(&rows, &NoteBy::Aqua(person, turn, &read), body, key)?
                }
                _ => Notes::add(&rows, &NoteBy::Person(call.person()), body, key)?,
            };
            Ok(NoteAddAnswer::Added {
                note: number.to_string(),
            })
        }))
    }

    fn add_repeat(&self, call: Repeat<NoteAdd>) -> BoxFuture<'_, Result<NoteAddAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let made = Notes::made(&call.read(tx)?, call.key().key())?;
            let number = made.ok_or(Repeat::<NoteAdd>::unanswerable())?;
            Ok(NoteAddAnswer::Added {
                note: number.to_string(),
            })
        }))
    }

    fn list(&self, call: Admitted<NoteList>) -> BoxFuture<'_, Result<NoteListAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let before = call.args().before.as_deref().map(numbered).transpose()?;
            let mut found = Notes::list(&rows, before, notes::PAGE + 1)?;
            let more = found.len() as u64 > notes::PAGE;
            found.truncate(notes::PAGE as usize);
            let next = found
                .last()
                .filter(|_| more)
                .map(|note| note.number.to_string());
            let mut listed = Vec::new();
            for note in found {
                // Whoever reads a note has read what it was written from.
                for scope in note.source_scopes.iter() {
                    call.drew_on(*scope);
                }
                listed.push(Note {
                    at: note.at.0,
                    body: note.body,
                    by: if note.by_aqua {
                        Wrote::Aqua
                    } else {
                        Wrote::Person
                    },
                    note: note.number.to_string(),
                });
            }
            Ok(NoteListAnswer::Notes {
                next,
                notes: listed,
            })
        }))
    }

    fn remove(
        &self,
        call: Admitted<NoteRemove>,
    ) -> BoxFuture<'_, Result<NoteRemoveAnswer, Refusal>> {
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let gone = Notes::remove(&rows, numbered(&call.args().note)?)?;
            Ok(if gone {
                NoteRemoveAnswer::Removed {}
            } else {
                NoteRemoveAnswer::Absent {}
            })
        }))
    }
}

/// The most one answer that lists several tiles is, in bytes as it is
/// written: a turn is told all of it, and which tile comes next. What is not
/// of a tile is well within the rest of what a turn is told.
const LISTED_BYTES: usize = MAX_RESULT_BYTES - 1024;
/// The most tiles one answer lists.
const LISTED: usize = 15;

/// A tile as whoever lists it reads it.
fn listed(reach: &Reach, stands: &StandsRow, tile: TileRow) -> Tile {
    let (asks, labels, question) = (tile.asks, tile.labels(), tile.question());
    Tile {
        after: tile.follows,
        answer: tile.answer.map(|answer| Answered {
            at: answer.at.0,
            picked: labels,
            words: answer.words,
        }),
        by: tile.person,
        holds: reach.holds(tile.id),
        asks: match asks {
            Asks::None => TileAsks::None,
            Asks::One => TileAsks::One,
            Asks::Many => TileAsks::Many,
            Asks::Words => TileAsks::Words,
        },
        tile: tile.id,
        tile_kind: tile.kind,
        choices: asks.picks().then_some(tile.choices),
        cut: None,
        closed_at: tile.closed_at.map(|at| at.0),
        inside: tile.inside,
        key: reach.key(stands),
        made_at: tile.made_at.0,
        question,
        mark: match tile.mark {
            Mark::Open => TileMark::Open,
            Mark::Done => TileMark::Done,
            Mark::Dropped => TileMark::Dropped,
        },
        params: tile.params,
        revision: tile.revision,
        stands: match reach.stands(stands) {
            Mark::Open => TileStands::Open,
            Mark::Done => TileStands::Done,
            Mark::Dropped => TileStands::Dropped,
        },
        text: tile.text,
        title: tile.title,
        waits: reach.waits(stands),
    }
}

/// As much of the beginning of `text` as is written in `most` bytes, and how
/// many bytes that is.
fn begins(text: &str, most: usize) -> Result<(&str, usize), Refusal> {
    let mut bytes = 0;
    for (at, c) in text.char_indices() {
        // Without the quotes around it.
        let next = bytes + written(&c)?.len() - 2;
        if next > most {
            return Ok((&text[..at], bytes));
        }
        bytes = next;
    }
    Ok((text, bytes))
}

/// `tile` as an answer of its own holds it: whole, or with its text and its
/// answer's words cut to what is left beside all else it says. Neither takes
/// more than half of that while the other needs it. All else a tile says is
/// never too much by itself.
fn fitted(mut tile: Tile) -> Result<Tile, Refusal> {
    if written(&tile)?.len() <= LISTED_BYTES {
        return Ok(tile);
    }
    let text = std::mem::take(&mut tile.text);
    let answer = tile.answer.as_mut();
    let words = answer.map(|it| std::mem::take(&mut it.words));
    let words = words.unwrap_or_default();
    tile.cut = Some(true);
    let room = LISTED_BYTES.saturating_sub(written(&tile)?.len());
    let (_, of_words) = begins(&words, room / 2)?;
    let (text, of_text) = begins(&text, room - of_words)?;
    text.clone_into(&mut tile.text);
    if let Some(answer) = &mut tile.answer {
        begins(&words, room - of_text)?
            .0
            .clone_into(&mut answer.words);
    }
    Ok(tile)
}

/// The tiles of `thread` that `call` asks for. Whoever asks has read the thread,
/// and all that each tile was written from which decides what they are told: one
/// they are told of, one they go by, and the next, of which they are told that
/// it is there. A person who asks for one tile alone reads it whole: a turn is told no
/// more of a tile than one answer to it holds.
fn list_tiles(
    call: &Admitted<TileList>,
    rows: &impl ScopedRead,
    thread: ThreadRef,
) -> Result<TileListAnswer, Refusal> {
    let args = call.args();
    let whole = args.tile.is_some() && call.execution().is_none();
    call.drew_on(rows.scope());
    let reach = Reach::of(rows, thread)?;
    let found = |tile: TileId| {
        let tile = reach.whole(rows, tile)?.ok_or(NO_TILE)?;
        let from = tile.source_scopes.iter();
        from.for_each(|scope| call.drew_on(*scope));
        Ok::<_, Refusal>(tile)
    };
    for goes_by in args.inside.iter().chain(&args.after) {
        found(*goes_by)?;
    }
    let is_closed = args.closed.unwrap_or(false);
    let is_asked = |tile: &&StandsRow| match (args.tile, args.inside) {
        (Some(one), _) => tile.id == one,
        (None, Some(outer)) => reach.is_inside(tile, outer) && reach.stands(tile) != Mark::Dropped,
        (None, None) => (reach.stands(tile) != Mark::Open) == is_closed,
    };
    let past = match args.after {
        Some(after) => {
            let mut all = reach.iter();
            all.find(|(_, tile)| tile.id == after).ok_or(NO_TILE)?.0 + 1
        }
        None => 0,
    };
    let mut asked = reach.iter().skip(past).map(|(_, tile)| tile);
    let mut asked = asked.by_ref().filter(is_asked).peekable();
    let (mut tiles, mut bytes) = (Vec::new(), 0);
    while let Some(stands) = asked.peek() {
        let tile = listed(&reach, stands, found(stands.id)?);
        // The first is told whatever it holds, so that the next is reached.
        let tile = if tiles.is_empty() && !whole {
            fitted(tile)?
        } else {
            tile
        };
        // With the comma after it.
        bytes += written(&tile)?.len() + 1;
        if !tiles.is_empty() && (bytes > LISTED_BYTES || tiles.len() == LISTED) {
            break;
        }
        tiles.push(tile);
        asked.next();
    }
    if args.tile.is_some() && tiles.is_empty() {
        return Err(NO_TILE);
    }
    let next = tiles
        .last()
        .filter(|_| asked.peek().is_some())
        .map(|it| it.tile);
    Ok(TileListAnswer::Tiles { tiles, next })
}

/// Whether the tile of `args` holds its link, as `rows` have it now.
fn holds_link(
    rows: &impl ScopedRead,
    args: &TileOpenLinkArgs,
) -> Result<TileOpenLinkAnswer, Refusal> {
    let tile = Reach::of(rows, args.thread)?.whole(rows, args.tile)?;
    let tile = tile.ok_or(NO_TILE)?;
    let reason = if tile.revision != args.revision {
        TileOpenLinkRefusedReason::Stale
    } else if links(&tile.text).any(|link| link == args.url) {
        return Ok(TileOpenLinkAnswer::Found {});
    } else {
        TileOpenLinkRefusedReason::NoLink
    };
    Ok(TileOpenLinkAnswer::Refused { reason })
}

impl TileHandlers for Aqua {
    fn act(&self, call: Admitted<TileAct>) -> BoxFuture<'_, Result<TileActAnswer, Refusal>> {
        let engine = self.engine.clone();
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let args = call.args();
            let acted = match args.thread {
                at @ ThreadRef::Shared(thread) => {
                    let rows = tx.shared(&call.seat(tx, thread)?);
                    Tiles::act(&rows, at, &args.acts)?
                }
                at @ ThreadRef::Own(thread) => {
                    let rows = tx.athanor(&call.enter(tx)?);
                    let acted = Tiles::act(&rows, at, &args.acts)?;
                    if let Acted::Done(done) = &acted
                        && let (Some(said), Some((tile, revision))) =
                            (&done.said, done.tiles.first())
                    {
                        // In their own thread it is said to their Aqua, which
                        // answers all of it at once. Whoever answers it has
                        // read what the tiles were written from.
                        let key = format!("home:tile:{tile}:{revision}");
                        let by = By::Home {
                            person: call.person(),
                            via: None,
                            surface: "tile",
                            key: &key,
                            read: &done.read,
                            zone: None,
                            fired: None,
                            asked: None,
                        };
                        messages::note(&rows, at, &by, said)?;
                        let next = engine.turns(tx, &rows).begins_next(thread)?;
                        engine.starts_after(tx, next.into_iter().collect());
                    }
                    acted
                }
            };
            Ok(match acted {
                Acted::Done(done) => {
                    let tiles = done.tiles.into_iter();
                    let tiles = tiles.map(|(tile, revision)| Now { tile, revision });
                    TileActAnswer::Acted {
                        tiles: tiles.collect(),
                    }
                }
                Acted::Stale { at, revision } => TileActAnswer::Refused {
                    at: at as u64,
                    reason: TileActRefusedReason::Stale,
                    revision,
                },
            })
        }))
    }

    fn list(&self, call: Admitted<TileList>) -> BoxFuture<'_, Result<TileListAnswer, Refusal>> {
        let sanctum = self.engine.sanctum.clone();
        Box::pin(
            self.engine
                .store()
                .read(move |tx| match call.args().thread {
                    Some(at @ ThreadRef::Shared(thread)) => {
                        let seat = call.seat(tx, thread)?;
                        sanctum.shared_threads().hears(tx, &call, &seat)?;
                        list_tiles(&call, &tx.shared(&seat), at)
                    }
                    own => {
                        let its = call.place(tx)?.map(|it| ThreadRef::Own(it.thread()));
                        let thread = own.or(its).ok_or(NO_THREAD_NAMED)?;
                        call.acts_in(tx, thread)?;
                        list_tiles(&call, &tx.athanor(&call.enter(tx)?), thread)
                    }
                }),
        )
    }

    fn open_link(
        &self,
        call: Admitted<TileOpenLink>,
    ) -> BoxFuture<'_, Result<TileOpenLinkAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let args = call.args();
            match args.thread {
                ThreadRef::Shared(thread) => holds_link(&tx.shared(&call.seat(tx, thread)?), args),
                ThreadRef::Own(_) => holds_link(&tx.athanor(&call.enter(tx)?), args),
            }
        }))
    }
}

impl TilesHandlers for Aqua {
    fn changes(
        &self,
        grant: Grant<TilesChanges>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Projected<Document>>>, Refusal>> {
        let (store, sanctum) = (self.engine.store(), &self.engine.sanctum);
        Box::pin(canvas::open((store, sanctum), grant, after))
    }
}

#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
mod tests {
    use std::sync::{Arc, mpsc};
    use std::time::Duration;

    use arca::Value;

    use aqua_core::{BrainEnd, Settlement, TurnEvent};
    use compendium::testkit::Shelf;
    use opus::testkit::Scripted;
    use prima::Catalog;
    use sanctum::testing::{AllowGate, NoQuota, Parts, athanor_of, people, person};
    use sanctum::{Caller, RawCall, Sanctum};

    use prima::ScopeSet;

    use super::*;
    use crate::ops::{MessageSendArgs, ThreadStopArgs};
    use crate::tables::{LAST_TURN, TurnRow};
    use crate::turns;

    /// A program that begins a new session, and calls it `session`.
    fn begins(session: &str) -> opus::BrainBegan {
        opus::BrainBegan {
            session: session.to_owned(),
            fresh: true,
            unheard: false,
            held: Vec::new(),
            uncertain: Vec::new(),
            signed_out: false,
            version: None,
        }
    }

    fn aqua() -> (Arc<Sanctum>, Arc<Aqua>) {
        aqua_of(Parts::default())
    }

    fn aqua_of(parts: Parts) -> (Arc<Sanctum>, Arc<Aqua>) {
        let parts = Parts {
            catalog: crate::ops::declare(Catalog::default()),
            ..parts
        };
        let domains = [
            compendium::DOMAIN,
            opus::DOMAIN,
            ::canvas::DOMAIN,
            crate::DOMAIN,
        ];
        let sanctum = AllowGate::default().sanctum(parts.with_domains(&domains));
        let sanctum = Arc::new(sanctum);
        let shelf = Arc::new(Shelf::default().compendium(sanctum.clone()));
        let opus = Arc::new(Scripted::default().opus(sanctum.clone(), shelf));
        let canvas = crate::testkit::canvas(&sanctum);
        let aqua = Aqua::new(sanctum.clone(), opus, canvas, Arc::new(NoQuota));
        (sanctum, Arc::new(aqua))
    }

    fn block_on<T>(work: impl Future<Output = T>) -> T {
        let runtime = tokio::runtime::Builder::new_current_thread().build();
        runtime.unwrap().block_on(work)
    }

    async fn admitted<O: prima::Operation>(
        sanctum: &Sanctum,
        caller: &Caller,
        args: &O::Args,
    ) -> Admitted<O>
    where
        O::Args: serde::Serialize,
    {
        let raw = RawCall::of(args).unwrap();
        sanctum.gate().admit::<O>(caller, raw).await.unwrap()
    }

    /// What clock a message was sent by is kept for its person's own Aqua, and
    /// not where others sit.
    #[test]
    fn a_clock_is_kept_in_ones_own_thread_alone() {
        let (sanctum, aqua) = aqua();
        let (me, seated) = (people().seated[0], people().thread);
        for (thread, aside, kept) in [
            (None, None, Some(480)),
            (Some(ThreadRef::Shared(seated)), None, None),
            (Some(ThreadRef::Shared(seated)), Some(true), Some(480)),
        ] {
            let args = MessageSendArgs {
                aside,
                attachments: None,
                pointing: None,
                body: "Hi".to_owned(),
                thread,
                zone: Some(480),
            };
            let zone = block_on(async {
                let call = admitted::<MessageSend>(&sanctum, &person(me), &args).await;
                let sent = aqua.send(call).await.unwrap();
                let MessageSendAnswer::Sent {
                    message, thread, ..
                } = sent;
                let read = sanctum.store().write(Lane::Normal, move |tx| {
                    let row = match thread {
                        ThreadRef::Own(_) => {
                            let grant = arca::testkit::athanor(tx, athanor_of(me));
                            messages::get(&tx.athanor(&grant), message)?
                        }
                        ThreadRef::Shared(thread) => {
                            let seat = arca::testkit::seated(tx, thread, me);
                            messages::get(&tx.shared(&seat), message)?
                        }
                    };
                    Ok::<_, Refusal>(row.unwrap().zone)
                });
                read.await.unwrap()
            });
            assert_eq!(zone, kept, "{thread:?} {aside:?}");
        }
    }

    /// The reply is written and all but committed. A stop that comes just
    /// then waits for the commit before it says that it waits.
    #[test]
    fn a_stop_that_comes_as_the_reply_is_being_committed_comes_after_it() {
        for commits in [true, false] {
            let (sanctum, aqua) = aqua();
            let me = people().seated[0];
            let caller = person(me);
            let args = MessageSendArgs {
                aside: None,
                attachments: None,
                pointing: None,
                body: "Hi".to_owned(),
                thread: None,
                zone: None,
            };
            let sent = block_on(async {
                thinks_with(&sanctum, &aqua, me, a_model()).await;
                let call = admitted::<MessageSend>(&sanctum, &caller, &args).await;
                aqua.send(call).await.unwrap()
            });
            let MessageSendAnswer::Sent { thread, .. } = sent;
            let ThreadRef::Own(thread) = thread else {
                panic!("it is their own")
            };
            let args = ThreadStopArgs { thread };
            let stop = block_on(admitted::<ThreadStop>(&sanctum, &caller, &args));

            let ((is_there, there), (go_on, goes_on)) = (mpsc::channel(), mpsc::channel::<()>());
            let engine = aqua.engine.clone();
            let lands = move |tx: &WriteTx<'_>| {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                let of = thread.to_string();
                let last: Option<TurnRow> = rows.one(LAST_TURN, [("thread", Value::Text(&of))])?;
                let turn = last.unwrap();
                let open = turns::open(&rows, turn.id)?.unwrap();
                let said = TurnEvent::BrainDone(BrainEnd::Said("Hello.".to_owned()));
                engine.turns(tx, &rows).land(turn, &open, vec![said])?;
                is_there.send(()).unwrap();
                goes_on.recv().unwrap();
                if commits {
                    Ok(())
                } else {
                    Err(Refusal::from(StoreError::Unavailable))
                }
            };
            let store = sanctum.store().clone();
            let landing =
                std::thread::spawn(move || block_on(store.write(Lane::Normal, lands)).is_ok());
            there.recv().unwrap();
            assert!(aqua.engine.hand.has(Doing::Committing(me, thread)));

            let (asks, asked) = mpsc::channel();
            let of = aqua.clone();
            let stopping = std::thread::spawn(move || {
                block_on(async {
                    let mut stop = of.stop(stop);
                    let first = std::future::poll_fn(|cx| {
                        std::task::Poll::Ready(stop.as_mut().poll(cx).is_pending())
                    });
                    asks.send(first.await).unwrap();
                    stop.await.unwrap()
                })
            });
            // It is not at the writer, which would keep it: it says so at
            // once, and that it waits.
            assert_eq!(asked.recv_timeout(Duration::from_secs(10)), Ok(true));
            assert!(!aqua.engine.hand.has(Doing::Stopping(me, thread)));
            go_on.send(()).unwrap();
            assert_eq!(landing.join().unwrap(), commits);
            let stopped = stopping.join().unwrap();
            // A reply that came to nothing is no answer.
            let idle = matches!(stopped, ThreadStopAnswer::Idle {});
            assert_eq!(idle, commits);
        }
    }

    /// A home that starts nobody: a test carries its turns itself.
    struct Nobody;

    impl prima::task::Tasks for Nobody {
        fn effect(&self, _: &'static str, _: BoxFuture<'static, ()>) {}

        fn computes(&self, _: &'static str, _: prima::task::Computing) {}

        fn run(&self, _: &'static str, _: prima::task::Work) {}
    }

    /// Holds a turn to its rows, as a home's fences do.
    struct Fenced;

    impl sanctum::ExecutionFences for Fenced {
        fn holds(
            &self,
            rows: &arca::AthanorRead<'_, '_>,
            execution: Execution,
        ) -> Result<bool, Refusal> {
            match execution {
                Execution::Turn { turn, fence } => crate::ports::Fences.holds(rows, turn, fence),
                Execution::Run { .. } => Ok(false),
            }
        }
    }

    /// What comes for a turn while somebody carries it starts nobody: its
    /// person's yes as whoever carried it to the card is leaving. So they
    /// let go of it and look once more, and take it up again if it has
    /// something to do by then.
    #[test]
    fn whoever_leaves_a_turn_looks_once_more_after_letting_go_of_it() {
        use aqua_core::{CallId, ToolCall};
        use prima::CardId;

        use crate::turns::Carrying;

        let parts = Parts {
            tasks: Arc::new(Nobody),
            fences: Arc::new(Fenced),
            ..Parts::default()
        };
        let (sanctum, aqua) = aqua_of(parts);
        let me = people().seated[0];
        let args = MessageSendArgs {
            aside: None,
            attachments: None,
            pointing: None,
            body: "Keep a note".to_owned(),
            thread: None,
            zone: None,
        };
        let (engine, store) = (aqua.engine.clone(), sanctum.store().clone());
        let card = CardId::mint(1, [5; 10]);
        let asked = || CallId("c1".to_owned());
        block_on(async {
            thinks_with(&sanctum, &aqua, me, a_model()).await;
            let call = admitted::<MessageSend>(&sanctum, &person(me), &args).await;
            let MessageSendAnswer::Sent { thread, .. } = aqua.send(call).await.unwrap();
            let ThreadRef::Own(thread) = thread else {
                panic!("it is their own")
            };
            // Its brain asks for a call, and its person is asked first.
            let of = engine.clone();
            let waits = store.write(Lane::Normal, move |tx| {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                let turns = of.turns(tx, &rows);
                let id = thread.to_string();
                let last: Option<TurnRow> = rows.one(LAST_TURN, [("thread", Value::Text(&id))])?;
                let turn = last.unwrap();
                let call = ToolCall {
                    id: asked(),
                    operation: "note.add".to_owned(),
                    args: r#"{"body":"Milk"}"#.to_owned(),
                    provider: None,
                };
                let open = turns::open(&rows, turn.id)?.unwrap();
                let calls = vec![
                    TurnEvent::BrainToolCall(call),
                    TurnEvent::BrainDone(BrainEnd::Asked),
                ];
                turns.land(turns.turn(turn.id)?, &open, calls)?;
                let open = turns::open(&rows, turn.id)?.unwrap();
                let raised = TurnEvent::CardRaised {
                    call: asked(),
                    card,
                    read: ScopeSet::new(),
                };
                turns.land(turns.turn(turn.id)?, &open, vec![raised])?;
                assert!(turns::open(&rows, turn.id)?.is_none());
                Ok::<_, Refusal>(Carrying::of(&turns.turn(turn.id)?))
            });
            let turn = waits.await.unwrap();
            let carrying = Doing::Carrying(turn.turn);
            // Whoever carried it there has it still as its person says yes.
            let carries = engine.hand.take(carrying);
            let of = engine.clone();
            let started = store.write(Lane::Normal, move |tx| {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                let next = of.turns(tx, &rows).card_settled(
                    card,
                    Settlement::Allowed,
                    Some(prima::Seq(1)),
                )?;
                Ok::<_, Refusal>(next.is_some())
            });
            assert!(!started.await.unwrap());
            drop(carries);
            assert!(!engine.hand.has(carrying));
            let token = prima::task::Token::default();
            let theirs = engine.left(&turn, &token).await;
            assert!(theirs.is_some());
            // And nobody's besides, for as long.
            assert!(engine.left(&turn, &token).await.is_none());
            drop(theirs);
            // One that has nothing to do is left as it is.
            let of = engine.clone();
            let stopped = store.write(Lane::Control, move |tx| {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                Ok::<_, Refusal>(of.turns(tx, &rows).stop(thread, None)?.is_some())
            });
            assert!(stopped.await.unwrap());
            assert!(engine.left(&turn, &token).await.is_none());
        });
    }

    fn a_program() -> crate::ops::crew::Brain {
        crate::ops::crew::Brain::Program(crate::ops::crew::Program {
            access: None,
            effort: None,
            model: None,
            name: "thinker".to_owned(),
        })
    }

    fn a_model() -> crate::ops::crew::Brain {
        crate::ops::crew::Brain::Model(crate::ops::crew::Model {
            reagent: "r:local.openai".to_owned(),
            model: "m-1".to_owned(),
        })
    }

    /// Whoever `me`'s Aqua is thinks with `brain` from here on.
    async fn thinks_with(
        sanctum: &Sanctum,
        aqua: &Aqua,
        me: prima::PersonId,
        brain: crate::ops::crew::Brain,
    ) {
        let name = crate::testkit::FIRST.to_owned();
        let looks = crate::ops::CrewInspectArgs { name: name.clone() };
        let looks = admitted::<CrewInspect>(sanctum, &person(me), &looks).await;
        let seen = CrewHandlers::inspect(aqua, looks).await;
        let seen = seen.map_or(0, |CrewInspectAnswer::Crew { crew }| crew.revision);
        let args = crate::ops::CrewSetArgs {
            avatar: None,
            brain: Some(brain),
            in_use: None,
            name,
            release: None,
            retired: None,
            seen,
            text: None,
            title: Some("First".to_owned()),
            tools: None,
        };
        let call = admitted::<CrewSet>(sanctum, &person(me), &args).await;
        let set = CrewHandlers::set(aqua, call).await;
        assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })));
    }

    /// A session that is new, or another than its turn had, was told nothing
    /// of what was said, whatever the one before it heard. That is written
    /// down with the session: a turn that is stopped, or a home that closes,
    /// before anything was posted to it leaves the turn that goes on, and
    /// the next, to tell it all of it.
    #[test]
    fn a_session_that_is_new_is_owed_all_that_was_said_until_it_is_posted_it() {
        let parts = Parts {
            tasks: Arc::new(Nobody),
            fences: Arc::new(Fenced),
            ..Parts::default()
        };
        let (sanctum, aqua) = aqua_of(parts);
        let me = people().seated[0];
        let (engine, store) = (aqua.engine.clone(), sanctum.store().clone());
        let says = async |body: &str| {
            let args = MessageSendArgs {
                aside: None,
                attachments: None,
                pointing: None,
                body: body.to_owned(),
                thread: None,
                zone: None,
            };
            let call = admitted::<MessageSend>(&sanctum, &person(me), &args).await;
            let MessageSendAnswer::Sent { thread, .. } = aqua.send(call).await.unwrap();
            let ThreadRef::Own(thread) = thread else {
                panic!("it is their own")
            };
            thread
        };
        // What `$does` leaves the session of the thread's last turn owed: the
        // first of what the turn began with that it was not told, or none
        // once it was told all of it.
        macro_rules! owed {
            ($thread:expr, $does:expr) => {{
                let (of, thread) = (engine.clone(), $thread);
                let owed = store.write(Lane::Normal, move |tx| {
                    let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                    let turns = of.turns(tx, &rows);
                    let id = thread.to_string();
                    let last: Option<TurnRow> =
                        rows.one(LAST_TURN, [("thread", Value::Text(&id))])?;
                    let turn = last.unwrap().id;
                    let open = turns::open(&rows, turn)?.unwrap();
                    let does: fn(&turns::Turns<'_, '_, '_>, &turns::Open) -> Result<(), Refusal> =
                        $does;
                    does(&turns, &open)?;
                    Ok::<_, Refusal>(turns::open(&rows, turn)?.map(|open| open.unheard))
                });
                owed.await.unwrap()
            }};
        }
        block_on(async {
            thinks_with(&sanctum, &aqua, me, a_program()).await;
            // Her first question is posted to a new session, which answers.
            let thread = says("One.").await;
            let answered = owed!(thread, |turns, open| {
                turns.note_session(open, &begins("s1"), Vec::new(), &ScopeSet::new())?;
                turns.note_post(open, &open.idem)?;
                turns.note_heard(open)?;
                let said = TurnEvent::BrainDone(BrainEnd::Said("One.".to_owned()));
                turns
                    .land(turns.turn(open.turn)?, open, vec![said])
                    .map(drop)
            });
            assert_eq!(answered, None);
            // The turn that answers her next goes on with that session, which
            // heard all that was said before.
            says("Two.").await;
            assert_eq!(owed!(thread, |_, _| Ok(())), Some(Some(2)));
            // The session is gone, and one is begun in its place under the
            // same name. Nothing is posted to it before the home closes.
            let begun = owed!(thread, |turns, open| {
                turns.note_session(open, &begins("s1"), Vec::new(), &ScopeSet::new())
            });
            assert_eq!(begun, Some(Some(0)));
            // Nor before she stops the turn: the next owes it all the same.
            let of = engine.clone();
            let stopped = store.write(Lane::Control, move |tx| {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                Ok::<_, Refusal>(of.turns(tx, &rows).stop(thread, None)?.is_some())
            });
            assert!(stopped.await.unwrap());
            says("Three.").await;
            assert_eq!(owed!(thread, |_, _| Ok(())), Some(Some(0)));
            // A post it did not take told it nothing, and one it took all.
            assert_eq!(
                owed!(thread, |turns, open| turns.note_post(open, &open.idem)),
                Some(Some(0))
            );
            assert_eq!(
                owed!(thread, |turns, open| turns.note_heard(open)),
                Some(None)
            );
            // One that is begun in its place is owed all of it again.
            let other = owed!(thread, |turns, open| {
                turns.note_session(open, &begins("s2"), Vec::new(), &ScopeSet::new())
            });
            assert_eq!(other, Some(Some(0)));
        });
    }

    /// Only a program keeps a session. A turn a model thinks for has none
    /// and writes nothing of one, so the program that thinks again after it
    /// begins a session anew, which is told all that was said: what its
    /// person said to the model, and what the model answered.
    #[test]
    fn a_program_that_thinks_again_after_a_model_is_told_all_that_was_said_meanwhile() {
        use aqua_core::Sight;

        use crate::brain::{Next, Past, telling};

        let parts = Parts {
            tasks: Arc::new(Nobody),
            fences: Arc::new(Fenced),
            ..Parts::default()
        };
        let (sanctum, aqua) = aqua_of(parts);
        let me = people().seated[0];
        let (engine, store) = (aqua.engine.clone(), sanctum.store().clone());
        let says = async |body: &str| {
            let args = MessageSendArgs {
                aside: None,
                attachments: None,
                pointing: None,
                body: body.to_owned(),
                thread: None,
                zone: None,
            };
            let call = admitted::<MessageSend>(&sanctum, &person(me), &args).await;
            let MessageSendAnswer::Sent { thread, .. } = aqua.send(call).await.unwrap();
            let ThreadRef::Own(thread) = thread else {
                panic!("it is their own")
            };
            thread
        };
        // The session of the thread's last turn, the first of what the turn
        // began with that it was not told, and what a program is told
        // before its question, as one that goes on with a session and as
        // one that is new. `$does` is done with the turn first.
        macro_rules! begun {
            ($thread:expr, $does:expr) => {{
                let (of, thread) = (engine.clone(), $thread);
                let begun = store.write(Lane::Normal, move |tx| {
                    let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                    let turns = of.turns(tx, &rows);
                    let id = thread.to_string();
                    let last: Option<TurnRow> =
                        rows.one(LAST_TURN, [("thread", Value::Text(&id))])?;
                    let open = turns::open(&rows, last.unwrap().id)?.unwrap();
                    let turns::Work::Brain(request) = &open.work else {
                        panic!("its brain is asked")
                    };
                    let told = telling(request, open.unheard, &open.missed);
                    assert!(matches!(told.next, Next::Question(_)));
                    let texts = |blocks: Vec<opus::BrainBlock>| -> Vec<String> {
                        let texts = blocks.into_iter().map(|block| match block {
                            opus::BrainBlock::Text(text) => text,
                            opus::BrainBlock::File { .. } => panic!("it is told words"),
                        });
                        texts.collect()
                    };
                    let before = |past| texts(told.context(past, 0, Sight::Older).0);
                    let before = (before(Past::Unheard), before(Past::Whole));
                    let does: fn(&turns::Turns<'_, '_, '_>, &turns::Open) -> Result<(), Refusal> =
                        $does;
                    does(&turns, &open)?;
                    Ok::<_, Refusal>((open.session.clone(), open.unheard, before))
                });
                begun.await.unwrap()
            }};
        }
        block_on(async {
            thinks_with(&sanctum, &aqua, me, a_program()).await;
            let thread = says("One.").await;
            let (session, ..) = begun!(thread, |turns, open| {
                turns.note_session(open, &begins("s1"), Vec::new(), &ScopeSet::new())?;
                turns.note_post(open, &open.idem)?;
                turns.note_heard(open)?;
                let said = TurnEvent::BrainDone(BrainEnd::Said("One.".to_owned()));
                turns
                    .land(turns.turn(open.turn)?, open, vec![said])
                    .map(drop)
            });
            assert_eq!(session, None);

            // A model thinks for the next, which has nothing of the session.
            thinks_with(&sanctum, &aqua, me, a_model()).await;
            says("Ada lives in Paris").await;
            let (session, ..) = begun!(thread, |turns, open| {
                let said = TurnEvent::BrainDone(BrainEnd::Said("In Paris, then.".to_owned()));
                turns
                    .land(turns.turn(open.turn)?, open, vec![said])
                    .map(drop)
            });
            assert_eq!(session, None);

            // The program thinks again: on no session it had, so on a new
            // one, and whether new or not it is owed all of it.
            thinks_with(&sanctum, &aqua, me, a_program()).await;
            says("Where does Ada live?").await;
            let (session, unheard, (goes_on, new)) = begun!(thread, |_, _| Ok(()));
            assert_eq!((session, unheard), (None, Some(0)));
            let [goes_on, new] = [goes_on, new].map(|told| -> Vec<_> {
                let said = told.iter().map(|it| it.split("\n\nSent on ").next());
                said.map(|it| it.unwrap().to_owned()).collect()
            });
            let all = [
                "Your person said:\nOne.",
                "You said:\nOne.",
                "Your person said:\nAda lives in Paris",
                "You said:\nIn Paris, then.",
            ];
            assert_eq!(new, all);
            assert_eq!(goes_on, all);
        });
    }
}
