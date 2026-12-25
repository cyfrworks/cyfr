// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the Bot API answers, read as far as this bridge uses it.

use prima::chat::{BridgeError, BridgeResponse, Inbound};
use prima::json::{self, Value};

/// The most one message of Telegram's holds, counted as it counts: in the
/// units of UTF-16.
const MAX_MESSAGE_UNITS: usize = 4_096;

/// The result of a call, or why there is none. Nothing a failure says is
/// kept: it may repeat what was asked.
pub(crate) fn result(response: &BridgeResponse) -> Result<Value, BridgeError> {
    let answer = json::read(&response.body).ok();
    let member = |name| answer.as_ref().and_then(|answer| answer.get(name));
    match (response.status, member("ok").and_then(Value::as_bool)) {
        (200, Some(true)) => member("result").cloned().ok_or(BridgeError::Malformed),
        // A token it does not know, and one that is none.
        (401 | 404, _) => Err(BridgeError::Unauthorized),
        // Another reader of the same queue, too many requests, or trouble of
        // its own.
        (409 | 429 | 500.., _) => Err(BridgeError::Unavailable),
        // It will not do this, however often it is asked.
        _ => Err(BridgeError::Malformed),
    }
}

/// One thing that happened.
pub(crate) struct Update {
    pub(crate) id: u64,
    /// A person's own text to the bot. None for anything else: what a group
    /// says, what another bot does, a picture.
    pub(crate) message: Option<Inbound>,
}

/// Each update of a batch, in order.
pub(crate) fn updates(batch: &Value) -> Result<Vec<Update>, BridgeError> {
    let read = |update: &Value| {
        Some(Update {
            id: update.get("update_id")?.as_integer()?,
            message: update.get("message").and_then(message),
        })
    };
    let batch = batch.as_list().ok_or(BridgeError::Malformed)?;
    let updates: Option<Vec<_>> = batch.iter().map(read).collect();
    updates.ok_or(BridgeError::Malformed)
}

/// An id as Telegram writes it.
fn id(of: &Value) -> Option<String> {
    match of.get("id")? {
        Value::Integer(id) => Some(id.as_str().to_owned()),
        _ => None,
    }
}

fn message(message: &Value) -> Option<Inbound> {
    let (chat, from) = (message.get("chat")?, message.get("from")?);
    let direct = chat.get("type")?.as_text()? == "private";
    let person = from.get("is_bot").and_then(Value::as_bool) != Some(true);
    (direct && person).then_some(())?;
    Some(Inbound {
        chat: id(chat)?,
        user: id(from)?,
        message: message.get("message_id")?.as_integer()?.to_string(),
        body: message.get("text")?.as_text()?.to_owned(),
    })
}

/// The id of a message that was sent.
pub(crate) fn sent(message: &Value) -> Result<String, BridgeError> {
    let id = message.get("message_id").and_then(Value::as_integer);
    id.map(|id| id.to_string()).ok_or(BridgeError::Malformed)
}

/// A place in the queue, as it was kept.
pub(crate) fn offset(kept: &str) -> Result<u64, BridgeError> {
    kept.parse().map_err(|_| BridgeError::Malformed)
}

/// `asked` of what comes from `offset` on, if any place is known.
pub(crate) fn after(asked: Value, offset: Option<u64>) -> Value {
    match (asked, offset) {
        (Value::Object(mut members), Some(offset)) => {
            members.insert("offset".to_owned(), offset.into());
            Value::Object(members)
        }
        (asked, _) => asked,
    }
}

/// `body` in pieces Telegram takes, each cut after a line where one ends in
/// it, or after a word.
pub(crate) fn messages(body: &str) -> Vec<&str> {
    let (mut pieces, mut rest) = (Vec::new(), body);
    while !rest.is_empty() {
        let (mut units, mut end) = (0, rest.len());
        let (mut line, mut word) = (None, None);
        for (at, c) in rest.char_indices() {
            units += c.len_utf16();
            if units > MAX_MESSAGE_UNITS {
                end = line.or(word).unwrap_or(at);
                break;
            }
            let after = at + c.len_utf8();
            match c {
                '\n' => line = Some(after),
                ' ' => word = Some(after),
                _ => {}
            }
        }
        let (piece, left) = rest.split_at(end);
        pieces.push(piece);
        rest = left;
    }
    pieces
}
