// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's end of its relay to its worker service, on the runner's descriptor 4: its one path to
//! CYFR's host API and to the addresses CYFR pins for its guests.
//!
//! A frame is a 4-byte big-endian length and that many bytes of one JSON
//! object, at most `MAX_FRAME_BYTES`: `v` (2), `attempt`, `seq` (its place
//! among the frames its sender sent, from 0 each way) and `kind`, then the
//! kind's members, always all of them, in order. A runner sends
//! `host_call`, `fetch` (pinned or attached), `fetch_body` and `credit`; its
//! service sends `host_answer`, `fetch_chunk`, `fetch_more`, `fetch_end`,
//! `attached_frame` and `attached_refusal`; either sends `close`. Bodies travel in standard
//! base64 with padding, at most `MAX_BODY_BYTES` decoded.
//!
//! An answer to a call comes in pieces of at most `MAX_PIECE_BYTES`, each a
//! `host_answer`: the first carries its status, each says how many bytes are
//! `left` after it, and it is whole once none are. One with neither a status
//! nor a body says that no more of it comes, or none came: no answer arrived.
//!
//! The channel (`Channel`) is the runner's view: the attempts it carries,
//! the calls not yet answered whole, the fetches still open and each fetch's
//! credit. `decode` answers the frames at a buffer's head or the first
//! reason the channel closes, in this order: the length; one JSON object;
//! the version; the kind; the direction; an unknown member, the first by
//! name; each member in order (`attempt`, `seq`, then the kind's), missing,
//! of another JSON type, outside its grammar or past its bound
//! (`crate::fields`); `seq` out of order; then what the channel's state takes. Nothing after a refusal
//! is read. `encode` refuses a frame the same way before it numbers it or
//! records anything: its attempt, then each member in the kind's order,
//! then what the channel's state takes. JSON is read as `crate::wire::parse`
//! reads it. `contracts/vectors/runner_relay.json` holds every frame and
//! refusal.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use prima::b64;
use prima::json::{Hex, MAX_SAFE_INTEGER, text_len, write_text};
use prima::locus::host_api::{
    self, CallFields, Callback, Frame, Frames, MAX_CALL_HEADER_BYTES, MAX_HEADERS, MAX_URL_BYTES,
    is_call_id, is_header_name, is_header_value, is_pin_id,
};
use prima::locus::worker::is_need;
use prima::mac::is_value;
use serde_json::Value;
use zeroize::{Zeroize as _, Zeroizing};

use crate::fields::{Fault, Fields};
use crate::host::{Keyed, is_runners, now_ms};
use crate::wire::{Integer, integer, is_text, is_url, json_string, parse};

/// The protocol version every frame carries as `v`.
pub const VERSION: u64 = 2;

/// The most bytes a body carries, decoded: the host answer bound.
pub const MAX_BODY_BYTES: usize = host_api::MAX_ANSWER_BYTES;

/// The most bytes of a call's answer that one `host_answer` carries.
pub const MAX_PIECE_BYTES: usize = 64 * 1024;

/// The most bytes a frame's JSON spans, its length prefix excluded.
pub const MAX_FRAME_BYTES: usize = 8 * 1024 * 1024;

/// The credit a fetch starts with, 1 MiB, which bounds what a fetch's inbox
/// holds beside its head.
pub const INITIAL_CREDIT: u64 = 1_048_576;

/// The methods a fetch names.
pub const METHODS: [&str; 7] = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"];

/// The purposes an attached fetch names.
pub const PURPOSES: [&str; 2] = ["fetch", "stream"];

/// The most bytes a pinned fetch's path spans.
pub const MAX_PATH_BYTES: usize = 8192;

/// The most host calls a service carries of a runner unanswered, and the
/// most fetches open, each until its `fetch_end` whether or not it is still
/// read: the service closes the channel for the one past either, so the
/// runner never sends it.
pub const MAX_CALLS: usize = 64;
pub const MAX_FETCHES: usize = 16;

/// The places of those fetches that have a connection of their own at the
/// service, which is every pinned one, and how many one has over http and
/// over https, where TLS holds more of it. The service carries no more at
/// once: the runner waits for a fetch's places before it asks for its pin
/// (`Relay::connection`), which is good for a short time only.
pub const CONNECTION_PLACES: usize = 42;
pub const PLAIN_PLACES: usize = 3;
pub const SECURED_PLACES: usize = 7;

/// The most of those calls that guests' imports hold at once
/// (`crate::host::is_guests`): the other 16 places are only the runner's
/// own calls', so no number of calls guests start keeps an attach, a
/// renewal, a close, a fetch of a reagent, a denial's report or a
/// release from a place; those wait only for each other.
pub const MAX_GUEST_CALLS: usize = 48;

/// The most fetches of one attempt that ended in doubt and are named: as many
/// as CYFR tells of a run (`crates/opus/src/handlers/run.rs`), so that no
/// number of failing requests keeps a close from being carried.
pub const MAX_NAMED: usize = 64;

/// The codes a service ends a fetch with, each with what it means
/// (`runner_relay.json`'s `codes`); a `fetch_end` naming any other
/// code ends it for the transport's own failure, which that code names.
pub const FETCH_END_CODES: [&str; 30] = [
    "timeout",
    "connect_timeout",
    "rate_limited",
    "method_blocked",
    "scheme_blocked",
    "domain_blocked",
    "invalid_request",
    "request_too_large",
    "response_too_large",
    "private_ip_blocked",
    "http_error",
    "fetch_failed",
    "refused",
    "bad_frame",
    "lost",
    "uncertain",
    "pin_domain",
    "pin_denied",
    "pin_metadata",
    "pin_resolution",
    "pin_redirect_credentials",
    "pin_malformed",
    "pin_asked",
    "pin_line_denied",
    "pin_spent",
    "pin_call_mismatch",
    "pin_unavailable",
    "pin_lost",
    "pin_elsewhere",
    "pin_expired",
];

/// An answer or request header: its name and value.
pub type Header = (String, String);

/// A request's or an answer's headers, cleared when they are dropped: a
/// guest's may carry its credentials, and an answer's what it fetches with.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct Headers(pub Vec<Header>);

impl Drop for Headers {
    fn drop(&mut self) {
        clear_headers(&mut self.0);
    }
}

/// A frame a runner sends. A fetch's headers and body are a guest's, which
/// may carry its credentials: they are cleared when the frame is dropped,
/// and no `Debug` form prints them.
#[derive(Clone, PartialEq, Eq)]
pub enum Outgoing {
    HostCall {
        attempt: String,
        op: Callback,
        header: String,
        body: Vec<u8>,
    },
    PinnedFetch {
        attempt: String,
        pin: String,
        method: String,
        path: String,
        headers: Vec<Header>,
        /// How much of its body comes after `body`, the first piece of it: the
        /// relay's task parts one that is longer (`Serving::fetch`).
        left: usize,
        body: Vec<u8>,
    },
    AttachedFetch {
        attempt: String,
        call_id: String,
        /// The guarded call's number (`crate::host::LINE_REFUSALS`), the
        /// same on each repeat under a fresh `call_id`.
        ask_no: u64,
        connection: String,
        purpose: String,
        method: String,
        url: String,
        headers: Vec<Header>,
        body: Vec<u8>,
    },
    /// The next piece of the pinned fetch `re`'s body, which its service asked
    /// for.
    FetchBody {
        attempt: String,
        re: u64,
        left: usize,
        body: Vec<u8>,
    },
    Credit {
        attempt: String,
        re: u64,
        bytes: u64,
    },
    Close {
        attempt: String,
        reason: String,
    },
}

impl Drop for Outgoing {
    fn drop(&mut self) {
        match self {
            Outgoing::PinnedFetch {
                path,
                headers,
                body,
                ..
            } => {
                path.zeroize();
                clear_headers(headers);
                body.zeroize();
            }
            Outgoing::AttachedFetch {
                url, headers, body, ..
            } => {
                url.zeroize();
                clear_headers(headers);
                body.zeroize();
            }
            Outgoing::FetchBody { body, .. } => body.zeroize(),
            Outgoing::HostCall { .. } | Outgoing::Credit { .. } | Outgoing::Close { .. } => {}
        }
    }
}

impl std::fmt::Debug for Outgoing {
    // A frame's kind and attempt only: a fetch's path, headers and body,
    // and a call's sealed body, never reach a log.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (kind, attempt) = match self {
            Outgoing::HostCall { attempt, .. } => ("host_call", attempt),
            Outgoing::PinnedFetch { attempt, .. } => ("pinned fetch", attempt),
            Outgoing::FetchBody { attempt, .. } => ("fetch body", attempt),
            Outgoing::AttachedFetch { attempt, .. } => ("attached fetch", attempt),
            Outgoing::Credit { attempt, .. } => ("credit", attempt),
            Outgoing::Close { attempt, .. } => ("close", attempt),
        };
        write!(f, "Outgoing({kind}, {attempt})")
    }
}

fn clear_headers(headers: &mut [Header]) {
    for (name, value) in headers.iter_mut() {
        name.zeroize();
        value.zeroize();
    }
}

/// A frame a runner receives, with its `seq`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Incoming {
    HostAnswer {
        attempt: String,
        seq: u64,
        re: u64,
        status: Option<u16>,
        left: usize,
        body: Vec<u8>,
    },
    FetchChunk {
        attempt: String,
        seq: u64,
        re: u64,
        status: Option<u16>,
        headers: Option<Vec<Header>>,
        body: Vec<u8>,
    },
    /// The service took the last piece of the fetch's body, and asks for the
    /// next.
    FetchMore { attempt: String, seq: u64, re: u64 },
    FetchEnd {
        attempt: String,
        seq: u64,
        re: u64,
        error: Option<String>,
    },
    AttachedFrame {
        attempt: String,
        seq: u64,
        re: u64,
        left: usize,
        frame: Vec<u8>,
    },
    AttachedRefusal {
        attempt: String,
        seq: u64,
        re: u64,
        header: Option<String>,
        left: usize,
        body: Vec<u8>,
    },
    Close {
        attempt: String,
        seq: u64,
        reason: String,
    },
}

/// Why a channel closes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refusal {
    FrameTooLarge,
    Malformed,
    BadVersion,
    UnknownKind,
    WrongDirection,
    UnknownField(String),
    MissingField(String),
    WrongType(String),
    InvalidField(String),
    BodyTooLarge,
    OutOfOrder,
    UnknownAttempt,
    UnknownReference,
    WrongAnswer,
    CreditExceeded,
}

impl From<Fault> for Refusal {
    fn from(fault: Fault) -> Refusal {
        match fault {
            Fault::Unknown(name) => Refusal::UnknownField(name),
            Fault::Missing(name) => Refusal::MissingField(name),
            Fault::WrongType(name) => Refusal::WrongType(name),
            Fault::Invalid(name) => Refusal::InvalidField(name),
        }
    }
}

impl Refusal {
    /// The code a `close` frame carries for this refusal: its own name, or
    /// `malformed` for one naming a member.
    pub fn close_code(&self) -> &'static str {
        match self {
            Refusal::FrameTooLarge => "frame_too_large",
            Refusal::Malformed
            | Refusal::UnknownField(_)
            | Refusal::MissingField(_)
            | Refusal::WrongType(_)
            | Refusal::InvalidField(_) => "malformed",
            Refusal::BadVersion => "bad_version",
            Refusal::UnknownKind => "unknown_kind",
            Refusal::WrongDirection => "wrong_direction",
            Refusal::BodyTooLarge => "body_too_large",
            Refusal::OutOfOrder => "out_of_order",
            Refusal::UnknownAttempt => "unknown_attempt",
            Refusal::UnknownReference => "unknown_reference",
            Refusal::WrongAnswer => "wrong_answer",
            Refusal::CreditExceeded => "credit_exceeded",
        }
    }
}

/// A frame the runner itself holds wrong: the member it names. It is the
/// runner's own data, never the peer's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invalid(pub &'static str);

/// Why a frame the runner would send is not sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unsent {
    /// The channel's state refuses it: an attempt it does not carry, or a
    /// credit for no open fetch.
    Refused(Refusal),
    /// A member no frame carries.
    Invalid(Invalid),
}

/// Why a channel is not bound to the next subtree's attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Rebind {
    /// A call or fetch of the last subtree is still outstanding.
    Busy,
    /// An attempt no frame carries.
    Invalid(Invalid),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    Pinned,
    Attached,
}

#[derive(Debug, Clone)]
struct Open {
    attempt: String,
    mode: Mode,
    credit: u64,
    headed: bool,
    refused: bool,
    /// How much is to come of an attached frame or a refusal that began.
    left: usize,
    /// How much of a pinned fetch's body is to be sent, and whether the service
    /// asked for the next piece of it.
    sends: usize,
    asked: bool,
}

impl Open {
    /// Whether a piece of `bytes` that leaves `left` goes on with what began,
    /// or begins what has as many in all as `whole` has.
    fn goes_on(&self, bytes: usize, left: usize, whole: std::ops::RangeInclusive<usize>) -> bool {
        let comes = bytes + left;
        bytes > 0
            && if self.left > 0 {
                comes == self.left
            } else {
                whole.contains(&comes)
            }
    }
}

/// The runner's view of its relay.
#[derive(Debug, Clone)]
pub struct Channel {
    attempts: BTreeSet<String>,
    /// Attempts that ended with a call or fetch still outstanding: each
    /// leaves `attempts` when its last one ends.
    retiring: BTreeSet<String>,
    sent: u64,
    received: u64,
    calls: BTreeMap<u64, Called>,
    fetches: BTreeMap<u64, Open>,
}

/// A call whose answer is not whole: once its status came, how many bytes of it
/// are to come.
#[derive(Debug, Clone)]
struct Called {
    attempt: String,
    left: Option<usize>,
}

/// The kinds a runner receives, and their members after `attempt` and
/// `seq`, in wire order; and the kinds it sends, which it never receives.
const RECEIVED: [(&str, &[&str]); 7] = [
    ("host_answer", &["re", "status", "left", "body"]),
    ("fetch_chunk", &["re", "status", "headers", "body"]),
    ("fetch_more", &["re"]),
    ("fetch_end", &["re", "error"]),
    ("close", &["reason"]),
    ("attached_frame", &["re", "left", "frame"]),
    ("attached_refusal", &["re", "header", "left", "body"]),
];
const SENT_ONLY: [&str; 4] = ["host_call", "fetch", "fetch_body", "credit"];

impl Channel {
    /// The channel as the runner opens it, carrying its assigned `attempt`.
    pub fn new(attempt: &str) -> Result<Self, Invalid> {
        if !is_value(attempt) {
            return Err(Invalid("attempt"));
        }
        Ok(Channel {
            attempts: BTreeSet::from([attempt.to_owned()]),
            retiring: BTreeSet::new(),
            sent: 0,
            received: 0,
            calls: BTreeMap::new(),
            fetches: BTreeMap::new(),
        })
    }

    /// The channel carrying `attempt` too: another attempt of the subtree.
    pub fn admit(&mut self, attempt: &str) -> Result<(), Invalid> {
        if !is_value(attempt) {
            return Err(Invalid("attempt"));
        }
        self.attempts.insert(attempt.to_owned());
        Ok(())
    }

    /// The channel carrying `attempt` alone, for the next subtree its
    /// runner is assigned: its numbering goes on, and it is refused while
    /// anything of the last subtree is outstanding.
    pub fn rebind(&mut self, attempt: &str) -> Result<(), Rebind> {
        if !is_value(attempt) {
            return Err(Rebind::Invalid(Invalid("attempt")));
        }
        if !self.idle() {
            return Err(Rebind::Busy);
        }
        self.attempts = BTreeSet::from([attempt.to_owned()]);
        self.retiring.clear();
        Ok(())
    }

    /// The channel no longer carrying `attempt`, an attempt of the subtree
    /// that ended: at once when nothing of it is outstanding, else when
    /// its last call or fetch ends, whose answer is still read.
    pub fn retire(&mut self, attempt: &str) {
        self.retiring.insert(attempt.to_owned());
        self.settle(attempt);
    }

    /// How many attempts the channel carries.
    pub fn carried(&self) -> usize {
        self.attempts.len()
    }

    // `attempt` leaves the channel if it is retiring and nothing of it is
    // outstanding.
    fn settle(&mut self, attempt: &str) {
        if self.retiring.contains(attempt)
            && !self.calls.values().any(|call| call.attempt == attempt)
            && !self.fetches.values().any(|fetch| fetch.attempt == attempt)
        {
            self.retiring.remove(attempt);
            self.attempts.remove(attempt);
        }
    }

    /// Whether nothing is outstanding: no call unanswered, no fetch open.
    pub fn idle(&self) -> bool {
        self.calls.is_empty() && self.fetches.is_empty()
    }

    /// How many fetches are open, each until its `fetch_end`.
    pub fn open_fetches(&self) -> usize {
        self.fetches.len()
    }

    /// The attempt the open fetch `re` acts for.
    pub fn fetch_attempt(&self, re: u64) -> Option<&str> {
        self.fetches.get(&re).map(|fetch| fetch.attempt.as_str())
    }

    // ========================================================================
    // Encoding
    // ========================================================================

    /// The bytes of `frame` as the next frame the runner sends, its length
    /// first; the channel takes it only when it is sent. Every copy of a
    /// member made on the way is cleared, and so are the bytes when they
    /// are dropped: a fetch's carry a guest's headers and body.
    pub fn encode(&mut self, frame: &Outgoing) -> Result<Zeroizing<Vec<u8>>, Unsent> {
        // Every member is checked, then what the channel's state takes,
        // before anything changes.
        let seq = self.sent;
        let (attempt, kind, members) = written(frame).map_err(Unsent::Invalid)?;
        if !self.attempts.contains(attempt) {
            return Err(Unsent::Refused(Refusal::UnknownAttempt));
        }
        if let Outgoing::Credit { re, .. } = frame {
            self.open_fetch(*re, attempt).map_err(Unsent::Refused)?;
        }
        if let Outgoing::FetchBody { re, left, body, .. } = frame {
            let fetch = self.open_fetch(*re, attempt).map_err(Unsent::Refused)?;
            if !fetch.asked {
                return Err(Unsent::Refused(Refusal::WrongAnswer));
            }
            if body.is_empty() || body.len() + left != fetch.sends {
                return Err(Unsent::Refused(Refusal::InvalidField("left".to_owned())));
            }
        }
        // Reserved whole, so the frame is written in place and never moved.
        let head = format!(
            "{{\"v\":{VERSION},\"attempt\":{},\"seq\":{seq},\"kind\":\"{kind}\"",
            json_string(attempt).as_str()
        );
        let length = head.len()
            + 1
            + members
                .iter()
                .map(|(name, value)| name.len() + value.len() + 4)
                .sum::<usize>();
        if length > MAX_FRAME_BYTES {
            return Err(Unsent::Invalid(Invalid("frame")));
        }
        let mut json: Zeroizing<Vec<u8>> = Zeroizing::new(Vec::with_capacity(4 + length));
        json.extend_from_slice(
            &u32::try_from(length)
                .expect("a frame is under 4 GiB")
                .to_be_bytes(),
        );
        json.extend_from_slice(head.as_bytes());
        for (name, value) in &members {
            json.extend_from_slice(b",\"");
            json.extend_from_slice(name.as_bytes());
            json.extend_from_slice(b"\":");
            value.write_into(&mut json);
        }
        json.push(b'}');
        debug_assert_eq!(json.len(), 4 + length);
        match frame {
            Outgoing::HostCall { .. } => {
                let attempt = attempt.to_owned();
                self.calls.insert(
                    seq,
                    Called {
                        attempt,
                        left: None,
                    },
                );
            }
            Outgoing::PinnedFetch { .. } | Outgoing::AttachedFetch { .. } => {
                let mode = if matches!(frame, Outgoing::PinnedFetch { .. }) {
                    Mode::Pinned
                } else {
                    Mode::Attached
                };
                let fetch = Open {
                    attempt: attempt.to_owned(),
                    mode,
                    credit: INITIAL_CREDIT,
                    headed: false,
                    refused: false,
                    left: 0,
                    sends: match frame {
                        Outgoing::PinnedFetch { left, .. } => *left,
                        _ => 0,
                    },
                    asked: false,
                };
                self.fetches.insert(seq, fetch);
            }
            Outgoing::FetchBody { re, left, .. } => {
                if let Some(fetch) = self.fetches.get_mut(re) {
                    fetch.sends = *left;
                    fetch.asked = false;
                }
            }
            Outgoing::Credit { re, bytes, .. } => {
                let fetch = self.open_fetch(*re, attempt).map_err(Unsent::Refused)?;
                fetch.credit = fetch.credit.saturating_add(*bytes).min(MAX_SAFE_INTEGER);
            }
            Outgoing::Close { .. } => {}
        }
        self.sent += 1;
        Ok(json)
    }

    // ========================================================================
    // Decoding
    // ========================================================================

    /// The complete frames at the head of `buffer`, in order, and how many
    /// bytes they spanned; the bytes after them wait for more. Or the first
    /// reason the channel closes.
    pub fn decode(&mut self, buffer: &[u8]) -> Result<(Vec<Incoming>, usize), Refusal> {
        let mut frames = Vec::new();
        let mut at = 0;
        while let Some(prefix) = buffer.get(at..at + 4) {
            let length = u32::from_be_bytes(prefix.try_into().expect("four bytes")) as usize;
            if length > MAX_FRAME_BYTES {
                return Err(Refusal::FrameTooLarge);
            }
            let Some(json) = buffer.get(at + 4..at + 4 + length) else {
                break;
            };
            let frame = self.read_frame(json)?;
            self.step(&frame)?;
            self.received += 1;
            frames.push(frame);
            at += 4 + length;
        }
        Ok((frames, at))
    }

    fn read_frame(&self, json: &[u8]) -> Result<Incoming, Refusal> {
        let json = parse(json).ok_or(Refusal::Malformed)?;
        let Value::Object(object) = json.value() else {
            return Err(Refusal::Malformed);
        };
        if object.get("v").and_then(integer) != Some(Integer::Whole(VERSION)) {
            return Err(Refusal::BadVersion);
        }
        let kind = object
            .get("kind")
            .and_then(Value::as_str)
            .ok_or(Refusal::UnknownKind)?;
        let Some((kind, members)) = RECEIVED.iter().find(|(name, _)| *name == kind) else {
            return Err(if SENT_ONLY.contains(&kind) {
                Refusal::WrongDirection
            } else {
                Refusal::UnknownKind
            });
        };
        let read = Fields::of(object);
        read.only(&[&["v", "kind", "attempt", "seq"], *members].concat())?;
        let attempt = read.id("attempt")?;
        let seq = read_seq(&read, "seq")?;
        // Each kind's members, in order.
        let frame = match *kind {
            "host_answer" => Incoming::HostAnswer {
                attempt,
                seq,
                re: read_seq(&read, "re")?,
                status: read.nullable("status", read_status)?,
                left: read_left(&read, "left")?,
                body: read_body(&read, "body", MAX_PIECE_BYTES)?,
            },
            "fetch_chunk" => Incoming::FetchChunk {
                attempt,
                seq,
                re: read_seq(&read, "re")?,
                status: read.nullable("status", read_status)?,
                headers: read.nullable("headers", read_headers)?,
                body: read_body(&read, "body", MAX_BODY_BYTES)?,
            },
            "fetch_more" => Incoming::FetchMore {
                attempt,
                seq,
                re: read_seq(&read, "re")?,
            },
            "fetch_end" => Incoming::FetchEnd {
                attempt,
                seq,
                re: read_seq(&read, "re")?,
                error: read.nullable("error", |read, name| read.that(name, is_code))?,
            },
            "close" => Incoming::Close {
                attempt,
                seq,
                reason: read.that("reason", is_code)?,
            },
            "attached_frame" => Incoming::AttachedFrame {
                attempt,
                seq,
                re: read_seq(&read, "re")?,
                left: read_left(&read, "left")?,
                frame: read_attached(&read, "frame")?,
            },
            _attached_refusal => Incoming::AttachedRefusal {
                attempt,
                seq,
                re: read_seq(&read, "re")?,
                header: read.nullable("header", |read, name| read.that(name, is_signed_header))?,
                left: read_left(&read, "left")?,
                body: read_body(&read, "body", MAX_PIECE_BYTES)?,
            },
        };
        if seq != self.received {
            return Err(Refusal::OutOfOrder);
        }
        Ok(frame)
    }

    // One received frame's effect on the channel: an answer's last piece
    // closes the call it names, a chunk or frame spends its fetch's credit, an end closes it.
    fn step(&mut self, frame: &Incoming) -> Result<(), Refusal> {
        let attempt = match frame {
            Incoming::HostAnswer { attempt, .. }
            | Incoming::FetchChunk { attempt, .. }
            | Incoming::FetchMore { attempt, .. }
            | Incoming::FetchEnd { attempt, .. }
            | Incoming::AttachedFrame { attempt, .. }
            | Incoming::AttachedRefusal { attempt, .. }
            | Incoming::Close { attempt, .. } => attempt,
        };
        if !self.attempts.contains(attempt) {
            return Err(Refusal::UnknownAttempt);
        }
        match frame {
            Incoming::HostAnswer {
                re,
                attempt,
                status,
                left,
                body,
                ..
            } => {
                let call = match self.calls.get_mut(re) {
                    Some(call) if call.attempt == *attempt => call,
                    Some(_other) => return Err(Refusal::UnknownAttempt),
                    None => return Err(Refusal::UnknownReference),
                };
                let comes = body.len() + left;
                let fits = match (status, call.left) {
                    // No more of it comes, or none came.
                    (None, _) if body.is_empty() => *left == 0,
                    (Some(_), None) => comes <= MAX_BODY_BYTES,
                    (None, Some(were)) => comes == were,
                    (Some(_), Some(_)) | (None, None) => {
                        return Err(Refusal::InvalidField("status".to_owned()));
                    }
                };
                if !fits {
                    return Err(Refusal::InvalidField("left".to_owned()));
                }
                call.left = Some(*left);
                if *left == 0 {
                    self.calls.remove(re);
                    self.settle(attempt);
                }
                Ok(())
            }
            Incoming::FetchChunk {
                re,
                attempt,
                status,
                headers,
                body,
                ..
            } => {
                let fetch = self.open_fetch(*re, attempt)?;
                if fetch.mode != Mode::Pinned {
                    return Err(Refusal::WrongAnswer);
                }
                // The first chunk carries the answer's status and headers,
                // and no later one does.
                let head = status.is_some() && headers.is_some();
                let none = status.is_none() && headers.is_none();
                if (fetch.headed && !none) || (!fetch.headed && !head) {
                    return Err(Refusal::InvalidField("status".to_owned()));
                }
                spend(fetch, body.len())?;
                fetch.headed = true;
                Ok(())
            }
            Incoming::FetchMore { re, attempt, .. } => {
                let fetch = self.open_fetch(*re, attempt)?;
                if fetch.sends == 0 || fetch.asked {
                    return Err(Refusal::WrongAnswer);
                }
                fetch.asked = true;
                Ok(())
            }
            Incoming::FetchEnd { re, attempt, .. } => {
                self.open_fetch(*re, attempt)?;
                self.fetches.remove(re);
                self.settle(attempt);
                Ok(())
            }
            Incoming::AttachedFrame {
                re,
                attempt,
                left,
                frame,
                ..
            } => {
                let fetch = self.open_fetch(*re, attempt)?;
                if fetch.mode != Mode::Attached || fetch.refused {
                    return Err(Refusal::WrongAnswer);
                }
                if !fetch.goes_on(frame.len(), *left, 2..=host_api::MAX_FRAME_BYTES) {
                    return Err(Refusal::InvalidField("left".to_owned()));
                }
                spend(fetch, frame.len())?;
                fetch.headed = true;
                fetch.left = *left;
                Ok(())
            }
            Incoming::AttachedRefusal {
                re,
                attempt,
                header,
                left,
                body,
                ..
            } => {
                let fetch = self.open_fetch(*re, attempt)?;
                let began = fetch.left > 0;
                if fetch.mode != Mode::Attached || fetch.headed || (fetch.refused && !began) {
                    return Err(Refusal::WrongAnswer);
                }
                if header.is_some() == began {
                    return Err(Refusal::InvalidField("header".to_owned()));
                }
                if !fetch.goes_on(body.len(), *left, 1..=MAX_BODY_BYTES) {
                    return Err(Refusal::InvalidField("left".to_owned()));
                }
                fetch.refused = true;
                fetch.left = *left;
                Ok(())
            }
            Incoming::Close { .. } => Ok(()),
        }
    }

    fn open_fetch(&mut self, re: u64, attempt: &str) -> Result<&mut Open, Refusal> {
        match self.fetches.get_mut(&re) {
            Some(fetch) if fetch.attempt == attempt => Ok(fetch),
            Some(_other) => Err(Refusal::UnknownAttempt),
            None => Err(Refusal::UnknownReference),
        }
    }
}

fn spend(fetch: &mut Open, bytes: usize) -> Result<(), Refusal> {
    let bytes = bytes as u64;
    if bytes > fetch.credit {
        return Err(Refusal::CreditExceeded);
    }
    fetch.credit -= bytes;
    Ok(())
}

/// A frame's members as written: each name and its JSON, in wire order,
/// cleared when dropped.
type Members<'a> = Vec<(&'static str, Member<'a>)>;

/// A member's value as it is written: JSON text, or a body, which is
/// written as base64 straight into the frame, so a frame never holds its
/// body a third time as a text of its own.
enum Member<'a> {
    Text(Zeroizing<String>),
    Body(&'a [u8]),
}

impl Member<'_> {
    /// How many bytes it takes in the frame.
    fn len(&self) -> usize {
        match self {
            Member::Text(text) => text.len(),
            Member::Body(body) => b64::encoded_len(body.len()) + 2,
        }
    }

    /// Write it at the end of `frame`, which has room for it.
    fn write_into(&self, frame: &mut Vec<u8>) {
        match self {
            Member::Text(text) => frame.extend_from_slice(text.as_bytes()),
            Member::Body(body) => {
                frame.push(b'"');
                let at = frame.len();
                frame.resize(at + b64::encoded_len(body.len()), 0);
                b64::encode_slice(body, &mut frame[at..]);
                frame.push(b'"');
            }
        }
    }
}

impl From<Zeroizing<String>> for Member<'_> {
    fn from(text: Zeroizing<String>) -> Self {
        Member::Text(text)
    }
}

/// A frame's attempt, kind and members as written, in wire order.
fn written(frame: &Outgoing) -> Result<(&str, &'static str, Members<'_>), Invalid> {
    let attempt = match frame {
        Outgoing::HostCall { attempt, .. }
        | Outgoing::PinnedFetch { attempt, .. }
        | Outgoing::AttachedFetch { attempt, .. }
        | Outgoing::FetchBody { attempt, .. }
        | Outgoing::Credit { attempt, .. }
        | Outgoing::Close { attempt, .. } => attempt,
    };
    check(is_value(attempt), "attempt")?;
    Ok(match frame {
        Outgoing::HostCall {
            op, header, body, ..
        } => {
            check(is_runners(*op), "op")?;
            check(is_signed_header(header), "header")?;
            (
                attempt,
                "host_call",
                vec![
                    ("op", json_string(op.name()).into()),
                    ("header", json_string(header).into()),
                    ("body", body_member(body)?),
                ],
            )
        }
        Outgoing::PinnedFetch {
            pin,
            method,
            path,
            headers,
            left,
            body,
            ..
        } => {
            check(is_pin_id(pin), "pin")?;
            check(body.len() + left <= MAX_BODY_BYTES, "left")?;
            check(METHODS.contains(&method.as_str()), "method")?;
            check(is_path(path), "path")?;
            (
                attempt,
                "fetch",
                vec![
                    ("pin", json_string(pin).into()),
                    ("method", json_string(method).into()),
                    ("path", json_string(path).into()),
                    ("headers", headers_text(headers)?.into()),
                    ("left", Zeroizing::new(left.to_string()).into()),
                    ("body", piece_member(body)?),
                ],
            )
        }
        Outgoing::AttachedFetch {
            call_id,
            ask_no,
            connection,
            purpose,
            method,
            url,
            headers,
            body,
            ..
        } => {
            check(is_call_id(call_id), "call_id")?;
            check((1..=MAX_SAFE_INTEGER).contains(ask_no), "ask_no")?;
            check(is_need(connection), "connection")?;
            check(PURPOSES.contains(&purpose.as_str()), "purpose")?;
            check(METHODS.contains(&method.as_str()), "method")?;
            check(
                url.len() <= MAX_URL_BYTES && is_text(url) && is_url(url),
                "url",
            )?;
            (
                attempt,
                "fetch",
                vec![
                    ("call_id", json_string(call_id).into()),
                    ("ask_no", Zeroizing::new(ask_no.to_string()).into()),
                    ("connection", json_string(connection).into()),
                    ("purpose", json_string(purpose).into()),
                    ("method", json_string(method).into()),
                    ("url", json_string(url).into()),
                    ("headers", headers_text(headers)?.into()),
                    ("body", body_member(body)?),
                ],
            )
        }
        Outgoing::FetchBody { re, left, body, .. } => {
            check(*re <= MAX_SAFE_INTEGER, "re")?;
            check(*left <= MAX_BODY_BYTES, "left")?;
            (
                attempt,
                "fetch_body",
                vec![
                    ("re", Zeroizing::new(re.to_string()).into()),
                    ("left", Zeroizing::new(left.to_string()).into()),
                    ("body", piece_member(body)?),
                ],
            )
        }
        Outgoing::Credit { re, bytes, .. } => {
            check(*re <= MAX_SAFE_INTEGER, "re")?;
            check((1..=MAX_BODY_BYTES as u64).contains(bytes), "bytes")?;
            (
                attempt,
                "credit",
                vec![
                    ("re", Zeroizing::new(re.to_string()).into()),
                    ("bytes", Zeroizing::new(bytes.to_string()).into()),
                ],
            )
        }
        Outgoing::Close { reason, .. } => {
            check(is_code(reason), "reason")?;
            (
                attempt,
                "close",
                vec![("reason", json_string(reason).into())],
            )
        }
    })
}

fn check(valid: bool, member: &'static str) -> Result<(), Invalid> {
    if valid { Ok(()) } else { Err(Invalid(member)) }
}

/// A path and query, from `/`, of printable ASCII without spaces.
fn is_path(text: &str) -> bool {
    text.len() <= MAX_PATH_BYTES
        && text
            .strip_prefix('/')
            .is_some_and(|rest| rest.bytes().all(|b| (0x21..=0x7e).contains(&b)))
}

fn body_member(body: &[u8]) -> Result<Member<'_>, Invalid> {
    member_of(body, MAX_BODY_BYTES)
}

fn piece_member(body: &[u8]) -> Result<Member<'_>, Invalid> {
    member_of(body, MAX_PIECE_BYTES)
}

fn member_of(body: &[u8], most: usize) -> Result<Member<'_>, Invalid> {
    if body.len() > most {
        return Err(Invalid("body"));
    }
    // Base64 needs no escaping: it is quoted as it is written.
    Ok(Member::Body(body))
}

fn headers_text(headers: &[Header]) -> Result<Zeroizing<String>, Invalid> {
    check(
        headers.len() <= MAX_HEADERS
            && headers
                .iter()
                .all(|(name, value)| is_header_name(name) && is_header_value(value)),
        "headers",
    )?;
    let length = 2 + headers
        .iter()
        .map(|(name, value)| text_len(name) + text_len(value) + 4)
        .sum::<usize>();
    let mut written = Zeroizing::new(String::with_capacity(length));
    written.push('[');
    for (index, (name, value)) in headers.iter().enumerate() {
        if index > 0 {
            written.push(',');
        }
        written.push('[');
        write_text(name, Hex::Lower, &mut written);
        written.push(',');
        write_text(value, Hex::Lower, &mut written);
        written.push(']');
    }
    written.push(']');
    Ok(written)
}

/// A code: a lowercase letter, then up to 63 lowercase letters, digits or `_`.
pub fn is_code(text: &str) -> bool {
    let bytes = text.as_bytes();
    (1..=64).contains(&bytes.len())
        && bytes[0].is_ascii_lowercase()
        && bytes[1..]
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'_')
}

/// A signed header's text: printable ASCII, spaces included, no longer than a
/// host call's longest.
fn is_signed_header(text: &str) -> bool {
    (1..=MAX_CALL_HEADER_BYTES).contains(&text.len())
        && text.bytes().all(|b| (0x20..=0x7e).contains(&b))
}

fn read_seq(frame: &Fields<'_>, name: &str) -> Result<u64, Fault> {
    frame.integer(name, 0..=MAX_SAFE_INTEGER)
}

fn read_status(frame: &Fields<'_>, name: &str) -> Result<u16, Fault> {
    let status = frame.integer(name, 100..=599)?;
    Ok(u16::try_from(status).expect("a status is under 600"))
}

fn read_left(frame: &Fields<'_>, name: &str) -> Result<usize, Fault> {
    let left = frame.integer(name, 0..=MAX_BODY_BYTES as u64)?;
    Ok(usize::try_from(left).expect("an answer fits in memory"))
}

// A text longer than the base64 of `most` bytes is too large before it is
// decoded.
fn read_body(frame: &Fields<'_>, name: &str, most: usize) -> Result<Vec<u8>, Refusal> {
    let text = frame.string(name)?;
    if text.len() > b64::encoded_len(most) {
        return Err(Refusal::BodyTooLarge);
    }
    let bytes = b64::decode_carried(text).ok_or_else(|| frame.invalid(name))?;
    if bytes.len() > most {
        return Err(Refusal::BodyTooLarge);
    }
    Ok(bytes)
}

// An attached answer's frame, a kind byte and a sealed value: at least two
// bytes.
fn read_attached(frame: &Fields<'_>, name: &str) -> Result<Vec<u8>, Fault> {
    const MOST: usize = prima::locus::host_api::MAX_FRAME_BYTES;
    let text = frame.string(name)?;
    Some(text)
        .filter(|text| text.len() <= b64::encoded_len(MOST))
        .and_then(b64::decode_carried)
        .filter(|bytes| (1..=MOST).contains(&bytes.len()))
        .ok_or_else(|| frame.invalid(name))
}

fn read_headers(frame: &Fields<'_>, name: &str) -> Result<Vec<Header>, Fault> {
    let values = frame.list(name)?;
    let pair = |pair: &Value| match pair.as_array().map(Vec::as_slice) {
        Some([Value::String(header), Value::String(value)])
            if is_header_name(header) && is_header_value(value) =>
        {
            Some((header.clone(), value.clone()))
        }
        _ => None,
    };
    (values.len() <= MAX_HEADERS)
        .then(|| values.iter().map(pair).collect::<Option<_>>())
        .flatten()
        .ok_or_else(|| frame.invalid(name))
}

// ============================================================================
// The runner's end
// ============================================================================

/// The runner's end of its relay, over the stream its keeper (descriptor 4)
/// or the test build's direct launcher (a unix socket) gives it: one task
/// that owns the `Channel` and reads, one that writes, and a handle every
/// host call and fetch of the runner's subtree goes through.
///
/// The relay has no cancel for a call or a fetch.
/// A host call waits for a place among `MAX_CALLS` before it is signed
/// (`Place`), and holds it until its answer arrives: a caller that stopped
/// waiting before it had one leaves nothing behind, and one that stopped
/// after leaves its call outstanding until the answer, which is then
/// discarded. A fetch past `MAX_FETCHES` open is refused unsent
/// (`Unfetched::Busy`): the service closes the channel for either. A pinned
/// one waits for its connection's places before its pin is asked for
/// (`Relay::connection`), and an attached one, whose connection is CYFR's,
/// for none.
///
/// A fetch's answer is held in its `Inbox` as it arrives, whoever reads it:
/// its head, its body as bytes, never more than the credit the runner
/// granted however the service cuts it, and its end. An attached fetch's
/// frames are opened, and CYFR's refusal of one verified, as they arrive. A
/// fetch whose owner dropped it (`Fetch`) drains: what it held and each
/// piece after is granted back at once, and its end is still recorded. An
/// attached fetch whose answer ended lost or uncertain leaves the channel
/// doubtful until the runner's next subtree, which it is not given: what
/// CYFR did is unknown (`idle`). An attempt's fetches that may or may
/// not have been done are named by `in_doubt` when it closes. A frame the codec refuses is answered with
/// a `close` naming its code; that, the service's own `close`, the stream's
/// end or a failed write closes the relay: every call still waiting is
/// answered as lost, every fetch still open ends `Ended::Closed`, and
/// `closed` says so, which ends the runner; all of it only once what was
/// queued before the close, that `close` among them, is written or a write
/// failed.
#[derive(Clone)]
pub struct Relay {
    commands: tokio::sync::mpsc::UnboundedSender<Command>,
    closed: tokio::sync::watch::Receiver<bool>,
    places: Arc<tokio::sync::Semaphore>,
    guest_places: Arc<tokio::sync::Semaphore>,
    connections: Arc<tokio::sync::Semaphore>,
}

/// How many fetches wait for their connections' places, of one run and of all
/// it called: each counts for the run that asks and for every one that waits
/// for that run, and for no other of the runner's.
#[derive(Debug, Default)]
pub struct Unconnected {
    waits: AtomicUsize,
    caller: Option<Arc<Unconnected>>,
}

impl Unconnected {
    /// That of a run which the run of `caller` called.
    pub fn called_by(caller: &Arc<Unconnected>) -> Self {
        Self {
            waits: AtomicUsize::new(0),
            caller: Some(caller.clone()),
        }
    }

    /// Whether one waits now. A run that keeps answers open leaves fewer
    /// places for those it calls, and where none are left what they ask waits
    /// until its run's time is over.
    pub fn any(&self) -> bool {
        self.waits.load(Ordering::Acquire) > 0
    }

    fn each(&self) -> impl Iterator<Item = &AtomicUsize> {
        std::iter::successors(Some(self), |run| run.caller.as_deref()).map(|run| &run.waits)
    }
}

/// One fetch that waits, until it is dropped.
struct Waits<'a>(&'a Unconnected);

impl<'a> Waits<'a> {
    fn new(run: &'a Unconnected) -> Self {
        for waits in run.each() {
            waits.fetch_add(1, Ordering::AcqRel);
        }
        Self(run)
    }
}

impl Drop for Waits<'_> {
    fn drop(&mut self) {
        for waits in self.0.each() {
            waits.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

/// The places of one fetch's connection (`Relay::connection`), given back as
/// it is dropped.
#[derive(Debug)]
pub struct Connection {
    _places: tokio::sync::OwnedSemaphorePermit,
}

enum Command {
    Bind {
        attempt: String,
        reply: tokio::sync::oneshot::Sender<Result<(), Rebind>>,
    },
    Admit {
        attempt: String,
        reply: tokio::sync::oneshot::Sender<bool>,
    },
    Retire {
        attempt: String,
    },
    Carried {
        reply: tokio::sync::oneshot::Sender<usize>,
    },
    Call {
        attempt: String,
        op: Callback,
        header: String,
        body: Vec<u8>,
        place: crate::host::Place,
        reply: tokio::sync::oneshot::Sender<Option<crate::host::Reached>>,
    },
    Idle {
        reply: tokio::sync::oneshot::Sender<bool>,
    },
    Fetch {
        frame: Box<Outgoing>,
        opener: Option<Box<Opener>>,
        held: Option<Box<dyn std::any::Any + Send + Sync>>,
        reply: tokio::sync::oneshot::Sender<Result<Fetch, Unfetched>>,
    },
    Credit {
        re: u64,
        bytes: u64,
    },
    Abandon {
        re: u64,
    },
    InDoubt {
        attempt: String,
        reply: tokio::sync::oneshot::Sender<Vec<String>>,
    },
}

/// What opens an attached fetch's answer as it arrives: the reader of its
/// frames, sealed for its call id, and the attempt and its keys, under which
/// CYFR's refusal of it is verified.
pub struct Opener {
    frames: Frames<'static>,
    keyed: Keyed,
}

impl Opener {
    /// The opener of the answer to the request `call_id` of the attempt.
    pub fn new(keyed: Keyed, call_id: &str) -> Opener {
        Opener {
            frames: Frames::shared(keyed.keys.clone(), call_id),
            keyed,
        }
    }
}

/// How a fetch ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ended {
    /// Its answer arrived whole.
    Whole,
    /// The service ended it early with this code
    /// (`FETCH_END_CODES`, or a transport's own).
    Code(String),
    /// CYFR refused the attached request before it made it: its refusal,
    /// verified (`read_refusal`).
    Refused { kind: String, message: String },
    /// CYFR refused the attached request `asked`, verified: its question
    /// waits for the person, and the request is made again under its
    /// number once it is answered.
    Asked,
    /// CYFR refused the attached request `line_denied`, verified: the
    /// person said no.
    LineDenied,
    /// An attached answer's `error` frame: CYFR's failure of the request
    /// it made.
    Failed { kind: String, message: String },
    /// CYFR answered an attached request `lost`: what it did is unknown.
    Lost,
    /// An attached answer, or CYFR's refusal of it, that does not read, or
    /// an answer that ended before its own end.
    Unread,
    /// The relay closed before the fetch's end.
    Closed,
}

/// The codes a service ends a fetch with whose connection was never made, so
/// that nothing of its request went out.
const UNCONNECTED_CODES: [&str; 4] = [
    "connect_timeout",
    "econnrefused",
    "ehostunreach",
    "enetunreach",
];

/// Those of a fetch that was answered with more than may be read.
const ANSWERED_CODES: [&str; 2] = ["response_too_large", "response_headers_too_large"];

impl Ended {
    /// Whether it is known what a request did that ended so with no head
    /// before. In doubt is what may have been sent and has no answer: CYFR's
    /// own `error` frame says that its request did not go out or was answered,
    /// and a code says so of a pinned one or leaves it open.
    fn is_known(&self) -> bool {
        match self {
            Ended::Whole | Ended::Failed { .. } => true,
            Ended::Code(code)
                if UNCONNECTED_CODES.contains(&code.as_str())
                    || ANSWERED_CODES.contains(&code.as_str()) =>
            {
                true
            }
            ended => crate::imports::http::nothing_done(ended),
        }
    }
}

/// What the runner holds of one fetch's answer until it is read.
pub struct Inbox {
    head: Option<(u16, Headers)>,
    head_read: bool,
    /// The body arrived and not yet read: at most the credit outstanding,
    /// in a buffer reserved once at the credit so it never moves. What a
    /// take moves down leaves its old places cleared, so the bytes past
    /// its length are clear, and what is written is cleared on drop: the
    /// reservation is never written whole.
    body: Vec<u8>,
    end: Option<Ended>,
    /// The fetch's owner dropped it: what arrives is granted back at once.
    drained: bool,
    opener: Option<Opener>,
    attached: bool,
}

impl Drop for Inbox {
    fn drop(&mut self) {
        self.body.as_mut_slice().zeroize();
    }
}

impl Inbox {
    /// The answer's status, once its head arrived.
    pub fn status(&self) -> Option<u16> {
        self.head.as_ref().map(|(status, _)| *status)
    }

    /// Whether what the request did is not known: none of its answer came,
    /// and it has no end or one that leaves that open.
    fn in_doubt(&self) -> bool {
        self.head.is_none() && !self.end.as_ref().is_some_and(Ended::is_known)
    }
}

/// A fetch's inbox, shared by the relay that fills it and those that read
/// it, and the count of its changes.
struct Shared {
    inbox: std::sync::Mutex<Inbox>,
    changed: tokio::sync::watch::Sender<u64>,
}

impl Shared {
    fn with<T>(&self, change: impl FnOnce(&mut Inbox) -> T) -> T {
        let out = change(&mut self.inbox.lock().expect("a fetch's inbox"));
        self.changed.send_modify(|count| *count += 1);
        out
    }
}

/// What a read of a fetch takes, in order: its head once, then its body,
/// then its end.
pub enum Taken {
    Head { status: u16, headers: Headers },
    Body(Zeroizing<Vec<u8>>),
    End(Ended),
}

/// Why a fetch was not sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unfetched {
    /// `MAX_FETCHES` are open.
    Busy,
    /// A member no frame carries.
    Invalid(Invalid),
    /// The relay is closed, or carries no attempt yet.
    Closed,
}

/// A fetch the runner sent: its inbox, and the credit it grants back as it
/// reads. Dropped before its end, the fetch drains.
pub struct Fetch {
    re: u64,
    shared: Arc<Shared>,
    commands: tokio::sync::mpsc::UnboundedSender<Command>,
}

/// One who watches a fetch's inbox without reading it: what its attempt
/// records of it, whoever reads its answer.
pub struct Watch {
    shared: Arc<Shared>,
    changed: tokio::sync::watch::Receiver<u64>,
}

impl Watch {
    /// The answer's status and end as they stand.
    pub fn now(&self) -> (Option<u16>, Option<Ended>) {
        let inbox = self.shared.inbox.lock().expect("a fetch's inbox");
        (inbox.status(), inbox.end.clone())
    }

    /// Wait for the inbox to change.
    pub async fn changed(&mut self) {
        let _ = self.changed.changed().await;
    }
}

impl Fetch {
    /// The next of the answer as it stands, at most `most` bytes of its
    /// body, without waiting: none when nothing is there yet. A body piece
    /// taken is granted back to the service.
    pub fn try_next(&mut self, most: usize) -> Option<Taken> {
        self.take(most)
    }

    /// A receiver that sees each change of the inbox from now on.
    pub fn changes(&self) -> tokio::sync::watch::Receiver<u64> {
        self.shared.changed.subscribe()
    }

    /// One who watches this fetch's inbox.
    pub fn watch(&self) -> Watch {
        Watch {
            shared: self.shared.clone(),
            changed: self.shared.changed.subscribe(),
        }
    }

    /// The next of the answer, at most `most` bytes of its body at once,
    /// waiting at most `wait` for one; none when nothing arrived. Each body
    /// piece taken is granted back to the service.
    pub async fn next(&mut self, most: usize, wait: std::time::Duration) -> Option<Taken> {
        let mut changed = self.shared.changed.subscribe();
        let until = tokio::time::Instant::now() + wait;
        loop {
            changed.borrow_and_update();
            if let Some(taken) = self.take(most) {
                return Some(taken);
            }
            if tokio::time::timeout_at(until, changed.changed())
                .await
                .is_err()
            {
                return None;
            }
        }
    }

    fn take(&mut self, most: usize) -> Option<Taken> {
        let taken = {
            let mut inbox = self.shared.inbox.lock().expect("a fetch's inbox");
            if !inbox.head_read
                && let Some((status, headers)) = inbox.head.clone()
            {
                inbox.head_read = true;
                return Some(Taken::Head { status, headers });
            }
            if !inbox.body.is_empty() {
                take_front(&mut inbox.body, most).map(Taken::Body)
            } else {
                inbox.end.clone().map(Taken::End)
            }
        };
        if let Some(Taken::Body(body)) = &taken {
            let _ = self.commands.send(Command::Credit {
                re: self.re,
                bytes: body.len() as u64,
            });
        }
        taken
    }
}

// The first `most` bytes of `body`. The bytes after them move down and
// the places they leave are cleared, so the buffer never moves.
fn take_front(body: &mut Vec<u8>, most: usize) -> Option<Zeroizing<Vec<u8>>> {
    let cut = body.len().min(most);
    if cut == 0 {
        return None;
    }
    let taken = Zeroizing::new(body[..cut].to_vec());
    let held = body.len();
    body.copy_within(cut..held, 0);
    body[held - cut..held].zeroize();
    body.truncate(held - cut);
    Some(taken)
}

impl Drop for Fetch {
    fn drop(&mut self) {
        let _ = self.commands.send(Command::Abandon { re: self.re });
    }
}

/// The most bytes one read takes from the stream.
const READ_BYTES: usize = 64 * 1024;

impl Relay {
    /// Start the runner's end on `reader` and `writer`, the stream's two
    /// halves, on the current Tokio runtime.
    pub fn start<R, W>(reader: R, writer: W) -> Relay
    where
        R: tokio::io::AsyncRead + Unpin + Send + 'static,
        W: tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        let (commands, inbox) = tokio::sync::mpsc::unbounded_channel();
        let (closed_tx, closed) = tokio::sync::watch::channel(false);
        let (bytes, outbox) = tokio::sync::mpsc::unbounded_channel::<Zeroizing<Vec<u8>>>();
        let (write_failed_tx, write_failed) = tokio::sync::oneshot::channel::<()>();
        let (written_tx, written) = tokio::sync::oneshot::channel::<()>();
        let places = Arc::new(tokio::sync::Semaphore::new(MAX_CALLS));
        tokio::spawn(write_frames(writer, outbox, write_failed_tx, written_tx));
        tokio::spawn(serve(
            reader,
            inbox,
            commands.clone(),
            bytes,
            (write_failed, written),
            closed_tx,
            places.clone(),
        ));
        Relay {
            commands,
            closed,
            places,
            guest_places: Arc::new(tokio::sync::Semaphore::new(MAX_GUEST_CALLS)),
            connections: Arc::new(tokio::sync::Semaphore::new(CONNECTION_PLACES)),
        }
    }

    /// The places of a pinned fetch's connection, over https or http, once
    /// enough others of the runner's are over; `run` counts it as it waits.
    /// Whoever holds them, as its fetch's entry does until its end, may ask
    /// for a pin and use it.
    pub async fn connection(&self, secured: bool, run: &Unconnected) -> Connection {
        let places = if secured {
            SECURED_PLACES
        } else {
            PLAIN_PLACES
        };
        let waits = Waits::new(run);
        let all = self.connections.clone();
        let taken = all.acquire_many_owned(places as u32).await;
        drop(waits);
        Connection {
            _places: taken.expect("the relay's places are never closed"),
        }
    }

    /// Carry `attempt` alone, for the subtree it roots; refused while the
    /// last subtree's work is outstanding.
    pub async fn bind(&self, attempt: &str) -> Result<(), Rebind> {
        let (reply, answer) = tokio::sync::oneshot::channel();
        let command = Command::Bind {
            attempt: attempt.to_owned(),
            reply,
        };
        if self.commands.send(command).is_err() {
            return Err(Rebind::Busy);
        }
        answer.await.unwrap_or(Err(Rebind::Busy))
    }

    /// Carry `attempt` too, another attempt of the subtree it carries (a
    /// reagent's child); whether it does: never on a relay that carries no
    /// subtree or is closed.
    pub async fn admit(&self, attempt: &str) -> bool {
        let (reply, answer) = tokio::sync::oneshot::channel();
        let command = Command::Admit {
            attempt: attempt.to_owned(),
            reply,
        };
        if self.commands.send(command).is_err() {
            return false;
        }
        answer.await.unwrap_or(false)
    }

    /// Carry `attempt` no longer once nothing of it is outstanding: a
    /// child that ended.
    pub fn retire(&self, attempt: &str) {
        let _ = self.commands.send(Command::Retire {
            attempt: attempt.to_owned(),
        });
    }

    /// How many attempts the relay carries: none once it is closed.
    pub async fn carried(&self) -> usize {
        let (reply, answer) = tokio::sync::oneshot::channel();
        if self.commands.send(Command::Carried { reply }).is_err() {
            return 0;
        }
        answer.await.unwrap_or(0)
    }

    /// Whether nothing is outstanding on the channel and nothing of the
    /// last subtree is in doubt: no call unanswered, no fetch open, and no
    /// attached fetch whose answer ended lost or uncertain.
    pub async fn idle(&self) -> bool {
        let (reply, answer) = tokio::sync::oneshot::channel();
        if self.commands.send(Command::Idle { reply }).is_err() {
            return false;
        }
        answer.await.unwrap_or(false)
    }

    /// Send `frame`, a pinned or an attached fetch, and own it; an attached
    /// fetch's answer is opened by `opener` as it arrives. The fetch's entry
    /// keeps `held` (the permits and room of the run that sent it,
    /// `crate::budget`) until the fetch ends, whether or not its owner still
    /// reads it.
    pub async fn fetch(
        &self,
        frame: Outgoing,
        opener: Option<Opener>,
        held: Option<Box<dyn std::any::Any + Send + Sync>>,
    ) -> Result<Fetch, Unfetched> {
        debug_assert!(matches!(
            frame,
            Outgoing::PinnedFetch { .. } | Outgoing::AttachedFetch { .. }
        ));
        let (reply, answer) = tokio::sync::oneshot::channel();
        let command = Command::Fetch {
            frame: Box::new(frame),
            opener: opener.map(Box::new),
            held,
            reply,
        };
        if self.commands.send(command).is_err() {
            return Err(Unfetched::Closed);
        }
        answer.await.unwrap_or(Err(Unfetched::Closed))
    }

    /// The fetches of `attempt` that may or may not have been done, each by its
    /// call id or, for a pinned one, its pin's id, in the order they were
    /// sent: those that were sent and have no answer, whether or not they have
    /// ended. One whose answer's head has arrived was answered, however much
    /// of its body did. Of those that ended the first `MAX_NAMED` are named.
    /// Asked once, as the attempt closes; none once the relay is closed.
    pub async fn in_doubt(&self, attempt: &str) -> Vec<String> {
        let (reply, answer) = tokio::sync::oneshot::channel();
        let command = Command::InDoubt {
            attempt: attempt.to_owned(),
            reply,
        };
        if self.commands.send(command).is_err() {
            return Vec::new();
        }
        answer.await.unwrap_or_default()
    }

    /// Wait until the relay is closed.
    pub async fn closed(&self) {
        let mut closed = self.closed.clone();
        let _ = closed.wait_for(|closed| *closed).await;
    }

    /// The poster of `attempt`'s host calls through this relay.
    pub fn poster(&self, attempt: &str) -> Poster {
        Poster {
            relay: self.clone(),
            attempt: attempt.to_owned(),
        }
    }
}

/// One attempt's host calls, posted through the relay (`crate::host::Post`).
pub struct Poster {
    relay: Relay,
    attempt: String,
}

impl crate::host::Post for Poster {
    fn place(
        &mut self,
        op: Callback,
    ) -> impl std::future::Future<Output = Option<crate::host::Place>> {
        let places = self.relay.places.clone();
        let guest_places = crate::host::is_guests(op).then(|| self.relay.guest_places.clone());
        async move {
            // A guest's call takes its share's place first, so the places
            // past that share stay the runner's own.
            let mut place = crate::host::Place::default();
            if let Some(guest_places) = guest_places {
                place.hold(guest_places.acquire_owned().await.ok()?);
            }
            place.hold(places.acquire_owned().await.ok()?);
            Some(place)
        }
    }

    fn post(
        &mut self,
        op: Callback,
        header: String,
        body: Vec<u8>,
        place: crate::host::Place,
    ) -> impl std::future::Future<Output = Option<crate::host::Reached>> {
        let (reply, answer) = tokio::sync::oneshot::channel();
        let sent = self
            .relay
            .commands
            .send(Command::Call {
                attempt: self.attempt.clone(),
                op,
                header,
                body,
                place,
                reply,
            })
            .is_ok();
        async move {
            if sent {
                answer.await.ok().flatten()
            } else {
                None
            }
        }
    }
}

/// Write the frames queued on `outbox` in order until the relay's task, its
/// one sender, lets it go as the relay closes, then tell it they are
/// `written`. A write that fails tells the relay's task, which closes, and
/// what is queued after it is dropped unwritten.
async fn write_frames<W>(
    mut writer: W,
    mut outbox: tokio::sync::mpsc::UnboundedReceiver<Zeroizing<Vec<u8>>>,
    failed: tokio::sync::oneshot::Sender<()>,
    written: tokio::sync::oneshot::Sender<()>,
) where
    W: tokio::io::AsyncWrite + Unpin,
{
    use tokio::io::AsyncWriteExt as _;
    let mut failed = Some(failed);
    while let Some(bytes) = outbox.recv().await {
        if failed.is_some()
            && (writer.write_all(&bytes).await.is_err() || writer.flush().await.is_err())
            && let Some(failed) = failed.take()
        {
            let _ = failed.send(());
        }
    }
    let _ = written.send(());
}

/// A fetch as the relay holds it: the attempt it is of and its name, its
/// call id or its pin's id; its inbox; how much of its answer it received
/// and granted back; and what its sender holds until it ends.
struct Owned {
    attempt: String,
    name: String,
    shared: Arc<Shared>,
    received: u64,
    granted: u64,
    /// What came of an attached frame, or of a refusal beside its header, that is
    /// not whole.
    came: Zeroizing<Vec<u8>>,
    header: String,
    /// The fetch's body, longer than one piece, until all of it is sent, and how
    /// much of it is.
    body: Zeroizing<Vec<u8>>,
    sent: usize,
    _held: Option<Box<dyn std::any::Any + Send + Sync>>,
}

/// A host call sent and not yet answered whole: who waits for its answer, what
/// of it came, and the place it holds until then.
struct Waiting {
    came: Option<crate::host::Reached>,
    reply: tokio::sync::oneshot::Sender<Option<crate::host::Reached>>,
    _place: crate::host::Place,
}

/// What the relay's task holds.
struct Serving {
    channel: Option<Channel>,
    root: String,
    waiting: BTreeMap<u64, Waiting>,
    owned: BTreeMap<u64, Owned>,
    /// The fetches of each attempt that ended in doubt, by when they were
    /// sent: the first `MAX_NAMED`.
    ended: BTreeMap<String, BTreeMap<u64, String>>,
    /// An attached fetch of the subtree ended lost or uncertain.
    doubtful: bool,
    commands: tokio::sync::mpsc::UnboundedSender<Command>,
    outbox: tokio::sync::mpsc::UnboundedSender<Zeroizing<Vec<u8>>>,
}

/// Why the relay closes.
struct Ends;

impl Serving {
    fn send(&mut self, bytes: Zeroizing<Vec<u8>>) -> Result<(), Ends> {
        self.outbox.send(bytes).map_err(|_| Ends)
    }

    fn call(
        &mut self,
        attempt: String,
        op: Callback,
        header: String,
        body: Vec<u8>,
        place: crate::host::Place,
        reply: tokio::sync::oneshot::Sender<Option<crate::host::Reached>>,
    ) -> Result<(), Ends> {
        let Some(open) = self.channel.as_mut() else {
            let _ = reply.send(None);
            return Ok(());
        };
        // A caller gone before its call was written leaves nothing to send.
        if reply.is_closed() {
            return Ok(());
        }
        let seq = open.sent;
        let frame = Outgoing::HostCall {
            attempt,
            op,
            header,
            body,
        };
        match open.encode(&frame) {
            Ok(bytes) => {
                self.waiting.insert(
                    seq,
                    Waiting {
                        came: None,
                        reply,
                        _place: place,
                    },
                );
                self.send(bytes)
            }
            Err(_unsent) => {
                let _ = reply.send(None);
                Ok(())
            }
        }
    }

    fn fetch(
        &mut self,
        mut frame: Outgoing,
        opener: Option<Opener>,
        held: Option<Box<dyn std::any::Any + Send + Sync>>,
        reply: tokio::sync::oneshot::Sender<Result<Fetch, Unfetched>>,
    ) -> Result<(), Ends> {
        // A body longer than one piece stays here, and its next piece goes as the
        // service asks for it.
        let mut body = Zeroizing::default();
        if let Outgoing::PinnedFetch {
            body: first, left, ..
        } = &mut frame
            && first.len() > MAX_PIECE_BYTES
        {
            body = Zeroizing::new(std::mem::take(first));
            first.extend_from_slice(&body[..MAX_PIECE_BYTES]);
            *left = body.len() - MAX_PIECE_BYTES;
        }
        let Some(open) = self.channel.as_mut() else {
            let _ = reply.send(Err(Unfetched::Closed));
            return Ok(());
        };
        if open.open_fetches() >= MAX_FETCHES {
            let _ = reply.send(Err(Unfetched::Busy));
            return Ok(());
        }
        let re = open.sent;
        let (attempt, name) = match &frame {
            Outgoing::PinnedFetch { attempt, pin, .. } => (attempt.clone(), pin.clone()),
            Outgoing::AttachedFetch {
                attempt, call_id, ..
            } => (attempt.clone(), call_id.clone()),
            _ => {
                let _ = reply.send(Err(Unfetched::Invalid(Invalid("kind"))));
                return Ok(());
            }
        };
        let bytes = match open.encode(&frame) {
            Ok(bytes) => bytes,
            Err(Unsent::Invalid(invalid)) => {
                let _ = reply.send(Err(Unfetched::Invalid(invalid)));
                return Ok(());
            }
            Err(Unsent::Refused(_)) => {
                let _ = reply.send(Err(Unfetched::Closed));
                return Ok(());
            }
        };
        let attached = matches!(frame, Outgoing::AttachedFetch { .. });
        drop(frame);
        let (changed, _) = tokio::sync::watch::channel(0);
        let shared = Arc::new(Shared {
            inbox: std::sync::Mutex::new(Inbox {
                head: None,
                head_read: false,
                // The most it holds is the credit outstanding: reserved once,
                // so it never moves.
                body: Vec::with_capacity(INITIAL_CREDIT as usize),
                end: None,
                drained: false,
                opener,
                attached,
            }),
            changed,
        });
        self.owned.insert(
            re,
            Owned {
                attempt,
                name,
                shared: shared.clone(),
                received: 0,
                granted: 0,
                came: Zeroizing::default(),
                header: String::new(),
                body,
                sent: MAX_PIECE_BYTES,
                _held: held,
            },
        );
        let fetch = Fetch {
            re,
            shared,
            commands: self.commands.clone(),
        };
        // An owner gone before it heard of its fetch drains it.
        let _ = reply.send(Ok(fetch));
        self.send(bytes)
    }

    // Send the next piece of the body of the fetch `re`, which the service took
    // the last of.
    fn more(&mut self, re: u64) -> Result<(), Ends> {
        let (Some(open), Some(owned)) = (self.channel.as_mut(), self.owned.get_mut(&re)) else {
            return Ok(());
        };
        let rest = owned.body.get(owned.sent..).unwrap_or_default();
        let (piece, rest) = rest.split_at(rest.len().min(MAX_PIECE_BYTES));
        let frame = Outgoing::FetchBody {
            attempt: owned.attempt.clone(),
            re,
            left: rest.len(),
            body: piece.to_vec(),
        };
        owned.sent += piece.len();
        if rest.is_empty() {
            owned.body = Zeroizing::default();
        }
        let bytes = open.encode(&frame).map_err(|_| Ends)?;
        self.send(bytes)
    }

    // Grant back up to `bytes` of what the fetch `re` received and was not
    // granted, in credits of at most `MAX_BODY_BYTES`.
    fn grant(&mut self, re: u64, bytes: u64) -> Result<(), Ends> {
        let (Some(open), Some(owned)) = (self.channel.as_mut(), self.owned.get_mut(&re)) else {
            return Ok(());
        };
        let Some(attempt) = open.fetch_attempt(re).map(str::to_owned) else {
            return Ok(());
        };
        let mut left = bytes.min(owned.received - owned.granted);
        while left > 0 {
            let piece = left.min(MAX_BODY_BYTES as u64);
            let credit = Outgoing::Credit {
                attempt: attempt.clone(),
                re,
                bytes: piece,
            };
            let Ok(frame) = open.encode(&credit) else {
                return Ok(());
            };
            owned.granted += piece;
            left -= piece;
            self.outbox.send(frame).map_err(|_| Ends)?;
        }
        Ok(())
    }

    // The owner of `re` dropped it: it drains. What it held unread is
    // cleared and granted back; its end is still recorded as it comes.
    fn abandon(&mut self, re: u64) -> Result<(), Ends> {
        let Some(owned) = self.owned.get(&re) else {
            return Ok(());
        };
        // What it holds is cleared as far as it was written, and it keeps no
        // buffer while it drains: what arrives is discarded.
        owned.shared.with(|inbox| {
            inbox.drained = true;
            inbox.body.as_mut_slice().zeroize();
            inbox.body = Vec::new();
        });
        let outstanding = owned.received - owned.granted;
        self.grant(re, outstanding)
    }

    // `bytes` of the fetch `re`'s credit arrived, `body` of them its body:
    // held for its reader, or granted back at once when it drains. Every
    // other byte of the frame is granted back at once.
    fn arrived(&mut self, re: u64, bytes: usize, body: Option<&[u8]>) -> Result<(), Ends> {
        let Some(owned) = self.owned.get_mut(&re) else {
            return Ok(());
        };
        owned.received += bytes as u64;
        let held = owned.shared.with(|inbox| match body {
            Some(body) if !inbox.drained && inbox.end.is_none() => {
                inbox.body.extend_from_slice(body);
                body.len()
            }
            _ => 0,
        });
        self.grant(re, (bytes - held) as u64)
    }

    // The attached frame, or the refusal and its header, whose piece came with
    // `left` to come after it, once it is whole.
    fn whole(
        &mut self,
        re: u64,
        header: Option<String>,
        left: usize,
        piece: Vec<u8>,
    ) -> Option<(Zeroizing<Vec<u8>>, String)> {
        let mut piece = Zeroizing::new(piece);
        let owned = self.owned.get_mut(&re)?;
        if let Some(header) = header {
            owned.header = header;
        }
        if owned.came.is_empty() {
            piece.reserve_exact(left);
            owned.came = piece;
        } else {
            owned.came.extend_from_slice(&piece);
        }
        (left == 0).then(|| {
            (
                std::mem::take(&mut owned.came),
                std::mem::take(&mut owned.header),
            )
        })
    }

    // An attached fetch's frame, opened once it is whole.
    fn frame(&mut self, re: u64, frame: Zeroizing<Vec<u8>>) -> Result<(), Ends> {
        let Some(shared) = self.owned.get(&re).map(|owned| owned.shared.clone()) else {
            return Ok(());
        };
        let read = shared.with(|inbox| {
            if inbox.end.is_some() {
                return None;
            }
            let opener = inbox.opener.as_mut()?;
            Some(opener.frames.read(&frame))
        });
        match read {
            Some(Ok(Frame::Head { status, headers })) => {
                shared.with(|inbox| inbox.head = Some((status, Headers(headers))));
                self.arrived(re, frame.len(), None)
            }
            Some(Ok(Frame::Chunk(body))) => {
                self.arrived(re, frame.len(), Some(&Zeroizing::new(body)))
            }
            Some(Ok(Frame::End)) => {
                self.ends(re, Ended::Whole);
                self.arrived(re, frame.len(), None)
            }
            Some(Ok(Frame::Error { kind, message })) => {
                self.ends(re, Ended::Failed { kind, message });
                self.arrived(re, frame.len(), None)
            }
            Some(Err(_unread)) => {
                self.ends(re, Ended::Unread);
                self.arrived(re, frame.len(), None)
            }
            // After its end, or a fetch with no opener: granted back.
            None => self.arrived(re, frame.len(), None),
        }
    }

    // CYFR's refusal of an attached fetch, verified as it arrives.
    fn refusal(&mut self, re: u64, header: &str, body: &[u8]) {
        let Some(shared) = self.owned.get(&re).map(|owned| owned.shared.clone()) else {
            return;
        };
        let ended = shared.with(|inbox| match (&inbox.end, &inbox.opener) {
            (None, Some(opener)) => Some(read_refusal(opener, header, body)),
            _ => None,
        });
        if let Some(ended) = ended {
            self.ends(re, ended);
        }
    }

    // The fetch `re` ended: recorded once, the first end it has.
    fn ends(&mut self, re: u64, ended: Ended) {
        let Some(owned) = self.owned.get(&re) else {
            return;
        };
        let doubtful = owned.shared.with(|inbox| {
            if inbox.end.is_some() {
                return false;
            }
            let doubtful = inbox.attached
                && matches!(&ended, Ended::Lost)
                    | matches!(&ended, Ended::Code(code) if code == "lost" || code == "uncertain");
            inbox.end = Some(ended);
            doubtful
        });
        self.doubtful |= doubtful;
        let in_doubt = owned
            .shared
            .inbox
            .lock()
            .expect("a fetch's inbox")
            .in_doubt();
        if in_doubt {
            let ended = self.ended.entry(owned.attempt.clone()).or_default();
            if ended.len() < MAX_NAMED {
                ended.insert(re, owned.name.clone());
            }
        }
    }

    // The names of `attempt`'s fetches in doubt, those that have ended and
    // those that have not in one reading, in the order they were sent.
    fn in_doubt(&mut self, attempt: &str) -> Vec<String> {
        let mut named = self.ended.remove(attempt).unwrap_or_default();
        named.extend(self.owned.iter().filter_map(|(re, owned)| {
            let inbox = owned.shared.inbox.lock().expect("a fetch's inbox");
            (owned.attempt == attempt && inbox.in_doubt()).then(|| (*re, owned.name.clone()))
        }));
        named.into_values().collect()
    }

    // The service's end of the fetch `re`: its code, or none for an answer
    // sent whole, which an attached answer short of its own end is not.
    fn fetch_end(&mut self, re: u64, error: Option<String>) {
        let short = self.owned.get(&re).is_some_and(|owned| {
            let inbox = owned.shared.inbox.lock().expect("a fetch's inbox");
            inbox.attached && inbox.end.is_none()
        });
        let ended = match error {
            Some(code) => Ended::Code(code),
            None if short => Ended::Unread,
            None => Ended::Whole,
        };
        self.ends(re, ended);
        self.owned.remove(&re);
    }

    // The frames decoded from the service, in order; whether the service
    // closed the channel.
    fn received(&mut self, frames: Vec<Incoming>) -> Result<bool, Ends> {
        for frame in frames {
            match frame {
                Incoming::HostAnswer {
                    re,
                    status,
                    left,
                    mut body,
                    ..
                } => {
                    let Some(waiting) = self.waiting.get_mut(&re) else {
                        continue;
                    };
                    let is_over = status.is_none() && body.is_empty();
                    if let Some(status) = status {
                        // Reserved whole, within what its call's place holds.
                        body.reserve_exact(left);
                        waiting.came = Some(crate::host::Reached { status, body });
                    } else if let Some(came) = waiting.came.as_mut() {
                        came.body.append(&mut body);
                    }
                    // Its last piece frees its call's place.
                    if left == 0
                        && let Some(waiting) = self.waiting.remove(&re)
                    {
                        let whole = waiting.came.filter(|_| !is_over);
                        let _ = waiting.reply.send(whole);
                    }
                }
                Incoming::FetchChunk {
                    re,
                    status,
                    headers,
                    body,
                    ..
                } => {
                    let body = Zeroizing::new(body);
                    if let (Some(status), Some(headers), Some(owned)) =
                        (status, headers, self.owned.get(&re))
                    {
                        owned
                            .shared
                            .with(|inbox| inbox.head = Some((status, Headers(headers))));
                    }
                    self.arrived(re, body.len(), Some(&body))?;
                }
                Incoming::AttachedFrame {
                    re, left, frame, ..
                } => {
                    if let Some((frame, _)) = self.whole(re, None, left, frame) {
                        self.frame(re, frame)?;
                    }
                }
                Incoming::AttachedRefusal {
                    re,
                    header,
                    left,
                    body,
                    ..
                } => {
                    if let Some((body, header)) = self.whole(re, header, left, body) {
                        self.refusal(re, &header, &body);
                    }
                }
                Incoming::FetchMore { re, .. } => self.more(re)?,
                Incoming::FetchEnd { re, error, .. } => self.fetch_end(re, error),
                Incoming::Close { .. } => return Ok(true),
            }
        }
        Ok(false)
    }
}

/// CYFR's refusal of the attached fetch `opener` opens, once it is whole:
/// taken only as the answer to the call this fetch's attempt posted, its
/// header verified under the attempt's call key within its window and
/// naming the attempt, its answer opened as that call's, and a guest error,
/// or its refusal by the request's number `asked` or `line_denied`,
/// naming the fetch's call id. CYFR's `lost` leaves what it did unknown;
/// anything else does not read.
pub fn read_refusal(opener: &Opener, header: &str, body: &[u8]) -> Ended {
    let Keyed { attempt, keys } = &opener.keyed;
    let Ok(fields) = CallFields::verify_under(&keys.call, header, now_ms()) else {
        return Ended::Unread;
    };
    if fields.attempt != *attempt {
        return Ended::Unread;
    }
    let Some(plain) = crate::host::opened(keys, &fields, body) else {
        return Ended::Unread;
    };
    let named = || {
        parse(&plain).and_then(|answer| {
            answer
                .value()
                .get("call_id")
                .and_then(Value::as_str)
                .map(str::to_owned)
        })
    };
    let ended = match crate::host::answered(Callback::AttachedFetch, plain.clone()) {
        Ok(crate::host::Reading::GuestError { kind, message, .. }) => Ended::Refused {
            kind: kind.to_string(),
            message: message.to_string(),
        },
        Ok(crate::host::Reading::Line {
            refusal: "asked", ..
        }) => Ended::Asked,
        Ok(crate::host::Reading::Line {
            refusal: "line_denied",
            ..
        }) => Ended::LineDenied,
        Ok(crate::host::Reading::Refused("lost")) => return Ended::Lost,
        _ => return Ended::Unread,
    };
    if named().as_deref() == Some(opener.frames.call_id()) {
        ended
    } else {
        Ended::Unread
    }
}

async fn serve<R>(
    mut reader: R,
    mut inbox: tokio::sync::mpsc::UnboundedReceiver<Command>,
    commands: tokio::sync::mpsc::UnboundedSender<Command>,
    outbox: tokio::sync::mpsc::UnboundedSender<Zeroizing<Vec<u8>>>,
    (mut write_failed, written): (
        tokio::sync::oneshot::Receiver<()>,
        tokio::sync::oneshot::Receiver<()>,
    ),
    closed: tokio::sync::watch::Sender<bool>,
    places: Arc<tokio::sync::Semaphore>,
) where
    R: tokio::io::AsyncRead + Unpin,
{
    use tokio::io::AsyncReadExt as _;
    let mut serving = Serving {
        channel: None,
        root: String::new(),
        waiting: BTreeMap::new(),
        owned: BTreeMap::new(),
        ended: BTreeMap::new(),
        doubtful: false,
        commands,
        outbox,
    };
    // What arrives is a fetch's answer as well as CYFR's sealed ones: the
    // buffer is reserved once for the largest frame and a read beside it,
    // so it never moves, and the room a decoded frame leaves is cleared.
    let mut buffer = Reading::new();
    loop {
        tokio::select! {
            command = inbox.recv() => {
                let Some(command) = command else { break };
                let done = match command {
                    Command::Bind { attempt, reply } => {
                        let bound = if serving.doubtful {
                            Err(Rebind::Busy)
                        } else {
                            match serving.channel.as_mut() {
                                None => Channel::new(&attempt)
                                    .map(|opened| serving.channel = Some(opened))
                                    .map_err(Rebind::Invalid),
                                Some(open) => open.rebind(&attempt),
                            }
                        };
                        if bound.is_ok() {
                            serving.root = attempt;
                        }
                        let _ = reply.send(bound);
                        Ok(())
                    }
                    Command::Admit { attempt, reply } => {
                        let admitted = serving
                            .channel
                            .as_mut()
                            .is_some_and(|open| open.admit(&attempt).is_ok());
                        let _ = reply.send(admitted);
                        Ok(())
                    }
                    Command::Retire { attempt } => {
                        serving.ended.remove(&attempt);
                        if let Some(open) = serving.channel.as_mut() {
                            open.retire(&attempt);
                        }
                        Ok(())
                    }
                    Command::Carried { reply } => {
                        let _ = reply.send(serving.channel.as_ref().map_or(0, Channel::carried));
                        Ok(())
                    }
                    Command::Idle { reply } => {
                        let idle = !serving.doubtful
                            && serving.channel.as_ref().is_none_or(Channel::idle);
                        let _ = reply.send(idle);
                        Ok(())
                    }
                    Command::Call { attempt, op, header, body, place, reply } => {
                        serving.call(attempt, op, header, body, place, reply)
                    }
                    Command::Fetch { frame, opener, held, reply } => {
                        serving.fetch(*frame, opener.map(|opener| *opener), held, reply)
                    }
                    Command::Credit { re, bytes } => serving.grant(re, bytes),
                    Command::Abandon { re } => serving.abandon(re),
                    Command::InDoubt { attempt, reply } => {
                        let _ = reply.send(serving.in_doubt(&attempt));
                        Ok(())
                    }
                };
                if done.is_err() {
                    break;
                }
            }
            read = reader.read(buffer.room()) => {
                let read = match read {
                    Ok(0) | Err(_) => break,
                    Ok(read) => read,
                };
                buffer.took(read);
                let Some(open) = serving.channel.as_mut() else {
                    // Nothing is sent to a runner before its first
                    // assignment binds the channel.
                    break;
                };
                match open.decode(buffer.held()) {
                    Ok((frames, used)) => {
                        buffer.consume(used);
                        match serving.received(frames) {
                            Ok(false) => {}
                            Ok(true) | Err(Ends) => break,
                        }
                    }
                    Err(refusal) => {
                        let close = Outgoing::Close {
                            attempt: serving.root.clone(),
                            reason: refusal.close_code().to_owned(),
                        };
                        if let Ok(bytes) = open.encode(&close) {
                            let _ = serving.outbox.send(bytes);
                        }
                        break;
                    }
                }
            }
            _ = &mut write_failed => break,
        }
    }
    // No call takes a place again.
    places.close();
    drop(buffer);
    // What was queued before the close, a refused frame's `close` among
    // them, is written before anything hears the relay closed, whose
    // hearing may end the runner: the frames' one sender goes, and the
    // writer writes the rest, or drops it after a failed write, and says so
    // (`write_frames`). The wait for the service to read is not bounded, as
    // the control channel's `exit` line's is not (`crate::control::Writer`):
    // a service that goes away fails the write.
    let Serving {
        waiting,
        owned,
        outbox,
        ..
    } = serving;
    drop(outbox);
    let _ = written.await;
    // Every call still waiting hears that no answer will come, and every
    // fetch still open that it has ended.
    for (_seq, waiting) in waiting {
        let _ = waiting.reply.send(None);
    }
    for (_re, owned) in owned {
        owned.shared.with(|inbox| {
            if inbox.end.is_none() {
                inbox.end = Some(Ended::Closed);
            }
        });
    }
    let _ = closed.send(true);
    // Commands sent after the close are answered as the closed relay's.
    inbox.close();
    while let Some(command) = inbox.recv().await {
        match command {
            Command::Bind { reply, .. } => {
                let _ = reply.send(Err(Rebind::Busy));
            }
            Command::Idle { reply } | Command::Admit { reply, .. } => {
                let _ = reply.send(false);
            }
            Command::Carried { reply } => {
                let _ = reply.send(0);
            }
            Command::Retire { .. } => {}
            Command::Call { reply, .. } => {
                let _ = reply.send(None);
            }
            Command::Fetch { reply, .. } => {
                let _ = reply.send(Err(Unfetched::Closed));
            }
            Command::InDoubt { reply, .. } => {
                let _ = reply.send(Vec::new());
            }
            Command::Credit { .. } | Command::Abandon { .. } => {}
        }
    }
}

/// The relay's read buffer: reserved once for the largest frame and one
/// read beside it, so it never moves; a decoded frame's room is cleared as
/// the bytes after it move down, and what is still written is cleared when
/// it is dropped.
struct Reading {
    bytes: Vec<u8>,
    /// How many bytes at its head hold what was read and not yet decoded.
    held: usize,
}

impl Reading {
    fn new() -> Reading {
        Reading {
            bytes: Vec::with_capacity(4 + MAX_FRAME_BYTES + READ_BYTES),
            held: 0,
        }
    }

    // Room for one read after what is held, written in place.
    fn room(&mut self) -> &mut [u8] {
        let end = self.held + READ_BYTES;
        if self.bytes.len() < end {
            self.bytes.resize(end, 0);
        }
        &mut self.bytes[self.held..end]
    }

    fn took(&mut self, read: usize) {
        self.held += read;
    }

    fn held(&self) -> &[u8] {
        &self.bytes[..self.held]
    }

    // The first `used` held bytes are decoded: the rest move down, and the
    // places they leave are cleared.
    fn consume(&mut self, used: usize) {
        self.bytes.copy_within(used..self.held, 0);
        let left = self.held - used;
        self.bytes[left..self.held].zeroize();
        self.held = left;
    }
}

impl Drop for Reading {
    fn drop(&mut self) {
        self.bytes.as_mut_slice().zeroize();
    }
}
