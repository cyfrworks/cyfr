// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One message of the protocol as it is written and read, and the headers
//! that say of it what it says itself (`mcp_wire.json`).

use std::borrow::Cow;

use prima::b64;
use prima::json::{self, Members, Unreadable, Value, object};
use prima::{Class, Reason, Refusal};
use serde::de::IgnoredAny;
use serde::{Deserialize, Deserializer};
use serde_json::value::RawValue;

/// The revision CYFR speaks, and the one it greets a server by that speaks
/// no newer.
pub(crate) const CURRENT: &str = "2026-07-28";
pub(crate) const OLDER: &str = "2025-03-26";

const VERSION_KEY: &str = "io.modelcontextprotocol/protocolVersion";
const CLIENT_KEY: &str = "io.modelcontextprotocol/clientInfo";
const CAPABILITIES_KEY: &str = "io.modelcontextprotocol/clientCapabilities";

pub(crate) const VERSION_HEADER: &str = "mcp-protocol-version";
pub(crate) const METHOD_HEADER: &str = "mcp-method";
pub(crate) const NAME_HEADER: &str = "mcp-name";
pub(crate) const SESSION_HEADER: &str = "mcp-session-id";
/// What the name of a header begins with that says an argument.
pub(crate) const ARGUMENT_HEADER: &str = "mcp-param-";

/// How a value begins and ends that no header can carry as it is.
const ENCODED: &str = "=?base64?";
const ENCODED_END: &str = "?=";

pub(crate) const NO_ANSWER: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_answer_unknown"),
    "The server answered something CYFR does not read.",
);
/// It answered in more bytes, however little is in them.
pub(crate) const TOO_LARGE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_answer_too_large"),
    "The server answered in more bytes than CYFR reads.",
);
/// It answered in more values or more depth, in however few bytes.
pub(crate) const TOO_MUCH: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_answer_too_long"),
    "The server answered in more bytes than CYFR reads.",
);

/// The most values of a message a server sends.
pub(crate) const MAX_VALUES: usize = 1 << 18;

pub(crate) const METHOD_NOT_FOUND: i64 = -32601;
pub(crate) const INVALID_PARAMS: i64 = -32602;
/// The codes the current revision has for itself (MCP 2026-07-28, Basic, Error
/// Codes). A server that says one knows the revision, and any other error
/// says nothing of it: JSON-RPC's own were there before.
const CURRENT_ALONE: std::ops::RangeInclusive<i64> = -32099..=-32020;

/// What a server may speak.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Revision {
    /// Every request says who asks, and in which revision. Nothing is kept
    /// from one to the next.
    Current,
    /// A handshake said it once, and may have opened a session.
    Older,
}

/// Why a server did not do what it was asked, as it says so itself.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Fault {
    pub(crate) code: i64,
    pub(crate) message: String,
}

/// Its code, and never what an outsider wrote beside it.
impl std::fmt::Debug for Fault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "fault {}", self.code)
    }
}

impl Fault {
    /// Whether only a server of the current revision says so: it read the
    /// request, and wants it otherwise.
    pub(crate) fn is_current(&self) -> bool {
        CURRENT_ALONE.contains(&self.code)
    }
}

/// What a server says.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Message {
    /// What came of the request of this number.
    Answer(u64, Result<Value, Fault>),
    /// It is answered, by what is not read, and why that is not.
    Unread(u64, Unreadable),
    /// Anything else it may say: a request of its own, a notification, or an
    /// answer under no number a request of ours has.
    Other,
}

/// Who asks, as every server is told.
fn client() -> Value {
    object([
        ("name", "cyfr".into()),
        ("version", env!("CARGO_PKG_VERSION").into()),
    ])
}

/// The parameters of the handshake.
pub(crate) fn introduction() -> Members {
    [
        ("protocolVersion".to_owned(), OLDER.into()),
        ("capabilities".to_owned(), object([])),
        ("clientInfo".to_owned(), client()),
    ]
    .into()
}

/// The request `id` of `method`, as a server of `revision` is asked.
pub(crate) fn request(id: u64, method: &str, mut params: Members, revision: Revision) -> String {
    if revision == Revision::Current {
        let meta = object([
            (VERSION_KEY, CURRENT.into()),
            (CLIENT_KEY, client()),
            (CAPABILITIES_KEY, object([])),
        ]);
        params.insert("_meta".to_owned(), meta);
    }
    json::write(&object([
        ("jsonrpc", "2.0".into()),
        ("id", id.into()),
        ("method", method.into()),
        ("params", Value::Object(params)),
    ]))
}

/// What a server is told once it was greeted: that whoever did so is ready. It
/// answers nothing to that.
pub(crate) fn ready() -> String {
    json::write(&object([
        ("jsonrpc", "2.0".into()),
        ("method", "notifications/initialized".into()),
    ]))
}

/// What a request of HTTP says of itself beside its body: its revision, its
/// method and what the method is of. A server refuses one whose headers and
/// body disagree, so both are made of the same.
pub(crate) fn headers(method: &str, params: &Members, revision: Revision) -> Vec<(String, String)> {
    if revision == Revision::Older {
        return Vec::new();
    }
    let mut headers = vec![
        (VERSION_HEADER.to_owned(), CURRENT.to_owned()),
        (METHOD_HEADER.to_owned(), method.to_owned()),
    ];
    if let Some(name) = subject(method, params) {
        headers.push((NAME_HEADER.to_owned(), as_header(name)));
    }
    headers
}

/// What a request is of, for a method that names something.
fn subject<'p>(method: &str, params: &'p Members) -> Option<&'p str> {
    let member = match method {
        "tools/call" | "prompts/get" => "name",
        "resources/read" => "uri",
        _ => return None,
    };
    params.get(member).and_then(Value::as_text)
}

/// `value` as a header carries it: as it is, or encoded where it could not
/// be read back so.
pub(crate) fn as_header(value: &str) -> String {
    let plain = !value.is_empty()
        && value.trim_matches(' ') == value
        && value.bytes().all(|b| b == b' ' || b.is_ascii_graphic())
        && !value.starts_with(ENCODED);
    if plain {
        value.to_owned()
    } else {
        format!("{ENCODED}{}{ENCODED_END}", b64::encode(value.as_bytes()))
    }
}

/// The one message `bytes` are, or none for anything else: a message is of
/// this protocol, and says what came of a request or why nothing did, never
/// both.
pub(crate) fn read(bytes: &[u8]) -> Option<Message> {
    let said = match json::read_within(bytes, MAX_VALUES) {
        Ok(said) => said,
        Err(why) => return answered(bytes).map(|id| Message::Unread(id, why)),
    };
    let Value::Object(mut members) = said else {
        return None;
    };
    if members.get("jsonrpc").and_then(Value::as_text) != Some("2.0") {
        return None;
    }
    // Whatever names a method is no answer, whatever else it holds.
    if let Some(method) = members.get("method") {
        return method.as_text().map(|_| Message::Other);
    }
    let id = members.remove("id").filter(|id| *id != Value::Null)?;
    let came = match (members.remove("result"), members.remove("error")) {
        (Some(result), None) => Ok(result),
        (None, Some(error)) => {
            let message = error.get("message").and_then(Value::as_text);
            Err(Fault {
                code: code(&error),
                message: message.unwrap_or_default().to_owned(),
            })
        }
        _ => return None,
    };
    Some(match id.as_integer() {
        Some(id) => Message::Answer(id, came),
        None => Message::Other,
    })
}

/// Why an answer that is not read for `why` is not passed on.
pub(crate) fn unread(why: Unreadable) -> Refusal {
    match why {
        Unreadable::TooMany | Unreadable::TooDeep => TOO_MUCH,
        Unreadable::NotUtf8
        | Unreadable::Syntax(_)
        | Unreadable::Number
        | Unreadable::Duplicate => NO_ANSWER,
    }
}

/// The number of the request that `bytes` answer, though they are not read.
/// What makes them an answer is what makes one that is read one (`read`); all
/// else in them is passed over, and none of it held.
fn answered(bytes: &[u8]) -> Option<u64> {
    #[derive(Deserialize)]
    struct About<'b> {
        #[serde(borrow)]
        jsonrpc: Cow<'b, str>,
        #[serde(borrow)]
        id: &'b RawValue,
        #[serde(default, deserialize_with = "is_there")]
        method: bool,
        #[serde(default, deserialize_with = "is_there")]
        result: bool,
        #[serde(default, deserialize_with = "is_there")]
        error: bool,
    }
    // Whatever it is, `null` too.
    fn is_there<'d, D: Deserializer<'d>>(of: D) -> Result<bool, D::Error> {
        IgnoredAny::deserialize(of).map(|_| true)
    }
    let about: About<'_> = serde_json::from_slice(bytes).ok()?;
    let is_answer = about.jsonrpc == "2.0" && !about.method && about.result != about.error;
    is_answer.then(|| about.id.get().parse().ok())?
}

/// The code of an error, or one no server means anything by.
fn code(error: &Value) -> i64 {
    match error.get("code") {
        Some(Value::Integer(code)) => code.as_i64().unwrap_or_default(),
        _ => 0,
    }
}

/// Whether `bytes`, which came with a request turned away, are what only a
/// server of the current revision says.
pub(crate) fn is_current(bytes: &[u8]) -> bool {
    let said = json::read_within(bytes, MAX_VALUES).ok();
    said.is_some_and(|said| {
        let code = said.get("error").map(code);
        code.is_some_and(|code| CURRENT_ALONE.contains(&code))
    })
}
