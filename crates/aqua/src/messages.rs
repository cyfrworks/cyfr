// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The messages of every thread, a person's own or a shared one, and what
//! is attached to them.

use aqua_core::{MESSAGE_POSTED, MessagePosted, NewMessage};
use arca::{
    AthanorTx, BlobRef, Charge, HolderId, OutboxRecord, RecordKind, ScopedRead, ScopedTx,
    StagedBlob, Value,
};
use prima::{
    Actor, Class, MessageId, PersonId, Reason, Refusal, Revision, ScopeSet, SharedThreadId,
    StandingId, ThreadRef, TurnId,
};
use sanctum::{Admitted, CallKey};

use crate::ops::MessageSend;
use crate::tables::{
    ADD_ATTACHMENT, ADD_MESSAGE, ATTACHMENT, ATTACHMENTS, AttachmentRow, Author, EVENTS,
    LAST_MESSAGES, MESSAGE, MessageRow, SENT, integer, json, maybe,
};
use crate::threads::{self, NO_THREAD, Threads};

/// A message was committed, in the scope the record is of.
pub const POSTED: RecordKind = RecordKind::new(MESSAGE_POSTED);

/// A chat has no canvas, so whoever speaks through one points at nothing.
const CHAT_POINTS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("chat_points_at_nothing"),
    "A chat has no canvas to point at. Say it in words.",
);

const EMPTY: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("message_empty"),
    "Write a message or attach a file.",
);
const EMPTY_CHAT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("message_empty"),
    "Write something to send in this chat.",
);

/// What whoever asks for an attached file is told of one that is not there,
/// whichever of its thread, its message and its place is wrong.
pub(crate) const NO_ATTACHMENT: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("attachment_not_found"),
    "There is no such attached file.",
);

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

/// The message `id`, if these rows hold it.
pub(crate) fn get(rows: &impl ScopedRead, id: MessageId) -> Result<Option<MessageRow>, Refusal> {
    let id = id.to_string();
    Ok(rows.one(MESSAGE, [("message", Value::Text(&id))])?)
}

pub(crate) fn attached(
    rows: &impl ScopedRead,
    message: MessageId,
) -> Result<Vec<AttachmentRow>, Refusal> {
    let id = message.to_string();
    Ok(rows.many(ATTACHMENTS, [("message", Value::Text(&id))])?)
}

/// The file attached at `index` to `message`, which is in `thread` itself, and
/// where its bytes are.
pub(crate) fn attachment(
    rows: &impl ScopedRead,
    thread: ThreadRef,
    message: MessageId,
    index: u64,
) -> Result<(AttachmentRow, BlobRef), Refusal> {
    let (thread, message) = (thread.to_string(), message.to_string());
    let of = [
        ("thread", Value::Text(&thread)),
        ("message", Value::Text(&message)),
        ("place", integer(index)),
    ];
    let file: AttachmentRow = rows.one(ATTACHMENT, of)?.ok_or(NO_ATTACHMENT)?;
    let blob = BlobRef {
        scope: rows.scope(),
        digest: file.digest,
        size: file.size,
    };
    Ok((file, blob))
}

/// Something to attach, staged before the transaction that says it.
pub struct Attaching {
    pub name: String,
    pub media_type: String,
    pub staged: StagedBlob,
    pub charge: Charge,
}

/// Who says a message, and from what.
pub(crate) enum By<'a> {
    /// Whoever makes this call, and what they attach.
    Caller(&'a Admitted<MessageSend>, Option<SharedThreadId>),
    /// Their Aqua, in a turn that `standing` began, or they themselves, and
    /// that drew on these.
    Aqua {
        person: PersonId,
        turn: TurnId,
        standing: Option<StandingId>,
        member: Option<&'a str>,
        read: &'a ScopeSet,
        key: Option<&'a str>,
    },
    /// The home, to this person's Aqua: by a schedule or a webhook that
    /// fired, of a card that was pressed, or of a build that ended.
    Home {
        person: PersonId,
        standing: Option<StandingId>,
        surface: &'static str,
        /// What it was fired by, once however often that is heard.
        key: &'a str,
        /// What it says was written from: the card that was pressed, or
        /// the turn that ordered the build.
        read: &'a ScopeSet,
    },
}

/// What acts for its person in `call`, when they are not there.
fn standing(call: &Admitted<MessageSend>) -> Option<StandingId> {
    match call.actor() {
        Actor::Standing { id, .. } => Some(id),
        Actor::Person(_) | Actor::Run { .. } | Actor::Turn { .. } | Actor::Home => None,
    }
}

pub(crate) fn has_content(call: &Admitted<MessageSend>) -> Result<(), Refusal> {
    let args = call.args();
    if args.body.trim().is_empty() && args.attachments.as_ref().is_none_or(Vec::is_empty) {
        return Err(if standing(call).is_some() {
            EMPTY_CHAT
        } else {
            EMPTY
        });
    }
    Ok(())
}

/// Fails where `call` points at something and came in through a chat.
pub(crate) fn may_point(call: &Admitted<MessageSend>) -> Result<(), Refusal> {
    match (&call.args().pointing, standing(call)) {
        (Some(_), Some(_)) => Err(CHAT_POINTS),
        _ => Ok(()),
    }
}

pub(crate) fn add(
    rows: &impl ScopedTx,
    thread: ThreadRef,
    by: &By<'_>,
    message: &NewMessage,
) -> Result<MessageId, Refusal> {
    let at = rows.now();
    let id = MessageId::mint(at.0, threads::random()?);
    let nothing = ScopeSet::new();
    let (author, person, sources) = match by {
        By::Caller(call, _) => (Author::Person, call.person(), &nothing),
        By::Aqua { person, read, .. } => (Author::Aqua, *person, *read),
        By::Home { person, read, .. } => (Author::Home, *person, *read),
    };
    let (key, standing, surface, turn, member, beside) = match by {
        By::Caller(call, beside) => {
            let standing = standing(call);
            let surface = if standing.is_some() {
                "chat"
            } else {
                "session"
            };
            let key = call.key().map(CallKey::key);
            (key, standing, surface, None, None, *beside)
        }
        By::Aqua {
            turn,
            standing,
            member,
            key,
            ..
        } => (*key, *standing, "turn", Some(*turn), *member, None),
        By::Home {
            standing,
            surface,
            key,
            ..
        } => (Some(*key), *standing, *surface, None, None, None),
    };
    let pointing = match by {
        By::Caller(call, _) => call.args().pointing.as_ref().map(json).transpose()?,
        By::Aqua { .. } | By::Home { .. } => None,
    };
    let (thread_id, message_id) = (thread.to_string(), id.to_string());
    let (person, sources) = (person.to_string(), json(sources)?);
    let standing = standing.map(|id| id.to_string());
    let (turn, beside) = (
        turn.map(|id| id.to_string()),
        beside.map(|id| id.to_string()),
    );
    let row = [
        ("thread_id", Value::Text(&thread_id)),
        ("seq", integer(threads::next(rows, thread)?.0)),
        ("message_id", Value::Text(&message_id)),
        ("person_id", Value::Text(&person)),
        ("standing_id", maybe(standing.as_deref())),
        ("author", Value::Text(author.name())),
        ("member", maybe(member)),
        ("body", Value::Text(&message.body)),
        ("turn_id", maybe(turn.as_deref())),
        ("source_scopes", Value::Text(&sources)),
        ("surface", Value::Text(surface)),
        ("beside", maybe(beside.as_deref())),
        ("pointing", maybe(pointing.as_deref())),
        ("idem", maybe(key)),
        ("at", integer(at.0)),
    ];
    rows.run(ADD_MESSAGE, row)?;
    rows.emit(OutboxRecord {
        kind: POSTED,
        source_id: message_id,
        source_revision: Revision(1),
        payload: serde_json::json!(MessagePosted {
            thread,
            message: id
        }),
    })?;
    rows.signal(EVENTS);
    Ok(id)
}

/// Keeps `files` with the message `id`, each at its place.
pub(crate) fn attach(
    rows: &impl ScopedTx,
    id: MessageId,
    files: Vec<Attaching>,
) -> Result<(), Refusal> {
    let message = id.to_string();
    for (place, file) in (0..).zip(files) {
        let blob = file.staged.blob();
        let held_by = HolderId(format!("aqua.attachment:{message}:{place}"));
        let digest = blob.digest.to_string();
        let row = [
            ("message_id", Value::Text(&message)),
            ("place", integer(place)),
            ("name", Value::Text(&file.name)),
            ("media_type", Value::Text(&file.media_type)),
            ("size", integer(blob.size)),
            ("digest", Value::Text(&digest)),
            ("holder", Value::Text(&held_by.0)),
        ];
        rows.run(ADD_ATTACHMENT, row)?;
        rows.publish_blob(file.staged, held_by, file.charge)?;
    }
    Ok(())
}

/// What `person` said under `key`, if it was said in this scope.
pub(crate) fn sent(
    rows: &impl ScopedRead,
    person: PersonId,
    key: &str,
) -> Result<Option<MessageRow>, Refusal> {
    let person = person.to_string();
    let of = [("person", Value::Text(&person)), ("idem", Value::Text(key))];
    Ok(rows.one(SENT, of)?)
}

/// Says in `thread` what the call says, once however often it is made, and
/// whether this was the first time.
pub(crate) fn say(
    rows: &impl ScopedTx,
    thread: ThreadRef,
    op: &Admitted<MessageSend>,
    beside: Option<SharedThreadId>,
    message: &NewMessage,
) -> Result<(MessageId, bool), Refusal> {
    may_point(op)?;
    if let Some(key) = op.key()
        && let Some(said) = sent(rows, key.person(), key.key())?
    {
        return Ok((said.id, false));
    }
    let id = add(rows, thread, &By::Caller(op, beside), message)?;
    Ok((id, true))
}

/// What the home or a turn says in `thread` under a key, once however often
/// it is said, and whether this was the first time.
pub(crate) fn note(
    rows: &AthanorTx<'_, '_>,
    thread: ThreadRef,
    by: &By<'_>,
    body: &str,
) -> Result<(MessageId, bool), Refusal> {
    let keyed = match by {
        By::Home { person, key, .. }
        | By::Aqua {
            person,
            key: Some(key),
            ..
        } => Some((*person, *key)),
        By::Caller(..) | By::Aqua { key: None, .. } => None,
    };
    if let Some((person, key)) = keyed
        && let Some(said) = sent(rows, person, key)?
    {
        return Ok((said.id, false));
    }
    let message = NewMessage {
        body: body.to_owned(),
    };
    Ok((add(rows, thread, by, &message)?, true))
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
            None => Threads::daily(tx)?,
            Some(ThreadRef::Own(thread)) => Threads::get(tx, thread)?.id,
            Some(ThreadRef::Shared(_)) => return Err(NO_THREAD),
        };
        let (id, _) = say(tx, ThreadRef::Own(thread), op, None, &message)?;
        Ok(id)
    }
}
