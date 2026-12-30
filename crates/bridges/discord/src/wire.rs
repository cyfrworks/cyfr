// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Discord says, read as far as this bridge uses it, and what it is
//! told.

use std::fmt;
use std::time::Duration;

use prima::chat::{BridgeError, BridgeResponse, Button, ChatVerdict, Inbound, Press, Said};
use prima::json::{self, Value, object};

/// The most one message holds.
pub(crate) const MAX_MESSAGE_CHARS: usize = 2_000;

/// Shows nothing of what is at an address in a message.
const NO_PREVIEWS: u64 = 1 << 2;

/// What the bot is told of: what is written to it alone, and no more.
const DIRECT_MESSAGES: u64 = 1 << 12;

/// Where a session is, for whoever goes on with it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    pub(crate) session: String,
    /// The address Discord wants it gone on with at.
    pub(crate) url: String,
    /// The last thing that was said in it.
    pub(crate) seq: u64,
}

impl Place {
    /// It as it is kept. Without the bot's token it opens nothing.
    pub(crate) fn write(&self) -> String {
        json::write(&object([
            ("seq", self.seq.into()),
            ("session", self.session.as_str().into()),
            ("url", self.url.as_str().into()),
        ]))
    }

    /// The same as it was kept, or none for anything else.
    pub(crate) fn read(kept: &str) -> Option<Self> {
        let kept = json::read(kept.as_bytes()).ok()?;
        let text = |name| kept.get(name)?.as_text().map(str::to_owned);
        Some(Self {
            session: text("session")?,
            url: text("url")?,
            seq: kept.get("seq")?.as_integer()?,
        })
    }

    /// The message that goes on with it, with the token's place in it.
    pub(crate) fn resumes(&self) -> String {
        let session = [
            ("token", "{}".into()),
            ("session_id", self.session.as_str().into()),
            ("seq", self.seq.into()),
        ];
        json::write(&object([("op", 6_u64.into()), ("d", object(session))]))
    }
}

/// The message that begins a session, with the token's place in it.
pub(crate) fn identifies() -> String {
    let runs_on = object([
        ("os", "linux".into()),
        ("browser", "cyfr".into()),
        ("device", "cyfr".into()),
    ]);
    let bot = object([
        ("token", "{}".into()),
        ("intents", DIRECT_MESSAGES.into()),
        ("properties", runs_on),
    ]);
    json::write(&object([("op", 2_u64.into()), ("d", bot)]))
}

/// Says that the bot is there, and what it heard last.
pub(crate) fn beats(last: Option<u64>) -> String {
    let last = last.map_or(Value::Null, Value::from);
    json::write(&object([("op", 1_u64.into()), ("d", last)]))
}

/// Where Discord is told that a press was seen, below the API's own address.
/// It has a token of its own in it, which lets whoever has it speak for the
/// bot there: it is printed by nothing.
pub(crate) struct Answers(String);

impl Answers {
    pub(crate) fn path(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for Answers {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[redacted]")
    }
}

/// One thing said over a socket.
#[derive(Debug)]
pub(crate) enum Heard {
    Hello {
        every: Duration,
    },
    BeatNow,
    /// The last beat was heard.
    Acknowledged,
    /// The session goes on over another socket.
    Reconnect,
    /// The one that was asked for is not there.
    NoSession {
        may_resume: bool,
    },
    Ready {
        session: String,
        url: String,
    },
    Resumed,
    Said {
        message: Inbound,
        /// Where a press is answered.
        answers: Option<Answers>,
    },
    Other,
}

/// What `text` says, and its place in the session, if it has one.
pub(crate) fn heard(text: &str) -> Result<(Heard, Option<u64>), BridgeError> {
    let said = json::read(text.as_bytes()).map_err(|_| BridgeError::Malformed)?;
    let op = said.get("op").and_then(Value::as_integer);
    let op = op.ok_or(BridgeError::Malformed)?;
    let of = said.get("d").unwrap_or(&Value::Null);
    let heard = match op {
        0 => happened(said.get("t").and_then(Value::as_text), of),
        1 => Heard::BeatNow,
        7 => Heard::Reconnect,
        9 => Heard::NoSession {
            may_resume: of.as_bool() == Some(true),
        },
        10 => {
            let every = of.get("heartbeat_interval").and_then(Value::as_integer);
            let every = every.filter(|every| *every > 0);
            Heard::Hello {
                every: Duration::from_millis(every.ok_or(BridgeError::Malformed)?),
            }
        }
        11 => Heard::Acknowledged,
        _ => Heard::Other,
    };
    let seq = said.get("s").and_then(Value::as_integer);
    Ok((heard, seq.filter(|_| op == 0)))
}

/// What an event says to this bridge. Whatever it does not know, or cannot
/// read, holds nobody back.
fn happened(what: Option<&str>, of: &Value) -> Heard {
    let heard = match what {
        Some("READY") => ready(of),
        Some("RESUMED") => Some(Heard::Resumed),
        Some("MESSAGE_CREATE") => written(of).map(|message| Heard::Said {
            message,
            answers: None,
        }),
        Some("INTERACTION_CREATE") => pressed(of),
        _ => None,
    };
    heard.unwrap_or(Heard::Other)
}

fn text(of: &Value, name: &str) -> Option<String> {
    of.get(name)?.as_text().map(str::to_owned)
}

fn ready(of: &Value) -> Option<Heard> {
    Some(Heard::Ready {
        session: text(of, "session_id")?,
        url: text(of, "resume_gateway_url")?,
    })
}

/// The types of a message that is what somebody wrote, and an answer to
/// another one that is.
const WRITTEN: [u64; 2] = [0, 19];

/// The kind of a channel that is a person's with the bot alone.
const DIRECT: u64 = 1;

/// What a person wrote to the bot alone. None for anything else: what is said
/// in a server, what a bot says, a picture.
fn written(of: &Value) -> Option<Inbound> {
    let author = of.get("author")?;
    let kind = of.get("channel_type").and_then(Value::as_integer);
    let is_plain = of.get("guild_id").is_none()
        && of.get("webhook_id").is_none()
        && kind.is_none_or(|kind| kind == DIRECT)
        && of
            .get("attachments")
            .and_then(Value::as_list)
            .is_none_or(<[Value]>::is_empty)
        && WRITTEN.contains(&of.get("type")?.as_integer()?)
        && author.get("bot").and_then(Value::as_bool) != Some(true);
    is_plain.then_some(())?;
    Some(Inbound {
        chat: text(of, "channel_id")?,
        user: text(author, "id")?,
        message: text(of, "id")?,
        said: Said::Text(text(of, "content").filter(|said| !said.is_empty())?),
    })
}

/// The kind of an interaction that is a press of something below a message.
const COMPONENT: u64 = 3;

/// A press of a button of a card, in a person's chat with the bot. One of a
/// button that is none of ours is nobody's answer to anything.
fn pressed(of: &Value) -> Option<Heard> {
    (of.get("type")?.as_integer()? == COMPONENT).then_some(())?;
    let press = Press::parse(of.get("data")?.get("custom_id")?.as_text()?)?;
    let (id, token) = (text(of, "id")?, text(of, "token")?);
    let message = Inbound {
        chat: text(of, "channel_id")?,
        // In a server it is a member's.
        user: text(of.get("user")?, "id")?,
        message: format!("press {id}"),
        said: Said::Pressed(press),
    };
    Some(Heard::Said {
        message,
        answers: Some(Answers(format!("interactions/{id}/{token}/callback"))),
    })
}

/// `text` with nothing in it that Discord takes for markup: it shows what a
/// backslash is before as it is. An address is left whole, since Discord reads
/// one as it stands, backslash and all.
pub(crate) fn escaped(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let (mut rest, mut begins_line) = (text, true);
    while let Some(c) = rest.chars().next() {
        if rest.starts_with("https://") || rest.starts_with("http://") {
            let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
            out.push_str(&rest[..end]);
            (rest, begins_line) = (&rest[end..], false);
            continue;
        }
        let marks = matches!(c, '\\' | '*' | '_' | '~' | '`' | '|' | '[' | '<');
        let marks_line = begins_line && matches!(c, '#' | '-' | '>');
        if marks || marks_line {
            out.push('\\');
        }
        out.push(c);
        begins_line = c == '\n' || begins_line && c == ' ';
        rest = &rest[c.len_utf8()..];
    }
    out
}

fn button(button: &Button) -> Value {
    let style: u64 = match button.press.verdict {
        ChatVerdict::Deny => 4,
        ChatVerdict::Cancel => 2,
        ChatVerdict::AllowOnce => 3,
    };
    object([
        ("type", 2_u64.into()),
        ("style", style.into()),
        ("label", button.label.into()),
        ("custom_id", button.press.to_string().as_str().into()),
    ])
}

/// One message, which calls nobody's name, and the buttons below it.
pub(crate) fn message(text: &str, buttons: &[Button]) -> Value {
    let nobody = object([("parse", Value::List(Vec::new()))]);
    let mut message = object([
        ("content", text.into()),
        ("allowed_mentions", nobody),
        ("flags", NO_PREVIEWS.into()),
    ]);
    if let (false, Value::Object(members)) = (buttons.is_empty(), &mut message) {
        let row = Value::List(buttons.iter().map(button).collect());
        let row = object([("type", 1_u64.into()), ("components", row)]);
        members.insert("components".to_owned(), Value::List(vec![row]));
    }
    message
}

/// The id of a message that was sent, or why it was not. Nothing a failure
/// says is kept: it may repeat what was asked.
pub(crate) fn sent(response: &BridgeResponse) -> Result<String, BridgeError> {
    match response.status {
        200 | 201 => {
            let sent = json::read(&response.body).ok();
            let id = sent.and_then(|sent| text(&sent, "id"));
            id.ok_or(BridgeError::Malformed)
        }
        // It says neither that it did this nor that it did not.
        202..=299 => Err(BridgeError::Malformed),
        401 => Err(BridgeError::Unauthorized),
        429 | 500.. => Err(BridgeError::Unavailable),
        // It will not do this, however often it is asked: the person wants
        // nothing from the bot, or the message is none.
        _ => Err(BridgeError::Refused),
    }
}
