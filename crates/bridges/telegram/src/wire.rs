// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the Bot API answers, read as far as this bridge uses it.

use prima::chat::{BridgeError, BridgeResponse, Button, Inbound, Platform, Press, Said};
use prima::json::{self, Value, object};

/// The most one message of Telegram's holds, counted as it counts: in the
/// units of UTF-16.
pub(crate) const MAX_MESSAGE_UNITS: usize = Platform::Telegram.card_room();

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
        // It says neither that it did this nor that it did not.
        (200, None) | (201..=299, _) => Err(BridgeError::Malformed),
        _ => Err(BridgeError::Refused),
    }
}

/// One thing that happened.
pub(crate) struct Update {
    pub(crate) id: u64,
    /// What a person wrote to the bot alone, or a button of a card they
    /// pressed there. None for anything else: what a group says, what
    /// another bot does, a picture.
    pub(crate) message: Option<Inbound>,
    /// Which press Telegram is to be told was seen.
    pub(crate) press: Option<String>,
}

/// Each update of a batch, in order.
pub(crate) fn updates(batch: &Value) -> Result<Vec<Update>, BridgeError> {
    let read = |update: &Value| {
        let press = update.get("callback_query");
        let message = update.get("message").and_then(message);
        Some(Update {
            id: update.get("update_id")?.as_integer()?,
            message: message.or_else(|| press.and_then(pressed)),
            press: press.and_then(|it| Some(it.get("id")?.as_text()?.to_owned())),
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

/// The same where Telegram is told it: a number, as it wrote it.
pub(crate) fn chat(id: &str) -> Result<Value, BridgeError> {
    match json::read(id.as_bytes()) {
        Ok(Value::Integer(id)) => Ok(Value::Integer(id)),
        _ => Err(BridgeError::Refused),
    }
}

/// The chat a person has with the bot alone, and that person, of what is in
/// `chat` and `from`.
fn direct(chat: &Value, from: &Value) -> Option<(String, String)> {
    let alone = chat.get("type")?.as_text()? == "private";
    let person = from.get("is_bot").and_then(Value::as_bool) != Some(true);
    (alone && person).then_some((id(chat)?, id(from)?))
}

fn message(message: &Value) -> Option<Inbound> {
    let (chat, user) = direct(message.get("chat")?, message.get("from")?)?;
    Some(Inbound {
        chat,
        user,
        message: message.get("message_id")?.as_integer()?.to_string(),
        said: Said::Text(message.get("text")?.as_text()?.to_owned()),
    })
}

/// A press of a button of a card. One of a button that is none of those is
/// nobody's answer to anything.
fn pressed(query: &Value) -> Option<Inbound> {
    let (chat, user) = direct(query.get("message")?.get("chat")?, query.get("from")?)?;
    let press = Press::parse(query.get("data")?.as_text()?)?;
    Some(Inbound {
        chat,
        user,
        message: format!("press {}", query.get("id")?.as_text()?),
        said: Said::Pressed(press),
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

/// `asked` with `value` as its `name`, where there is one.
pub(crate) fn with(asked: Value, name: &str, value: Option<Value>) -> Value {
    match (asked, value) {
        (Value::Object(mut members), Some(value)) => {
            members.insert(name.to_owned(), value);
            Value::Object(members)
        }
        (asked, _) => asked,
    }
}

/// Buttons side by side below a message.
pub(crate) fn keyboard(buttons: &[Button]) -> Option<Value> {
    let button = |it: &Button| {
        object([
            ("text", it.label.into()),
            ("callback_data", (&*it.press.to_string()).into()),
        ])
    };
    let row: Vec<_> = buttons.iter().map(button).collect();
    let rows = Value::List(vec![Value::List(row)]);
    (!buttons.is_empty()).then(|| object([("inline_keyboard", rows)]))
}
