// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The frames of `/sync`, as `sync_wire.json` pins them: JSON text, each an
//! object whose `t` says what it is.

use prima::digest::Digest;
use prima::json::{self, Value};
use prima::{Activation, CardId, Class, GateRejection, SessionId};
use serde::Serialize;

use crate::refusals::refused;
use crate::wire::{Raw, written};

/// The one version of the protocol.
const VERSION: u8 = 1;

/// The most bytes a frame has, either way.
pub const MAX_FRAME_BYTES: usize = 256 * 1024;

/// What the host says.
#[derive(Debug, Serialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum ToHome<'a> {
    Hello {
        v: u8,
        #[serde(skip_serializing_if = "Option::is_none")]
        resume: Option<Activation>,
    },
    Sub {
        id: u64,
        stream: &'a str,
        args: &'a Raw,
        #[serde(skip_serializing_if = "Option::is_none")]
        cursor: Option<u64>,
        /// None on the first lane, which counts none.
        #[serde(skip_serializing_if = "Option::is_none")]
        credit: Option<u32>,
    },
    Unsub {
        id: u64,
    },
    Credit {
        id: u64,
        n: u32,
    },
    Call {
        id: u64,
        op: &'a str,
        args: &'a Raw,
        idem: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        confirmation: Option<CardId>,
    },
    Pong {},
}

impl ToHome<'_> {
    pub fn hello(resume: Option<Activation>) -> Self {
        Self::Hello { v: VERSION, resume }
    }

    pub fn write(&self) -> String {
        written(self)
    }
}

/// What a call came to: what was done, or why not.
pub type Answer = Result<Raw, GateRejection>;

/// The first word of a home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ready {
    pub activation: Activation,
    /// None where a home names no session, as it does to whoever carries a
    /// chat.
    pub session: Option<Session>,
    /// The digest of the home's catalog, where it says one.
    pub catalog: Option<Digest>,
    /// The home's version as it says it, where it says one.
    pub release: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Session {
    pub id: SessionId,
    pub expires_at: u64,
}

/// What a home says.
#[derive(Debug, Clone, PartialEq)]
pub enum FromHome {
    Ready(Ready),
    Ev { id: u64, seq: u64, data: Raw },
    End { id: u64, reason: String },
    Ret { id: u64, answer: Answer },
    Revoke { reason: String },
    Ping,
}

/// An answer that says neither what was done nor why not.
pub(crate) fn unreadable() -> GateRejection {
    refused(
        Class::Corrupt,
        "unreadable_answer",
        "The answer could not be read.",
    )
}

/// The answer `value` holds under `ok` or under `refusal`, one of the two.
pub(crate) fn answer(value: &Value) -> Answer {
    match (value.get("ok"), value.get("refusal")) {
        (Some(ok), None) => Ok(Raw::of(ok)),
        (None, Some(refusal)) => Err(rejection(refusal).unwrap_or_else(unreadable)),
        (_, _) => Err(unreadable()),
    }
}

/// What the body of an answer at a home's HTTP door says: what was done where
/// its status says `is_done`, and otherwise why not. None for a refusal that
/// is none of a home's, as a proxy's before it is: nobody knows by that
/// whether the home was asked.
pub fn posted(is_done: bool, body: &[u8]) -> Option<Answer> {
    let value = json::read(body).ok();
    if is_done {
        return Some(value.map(|it| Raw::of(&it)).ok_or_else(unreadable));
    }
    rejection(&value?).map(Err)
}

/// The rejection `value` spells.
pub(crate) fn rejection(value: &Value) -> Option<GateRejection> {
    serde_json::from_str(&json::write(value)).ok()
}

impl FromHome {
    /// The frame `text` is, or none: what is no frame of a home's is passed
    /// over, and never a reason to end the socket.
    pub fn read(text: &str) -> Option<Self> {
        if text.len() > MAX_FRAME_BYTES {
            return None;
        }
        let frame = json::read(text.as_bytes()).ok()?;
        let id = || frame.get("id")?.as_integer();
        let reason = || Some(frame.get("reason")?.as_text()?.to_owned());
        Some(match frame.get("t")?.as_text()? {
            "ready" => Self::Ready(Ready::read(&frame)?),
            "ev" => Self::Ev {
                id: id()?,
                seq: frame.get("seq")?.as_integer()?,
                data: Raw::of(frame.get("data")?),
            },
            "end" => Self::End {
                id: id()?,
                reason: reason()?,
            },
            "ret" => Self::Ret {
                id: id()?,
                answer: answer(&frame),
            },
            "revoke" => Self::Revoke { reason: reason()? },
            "ping" => Self::Ping,
            _ => return None,
        })
    }
}

impl Ready {
    /// A ready names all of a session or nothing of one. `app` is what a
    /// browser loads: a native client has its own, and reads no more of it
    /// than that the frame is whole.
    fn read(frame: &Value) -> Option<Self> {
        let activation = Activation::parse(frame.get("activation")?.as_text()?).ok()?;
        let session = match (
            frame.get("session_id"),
            frame.get("session_expires"),
            frame.get("app"),
        ) {
            (None, None, None) => None,
            (Some(id), Some(expires), Some(app)) => {
                app.as_text()?;
                Some(Session {
                    id: SessionId::parse(id.as_text()?).ok()?,
                    expires_at: expires.as_integer()?,
                })
            }
            (_, _, _) => return None,
        };
        let said = |name: &str| frame.get(name)?.as_text();
        Some(Self {
            activation,
            session,
            catalog: said("catalog").and_then(|text| Digest::parse(text).ok()),
            release: said("release").map(str::to_owned),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use prima::testkit::{integer, own_vectors, text};
    use serde_json::Value as Json;

    fn json(text: &str) -> Json {
        serde_json::from_str(text).unwrap()
    }

    /// Each frame the vectors have a kernel write, written here from what
    /// they say it reads, to the byte.
    #[test]
    fn sync_wire_kernel() {
        let vectors = own_vectors("sync_wire");
        assert_eq!(integer(vectors.section("version")), u64::from(VERSION));
        assert_eq!(
            integer(&vectors.section("limits")["frame_bytes"]),
            MAX_FRAME_BYTES as u64
        );
        for case in vectors.cases("kernel") {
            let (frame, reads) = (text(&case["frame"]), &case["reads"]);
            let id = || integer(&reads["id"]);
            let args = || Raw::parse(text(&reads["args"])).unwrap();
            let written = match text(&json(frame)["t"]) {
                "hello" => {
                    let resume = reads["resume"].as_str();
                    ToHome::hello(resume.map(|it| Activation::parse(it).unwrap())).write()
                }
                "sub" => ToHome::Sub {
                    id: id(),
                    stream: text(&reads["stream"]),
                    args: &args(),
                    cursor: reads["cursor"].as_u64(),
                    credit: frame
                        .contains("\"credit\"")
                        .then(|| u32::try_from(integer(&reads["credit"])).unwrap()),
                }
                .write(),
                "unsub" => ToHome::Unsub { id: id() }.write(),
                "credit" => ToHome::Credit {
                    id: id(),
                    n: u32::try_from(integer(&reads["n"])).unwrap(),
                }
                .write(),
                "call" => ToHome::Call {
                    id: id(),
                    op: text(&reads["op"]),
                    args: &args(),
                    idem: text(&reads["idem"]),
                    confirmation: reads["confirmation"]
                        .as_str()
                        .map(|it| CardId::parse(it).unwrap()),
                }
                .write(),
                "pong" => ToHome::Pong {}.write(),
                other => panic!("{other}"),
            };
            assert_eq!(written, frame, "{}", case["why"]);
        }
    }

    #[test]
    fn sync_wire_home() {
        let vectors = own_vectors("sync_wire");
        for case in vectors.cases("home") {
            let (why, reads) = (&case["why"], &case["reads"]);
            let read = FromHome::read(text(&case["frame"]));
            match read.unwrap_or_else(|| panic!("{why}")) {
                FromHome::Ready(ready) => {
                    assert_eq!(ready.activation.to_string(), text(&reads["activation"]));
                    let session = ready.session.map(|it| (it.id.to_string(), it.expires_at));
                    let expected = reads["session_id"]
                        .as_str()
                        .map(|id| (id.to_owned(), integer(&reads["session_expires"])));
                    assert_eq!(session, expected, "{why}");
                    let catalog = ready.catalog.map(|it| it.to_string());
                    assert_eq!(catalog.as_deref(), reads["catalog"].as_str(), "{why}");
                    assert_eq!(ready.release.as_deref(), reads["release"].as_str(), "{why}");
                }
                FromHome::Ev { id, seq, data } => {
                    assert_eq!((id, seq), (integer(&reads["id"]), integer(&reads["seq"])));
                    assert_eq!(json(data.as_str()), json(text(&reads["data"])));
                }
                FromHome::End { id, reason } => {
                    assert_eq!(
                        (id, &*reason),
                        (integer(&reads["id"]), text(&reads["reason"]))
                    );
                }
                FromHome::Ret { id, answer } => {
                    assert_eq!(id, integer(&reads["id"]));
                    match answer {
                        Ok(ok) => assert_eq!(json(ok.as_str()), json(text(&reads["ok"]))),
                        Err(refusal) => {
                            assert_eq!(serde_json::to_value(refusal).unwrap(), reads["refusal"]);
                        }
                    }
                }
                FromHome::Revoke { reason } => assert_eq!(reason, text(&reads["reason"])),
                FromHome::Ping => assert_eq!(*reads, json("{}")),
            }
        }
        // Two kinds are read as far as they go, for the connection to refuse:
        // it leaves a home that names no catalog, and passes over one that
        // names no release.
        let (mut unnamed, mut unreleased) = (0, 0);
        for case in vectors.cases("home_refused") {
            match FromHome::read(text(&case["frame"])) {
                None => {}
                Some(FromHome::Ready(ready)) if ready.catalog.is_none() => unnamed += 1,
                Some(FromHome::Ready(ready)) if ready.release.is_none() => unreleased += 1,
                Some(other) => panic!("{}: {other:?}", case["why"]),
            }
        }
        assert_eq!((unnamed, unreleased), (5, 2));
        for case in vectors.cases("rets_refused") {
            let Some(FromHome::Ret {
                id,
                answer: Err(refusal),
            }) = FromHome::read(text(&case["frame"]))
            else {
                panic!("{}", case["why"]);
            };
            let refusal = refusal.refusal();
            assert_eq!(id, integer(&case["id"]));
            assert_eq!(
                serde_json::to_value(refusal.class).unwrap(),
                case["reads"]["class"]
            );
            assert_eq!(refusal.reason.as_str(), text(&case["reads"]["reason"]));
        }
    }

    #[test]
    fn a_ready_says_its_catalog_and_its_release() {
        let digest = Digest::of(b"catalog");
        let ready = |more: &str| {
            let frame = format!(
                r#"{{"t":"ready","activation":"act_01a09fee-045b-770b-b745-a62792bb8800"{more}}}"#
            );
            let Some(FromHome::Ready(ready)) = FromHome::read(&frame) else {
                panic!("{frame}");
            };
            (ready.catalog, ready.release)
        };
        assert_eq!(
            ready(&format!(r#","catalog":"{digest}","release":"2.0.1""#)),
            (Some(digest), Some("2.0.1".to_owned()))
        );
        // One that is none is as one that is not said: no home agrees by it.
        assert_eq!(
            ready(r#","catalog":"sha256:","release":"two""#),
            (None, Some("two".to_owned()))
        );
        assert_eq!(ready(r#","catalog":null,"release":2"#), (None, None));
    }

    #[test]
    fn a_door_answers_what_was_done_or_why_not() {
        let done = posted(true, br#"{"sent":{}}"#).unwrap().unwrap();
        assert_eq!(done.as_str(), r#"{"sent":{}}"#);
        assert_eq!(posted(true, b"<html>"), Some(Err(unreadable())));
        let why = crate::refusals::Fault::NotGranted.rejection();
        let said = serde_json::to_vec(&why).unwrap();
        assert_eq!(posted(false, &said), Some(Err(why)));
        for other in [
            &b"<html>Bad Gateway"[..],
            b"",
            b"{}",
            br#"{"error":"busy"}"#,
        ] {
            assert_eq!(posted(false, other), None);
        }
    }

    #[test]
    fn a_frame_past_what_one_holds_is_none() {
        let frame = |fill: usize| format!(r#"{{"t":"ping","x":"{}"}}"#, "a".repeat(fill));
        let beside = frame(0).len();
        assert!(FromHome::read(&frame(MAX_FRAME_BYTES - beside)).is_some());
        assert!(FromHome::read(&frame(MAX_FRAME_BYTES - beside + 1)).is_none());
    }
}
