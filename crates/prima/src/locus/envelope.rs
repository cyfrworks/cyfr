// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The shape every request and answer of the worker protocol shares.
//!
//! A request is `{"v":5,"op":…,"args":{…}}`. An answer is `{"v":5,"ok":…}`
//! and nothing more, or `{"v":5,"error":…}` with that refusal's own
//! members. The version is read before anything else: a request at another
//! version is `unknown_version`, and an answer at another is lost.

use crate::json::{self, MAX_DEPTH, MAX_VALUES, Members, Value};

/// The version every request and answer carries as `v`.
pub const VERSION: u64 = 5;

/// The header a request's signature travels in.
pub const AUTH_HEADER: &str = "x-cyfr-auth";

/// The most bytes a request's body spans.
pub const MAX_BODY_BYTES: usize = 1024 * 1024;

/// The most values a request's body has: one for each four of its bytes.
pub const MAX_BODY_VALUES: usize = MAX_BODY_BYTES / 4;

/// The most lists and objects nested in one another in a guest's document
/// that a request carries among its arguments: the body and the arguments
/// are the two around it. A runner refuses its guest a deeper one, which the
/// home would read none of.
pub const MAX_ARGUMENT_DEPTH: usize = MAX_DEPTH - 2;

/// The most values of such a document, which leaves the rest of its body
/// more than it has.
pub const MAX_ARGUMENT_VALUES: usize = MAX_BODY_VALUES / 4 * 3;

/// Whether asking again is safe when an answer is lost.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Retry {
    Idempotent,
    /// Under the same key in its arguments.
    Keyed,
    /// A close: its own row says whether it landed.
    Outcome,
    Never,
}

impl Retry {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Idempotent => "idempotent",
            Self::Keyed => "keyed",
            Self::Outcome => "outcome",
            Self::Never => "never",
        }
    }
}

/// Why a request's body does not read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BodyRefusal {
    UnknownVersion,
    Malformed,
}

impl BodyRefusal {
    pub const fn name(self) -> &'static str {
        match self {
            Self::UnknownVersion => "unknown_version",
            Self::Malformed => "malformed",
        }
    }
}

fn at_this_version(members: &Members) -> bool {
    members.get("v").and_then(Value::as_integer) == Some(VERSION)
}

/// The operation and arguments a request's body names. Which operations
/// there are is its reader's to say.
pub fn read_request(body: &[u8]) -> Result<(String, Members), BodyRefusal> {
    let Ok(Value::Object(mut members)) = json::read_carried(body, MAX_BODY_VALUES) else {
        return Err(BodyRefusal::Malformed);
    };
    if !at_this_version(&members) {
        return Err(BodyRefusal::UnknownVersion);
    }
    match (members.len(), members.remove("op"), members.remove("args")) {
        (3, Some(Value::Text(op)), Some(Value::Object(args))) => Ok((op, args)),
        _ => Err(BodyRefusal::Malformed),
    }
}

/// The body that asks for `op`.
pub fn write_request(op: &str, args: &Members) -> String {
    let (op, args) = (Value::from(op), Value::Object(args.clone()));
    versioned([("op", &op), ("args", &args)].into_iter())
}

/// The answer that `value` is.
pub fn write_ok(value: &Value) -> String {
    versioned([("ok", value)].into_iter())
}

/// The answer that refuses as `error`, with the refusal's own members.
pub fn write_error(error: &str, fields: &Members) -> String {
    let error = Value::from(error);
    let fields = fields
        .iter()
        .filter(|(name, _)| !matches!(*name, "v" | "error"));
    versioned([("error", &error)].into_iter().chain(fields))
}

/// `members`, of which there is one at least, after the version.
fn versioned<'a>(members: impl Iterator<Item = (&'a str, &'a Value)>) -> String {
    let mut out = String::new();
    json::write_members(members, &mut out);
    format!("{{\"v\":{VERSION},{}", &out[1..])
}

/// An answer, read.
#[derive(Debug, Clone, PartialEq)]
pub enum Answer {
    Ok(Value),
    Refused {
        error: String,
        fields: Members,
    },
    /// No answer of this wire: what was asked may have happened.
    Lost,
}

pub fn read_answer(body: &[u8]) -> Answer {
    let Ok(Value::Object(mut members)) = json::read_carried(body, MAX_VALUES) else {
        return Answer::Lost;
    };
    if !at_this_version(&members) {
        return Answer::Lost;
    }
    members.remove("v");
    match (members.remove("ok"), members.remove("error")) {
        (Some(value), None) if members.is_empty() => Answer::Ok(value),
        (None, Some(Value::Text(error))) => Answer::Refused {
            error,
            fields: members,
        },
        _ => Answer::Lost,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{text, vectors};

    fn members(value: &serde_json::Value) -> Members {
        let Ok(Value::Object(members)) = json::read(value.to_string().as_bytes()) else {
            panic!("not an object: {value}")
        };
        members
    }

    fn value(value: &serde_json::Value) -> Value {
        json::read(value.to_string().as_bytes()).unwrap()
    }

    #[test]
    fn worker_api_request_bodies() {
        const CALLBACKS: [&str; 3] = ["kill", "start", "status"];
        for case in vectors("worker_api").cases("request_bodies") {
            let read = read_request(text(&case["body"]).as_bytes()).and_then(|(op, args)| {
                CALLBACKS
                    .contains(&op.as_str())
                    .then_some((op, args))
                    .ok_or(BodyRefusal::Malformed)
            });
            match case.get("error") {
                Some(error) => {
                    assert_eq!(
                        read.map_err(BodyRefusal::name),
                        Err(text(error)),
                        "{}",
                        case["why"]
                    );
                }
                None => {
                    let expected = (text(&case["callback"]).to_owned(), members(&case["args"]));
                    assert_eq!(read, Ok(expected), "{}", case["why"]);
                }
            }
        }
    }

    #[test]
    fn worker_api_answers() {
        for case in vectors("worker_api").cases("answers") {
            let expected = match text(&case["reading"]) {
                "ok" => Answer::Ok(value(&case["ok"])),
                "error" => Answer::Refused {
                    error: text(&case["error"]).to_owned(),
                    fields: members(&case["fields"]),
                },
                "lost" => Answer::Lost,
                other => panic!("{other}"),
            };
            assert_eq!(
                read_answer(text(&case["answer"]).as_bytes()),
                expected,
                "{}",
                case["why"]
            );
        }
        for case in vectors("worker_api").cases("answer_writes") {
            let written = match text(&case["write"]) {
                "ok" => write_ok(&value(&case["ok"])),
                "error" => write_error(text(&case["error"]), &members(&case["fields"])),
                "request" => write_request(text(&case["op"]), &members(&case["args"])),
                other => panic!("{other}"),
            };
            assert_eq!(written, text(&case["bytes"]), "{}", case["why"]);
        }
    }
}
