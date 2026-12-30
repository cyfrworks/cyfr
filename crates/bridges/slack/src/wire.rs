// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Slack says, read as far as this bridge uses it, and what it is told.

use prima::chat::{BridgeError, BridgeResponse, Button, Inbound, Outbound, Platform, Press, Said};
use prima::json::{self, Value, object};

/// The most one message holds before Slack may split it by itself, and the
/// most the text of one block does.
pub(crate) const MAX_MESSAGE_CHARS: usize = 4_000;
pub(crate) const MAX_BLOCK_CHARS: usize = Platform::Slack.card_room();

/// What a call answered, or why it was not done. Nothing a failure says is
/// kept: it may repeat what was asked.
pub(crate) fn result(response: &BridgeResponse) -> Result<Value, BridgeError> {
    if response.status == 429 || response.status >= 500 {
        return Err(BridgeError::Unavailable);
    }
    // It says neither that it did this nor that it did not.
    if (201..=299).contains(&response.status) {
        return Err(BridgeError::Malformed);
    }
    let answer = json::read(&response.body).unwrap_or(Value::Null);
    let is_done = answer.get("ok").and_then(Value::as_bool);
    if is_done == Some(true) {
        return Ok(answer);
    }
    // Slack answers a failure with 200 too, and says which by a word.
    Err(match answer.get("error").and_then(Value::as_text) {
        Some(
            "invalid_auth"
            | "not_authed"
            | "account_inactive"
            | "token_revoked"
            | "token_expired"
            | "no_permission"
            | "missing_scope"
            | "not_allowed_token_type"
            | "org_login_required",
        ) => BridgeError::Unauthorized,
        Some(
            "ratelimited"
            | "rate_limited"
            | "internal_error"
            | "fatal_error"
            | "service_unavailable"
            | "request_timeout",
        ) => BridgeError::Unavailable,
        _ if response.status == 200 && is_done.is_none() => BridgeError::Malformed,
        _ => BridgeError::Refused,
    })
}

/// One thing said over a socket.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Heard {
    Hello,
    /// Something that happened, which Slack says again until it is told that
    /// it was heard. It has a person's message or press, or nothing for
    /// anyone here.
    Envelope {
        id: String,
        message: Option<Inbound>,
    },
    /// This socket is about to end, and another takes its place.
    Refresh,
    /// It ends, and nothing says that another would do better.
    TurnedAway,
    /// There is no other: the app may open none any more.
    Disabled,
    Other,
}

pub(crate) fn heard(text: &str) -> Result<Heard, BridgeError> {
    let said = json::read(text.as_bytes()).map_err(|_| BridgeError::Malformed)?;
    let member = |name| said.get(name).and_then(Value::as_text);
    let payload = said.get("payload");
    let message = match member("type") {
        Some("hello") => return Ok(Heard::Hello),
        Some("disconnect") if member("reason") == Some("link_disabled") => {
            return Ok(Heard::Disabled);
        }
        Some("disconnect") => {
            return Ok(match member("reason") {
                Some("warning" | "refresh_requested") => Heard::Refresh,
                _ => Heard::TurnedAway,
            });
        }
        Some("events_api") => payload.and_then(|it| written(it.get("event")?)),
        Some("interactive") => payload.and_then(pressed),
        Some("slash_commands") => payload.and_then(commanded),
        _ => None,
    };
    Ok(match member("envelope_id") {
        Some(id) => Heard::Envelope {
            id: id.to_owned(),
            message,
        },
        None => Heard::Other,
    })
}

/// Tells Slack that the envelope `id` was heard.
pub(crate) fn acknowledges(id: &str) -> String {
    json::write(&object([("envelope_id", id.into())]))
}

/// What a person wrote to the bot alone. None for anything else: what is said
/// in a channel, what a bot or an app says, an edit, a file.
fn written(event: &Value) -> Option<Inbound> {
    let member = |name| event.get(name).and_then(Value::as_text);
    let is_plain = member("type") == Some("message")
        && member("channel_type") == Some("im")
        && member("subtype").is_none()
        && member("bot_id").is_none()
        && event.get("files").is_none();
    is_plain.then_some(())?;
    Some(Inbound {
        chat: member("channel")?.to_owned(),
        user: member("user")?.to_owned(),
        // What tells the messages of a chat apart.
        message: member("ts")?.to_owned(),
        said: Said::Text(plain(member("text").filter(|text| !text.is_empty())?)),
    })
}

/// A press of a button of a card. One of the link beside them, and one of a
/// button that is none of ours, is nobody's answer to anything.
fn pressed(payload: &Value) -> Option<Inbound> {
    (payload.get("type")?.as_text()? == "block_actions").then_some(())?;
    let [action] = payload.get("actions")?.as_list()? else {
        return None;
    };
    let id = |of: &str| Some(payload.get(of)?.get("id")?.as_text()?.to_owned());
    Some(Inbound {
        chat: id("channel")?,
        user: id("user")?,
        message: format!("press {}", action.get("action_ts")?.as_text()?),
        said: Said::Pressed(Press::parse(action.get("value")?.as_text()?)?),
    })
}

/// A command the app has with Slack, which takes whatever begins with a slash
/// for one and hands it on apart. It is what its person wrote all the same.
fn commanded(payload: &Value) -> Option<Inbound> {
    let member = |name| payload.get(name).and_then(Value::as_text);
    // A person's chat with a bot is all that begins so.
    let chat = member("channel_id").filter(|chat| chat.starts_with('D'))?;
    let (command, rest) = (member("command")?, member("text").unwrap_or_default());
    Some(Inbound {
        chat: chat.to_owned(),
        user: member("user_id")?.to_owned(),
        message: format!("command {}", member("trigger_id")?),
        said: Said::Text(format!("{command} {rest}").trim_end().to_owned()),
    })
}

/// `text` as its person typed it. Slack writes three characters as entities,
/// and whatever is more than text in angle brackets: an address, a name.
fn plain(text: &str) -> String {
    let mut plain = String::with_capacity(text.len());
    let mut rest = text;
    while let Some((before, after)) = rest.split_once('<') {
        plain.push_str(before);
        let Some((named, after)) = after.split_once('>') else {
            plain.push('<');
            rest = after;
            continue;
        };
        let (what, shown) = match named.split_once('|') {
            Some((what, shown)) => (what, Some(shown)),
            None => (named, None),
        };
        match what.as_bytes().first() {
            // Somebody, a channel, everyone here.
            Some(sign @ (b'@' | b'#' | b'!')) => {
                plain.push(if *sign == b'#' { '#' } else { '@' });
                plain.push_str(shown.unwrap_or(&what[1..]));
            }
            _ => plain.push_str(what),
        }
        rest = after;
    }
    plain.push_str(rest);
    // Last, and the ampersand after the others: nothing is read twice.
    plain
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
}

const fn escape(c: char) -> Option<&'static str> {
    match c {
        '&' => Some("&amp;"),
        '<' => Some("&lt;"),
        '>' => Some("&gt;"),
        _ => None,
    }
}

/// How many characters `c` is where Slack reads what is marked up.
pub(crate) fn escaped_len(c: char) -> usize {
    escape(c).map_or(1, str::len)
}

/// `text` where Slack reads what is marked up, and with none of it that.
fn escaped(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match escape(c) {
            Some(escaped) => out.push_str(escaped),
            None => out.push(c),
        }
    }
    out
}

fn shown(text: &str) -> Value {
    object([
        ("type", "plain_text".into()),
        ("text", text.into()),
        ("emoji", Value::Bool(false)),
    ])
}

fn button(button: &Button) -> Value {
    object([
        ("type", "button".into()),
        ("action_id", button.press.verdict.word().into()),
        ("text", shown(button.label)),
        ("value", button.press.to_string().as_str().into()),
    ])
}

/// One message in `chat`, and below it the buttons and the link of a card.
pub(crate) fn message(chat: &str, text: &str, card: Option<&Outbound>) -> Value {
    let mut message = object([
        ("channel", chat.into()),
        // Of a card, what a notification says.
        ("text", escaped(text).as_str().into()),
        ("mrkdwn", Value::Bool(false)),
        ("parse", "none".into()),
        ("unfurl_links", Value::Bool(false)),
        ("unfurl_media", Value::Bool(false)),
    ]);
    if let (Some(card), Value::Object(members)) = (card, &mut message) {
        let mut elements: Vec<_> = card.buttons.iter().map(button).collect();
        elements.extend(card.link.as_deref().map(|link| {
            object([
                ("type", "button".into()),
                ("action_id", "open".into()),
                ("text", shown("Open CYFR")),
                ("url", link.into()),
            ])
        }));
        let blocks = vec![
            object([("type", "section".into()), ("text", shown(text))]),
            object([
                ("type", "actions".into()),
                ("elements", Value::List(elements)),
            ]),
        ];
        members.insert("blocks".to_owned(), Value::List(blocks));
    }
    message
}

/// The id of a message that was sent.
pub(crate) fn sent(answer: &Value) -> Result<String, BridgeError> {
    let id = answer.get("ts").and_then(Value::as_text);
    id.map(str::to_owned).ok_or(BridgeError::Malformed)
}
