// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The messages of every thread, a person's own or a shared one, and what
//! is attached to them.

use aqua_core::{MESSAGE_POSTED, MessagePosted, NewMessage};
use arca::{
    AthanorTx, BlobRef, Charge, HolderId, OutboxRecord, RecordKind, ScopedRead, ScopedTx,
    StagedBlob, Value, WallTime, WriteTx,
};
use prima::{
    Class, MessageId, PersonId, Reason, Refusal, Revision, ScopeSet, Seq, SharedThreadId,
    ThreadRef, TurnId,
};
use sanctum::{Admitted, CallKey};

use crate::ops::MessageSend;
use crate::ops::thread::Unanswered;
use crate::tables::{
    ADD_ATTACHMENT, ADD_MESSAGE, ATTACHMENT, ATTACHMENTS, AttachmentRow, Author, EVENTS,
    LAST_MESSAGES, LISTED, MESSAGE, MessageRow, SENT, Via, Who, integer, json, maybe,
};
use crate::threads::{self, NO_THREAD, Threads};

/// A message was committed, in the scope the record is of.
pub const POSTED: RecordKind = RecordKind::new(MESSAGE_POSTED);

/// A chat has no canvas, so whoever speaks through one points at nothing.
const CHAT_POINTS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("chat_points_at_nothing"),
    "A connected chat has no canvas to point at. Say it in words.",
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
    /// Whoever makes this call, by the chat they make it in, if it is one.
    Caller(
        &'a Admitted<MessageSend>,
        Option<SharedThreadId>,
        Option<Via>,
    ),
    /// Their Aqua, in a turn that `via` began, or they themselves, and
    /// that drew on these.
    Aqua {
        person: PersonId,
        turn: TurnId,
        via: Option<Via>,
        /// Who of the crew says it, where that is their person's alone to read.
        by: Option<&'a Who>,
        /// Why no turn could begin, where that is what is said.
        unbegun: Option<Unanswered>,
        read: &'a ScopeSet,
        key: Option<&'a str>,
    },
    /// The home, to this person's Aqua: by a schedule or a webhook that
    /// fired, of a tile that was pressed, or of a build that ended.
    Home {
        person: PersonId,
        via: Option<Via>,
        surface: &'static str,
        /// What it was fired by, once however often that is heard.
        key: &'a str,
        /// What it says was written from: the tile that was pressed, or
        /// the turn that ordered the build.
        read: &'a ScopeSet,
        /// How far the clock is from UTC that a schedule goes by, in minutes,
        /// where one said this.
        zone: Option<i64>,
        /// When what says it did, where it is heard of only later.
        fired: Option<WallTime>,
        /// The place among the home's records of what asked for this, where
        /// that was before it is said.
        asked: Option<Seq>,
    },
}

/// Fails where `call` points at something and came in through a chat.
pub(crate) fn may_point(call: &Admitted<MessageSend>) -> Result<(), Refusal> {
    match (&call.args().pointing, call.standing()) {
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
        By::Caller(call, ..) => (Author::Person, call.person(), &nothing),
        By::Aqua { person, read, .. } => (Author::Aqua, *person, *read),
        By::Home { person, read, .. } => (Author::Home, *person, *read),
    };
    let (key, via, surface, turn, who, beside) = match by {
        By::Caller(call, beside, via) => {
            let surface = if via.is_some() { "chat" } else { "session" };
            let key = call.key().map(CallKey::key);
            (key, *via, surface, None, None, *beside)
        }
        By::Aqua {
            turn, via, by, key, ..
        } => (*key, *via, "turn", Some(*turn), *by, None),
        By::Home {
            via, surface, key, ..
        } => (Some(*key), *via, *surface, None, None, None),
    };
    let pointing = match by {
        By::Caller(call, ..) => call.args().pointing.as_ref().map(json).transpose()?,
        By::Aqua { .. } | By::Home { .. } => None,
    };
    let unbegun = match by {
        By::Aqua { unbegun, .. } => unbegun.as_ref().map(json).transpose()?,
        By::Caller(..) | By::Home { .. } => None,
    };
    // A person's clock is known of the page they are at, and of nothing that
    // speaks for them. It concerns their own Aqua, and nobody they sit with.
    let zone = match (by, thread) {
        (By::Caller(call, _, None), ThreadRef::Own(_)) => call.args().zone,
        (By::Home { zone, .. }, _) => *zone,
        (By::Caller(..), _) | (By::Aqua { .. }, _) => None,
    };
    let said_at = match by {
        By::Home {
            fired: Some(fired), ..
        } => *fired,
        By::Caller(..) | By::Aqua { .. } | By::Home { .. } => at,
    };
    let (thread_id, message_id) = (thread.to_string(), id.to_string());
    let (person, sources) = (person.to_string(), json(sources)?);
    let standing = via.map(|(id, _)| id.to_string());
    let standing_rev = via.and_then(|(_, by)| by);
    let standing_rev = standing_rev.map_or(Value::Null, |by| integer(by.0));
    let (turn, beside) = (
        turn.map(|id| id.to_string()),
        beside.map(|id| id.to_string()),
    );
    let posted = rows.emit(OutboxRecord {
        kind: POSTED,
        source_id: message_id.clone(),
        source_revision: Revision(1),
        payload: serde_json::json!(MessagePosted {
            thread,
            message: id
        }),
    })?;
    let record = match by {
        By::Home { asked, .. } => asked.unwrap_or(posted),
        By::Caller(..) | By::Aqua { .. } => posted,
    };
    let row = [
        ("thread_id", Value::Text(&thread_id)),
        ("seq", integer(threads::next(rows, thread)?.0)),
        ("message_id", Value::Text(&message_id)),
        ("person_id", Value::Text(&person)),
        ("standing_id", maybe(standing.as_deref())),
        ("standing_rev", standing_rev),
        ("author", Value::Text(author.name())),
        ("member", maybe(who.map(|who| who.name.as_str()))),
        ("called", maybe(who.map(|who| who.title.as_str()))),
        (
            "as_aqua",
            integer(who.is_some_and(|who| who.as_aqua).into()),
        ),
        ("unbegun", maybe(unbegun.as_deref())),
        ("body", Value::Text(&message.body)),
        ("turn_id", maybe(turn.as_deref())),
        ("source_scopes", Value::Text(&sources)),
        ("surface", Value::Text(surface)),
        ("beside", maybe(beside.as_deref())),
        ("pointing", maybe(pointing.as_deref())),
        ("zone", zone.map_or(Value::Null, Value::Integer)),
        ("idem", maybe(key)),
        ("at", integer(said_at.0)),
        ("record", integer(record.0)),
    ];
    rows.run(ADD_MESSAGE, row)?;
    rows.signal(EVENTS);
    // One's own words in one's own thread are news to nobody.
    if author != Author::Person || matches!(thread, ThreadRef::Shared(_)) {
        rows.signal(LISTED.within(rows.scope()));
    }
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
    tx: &WriteTx<'_>,
    (rows, thread): (&impl ScopedTx, ThreadRef),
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
    let by = By::Caller(op, beside, op.via(tx)?.map(|(id, by)| (id, Some(by))));
    let id = add(rows, thread, &by, message)?;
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
        tx: &WriteTx<'_>,
        rows: &AthanorTx<'_, '_>,
        op: &Admitted<MessageSend>,
        message: NewMessage,
    ) -> Result<MessageId, Refusal> {
        let thread = match op.args().thread {
            None => Threads::daily(rows, rows.now())?,
            Some(ThreadRef::Own(thread)) => Threads::get(rows, thread)?.id,
            Some(ThreadRef::Shared(_)) => return Err(NO_THREAD),
        };
        let (id, _) = say(tx, (rows, ThreadRef::Own(thread)), op, None, &message)?;
        Ok(id)
    }
}
