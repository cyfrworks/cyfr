// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The control channel between a runner and its worker service, on the
//! runner's descriptor 3, and the environment a runner starts with.
//!
//! A frame is one JSON object on one line, ending in a newline, of at most
//! `MAX_LINE_BYTES` before it: `v` (2), `type`, then the type's fields in
//! order, always all of them and nothing else. The service sends `assign`,
//! `cancel_child` and `vouched`; the runner sends `child`, `recipient`,
//! `complete` and `exit`.
//! `decode` answers the message or the first refusal, in this order: the
//! line's length, one JSON object, the version, the type, an unknown
//! member (the first by name), then each field in order, missing, of
//! another JSON type, outside its shape or over its bound
//! (`crate::fields`). JSON is read as
//! `crate::wire::parse` reads it, and the line's strings, the token and the
//! keys' hex among them, are cleared once it is read.
//! `contracts/vectors/runner_control.json` holds every frame and refusal.
//!
//! The runner's two ends of the channel (`Lines`, `Writer`) read and write
//! its lines over the stream they are given, beside these codecs, which do
//! no I/O.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::sync::Arc;

use prima::b64;
use prima::json::MAX_SAFE_INTEGER;
use prima::locus::worker::{Attempt, AttemptKeys, Token};
use prima::mac::{Key, is_value, key_from_lower_hex, key_to_hex};
use serde_json::Value;
use zeroize::{Zeroize as _, Zeroizing};

use crate::fields::{Fault, Fields};
use crate::host::Keyed;
use crate::recipient::{is_public_key, is_signature};
use crate::wire::{Integer, integer, is_text, json_string, parse};

/// The protocol version every frame carries as `v`.
pub const VERSION: u64 = 2;

/// The most bytes a frame's line spans, its newline excluded.
pub const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;

/// The most input bytes an `assign` carries, decoded: the platform
/// ceiling on an execution's input.
pub const MAX_INPUT_BYTES: usize = 10_485_760;

/// The most attempts an `exit` lists as open.
pub const MAX_OPEN: usize = 1024;

/// A message on the channel. An `assign`'s token, input and keys are
/// cleared when it is dropped, and its `Debug` prints none of them.
#[derive(Clone)]
pub enum Message {
    /// Run this subtree: its signed assignment, its input and the attempt's
    /// opened keys.
    Assign {
        assignment: Token,
        input: Zeroizing<Vec<u8>>,
        keyed: Keyed,
    },
    /// End the child `execution_id` of the runner's subtree.
    CancelChild { execution_id: String },
    /// The Locus's word for the key a `recipient` named: its signature that it
    /// is that attempt's, in base64url.
    Vouched {
        execution_id: String,
        attempt: String,
        signature: String,
    },
    /// The runner started the child `execution_id`, whose attempt is `attempt`.
    Child {
        execution_id: String,
        attempt: String,
    },
    /// The public half of the key pair the runner drew for an attempt it runs
    /// (`crate::recipient`), in base64url: the service answers it `vouched`.
    Recipient {
        execution_id: String,
        attempt: String,
        public_key: String,
    },
    /// The subtree rooted at `execution_id` is closed; `clean` says every
    /// reagent call returned on its own.
    Complete { execution_id: String, clean: bool },
    /// The runner ends, still holding the attempts in `open`.
    Exit { runner: String, open: Vec<String> },
}

impl std::fmt::Debug for Message {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Message::Assign { keyed, .. } => f
                .debug_struct("Assign")
                .field("keyed", keyed)
                .finish_non_exhaustive(),
            Message::CancelChild { execution_id } => f
                .debug_struct("CancelChild")
                .field("execution_id", execution_id)
                .finish(),
            Message::Vouched {
                execution_id,
                attempt,
                ..
            } => f
                .debug_struct("Vouched")
                .field("execution_id", execution_id)
                .field("attempt", attempt)
                .finish_non_exhaustive(),
            Message::Recipient {
                execution_id,
                attempt,
                public_key,
            } => f
                .debug_struct("Recipient")
                .field("execution_id", execution_id)
                .field("attempt", attempt)
                .field("public_key", public_key)
                .finish(),
            Message::Child {
                execution_id,
                attempt,
            } => f
                .debug_struct("Child")
                .field("execution_id", execution_id)
                .field("attempt", attempt)
                .finish(),
            Message::Complete {
                execution_id,
                clean,
            } => f
                .debug_struct("Complete")
                .field("execution_id", execution_id)
                .field("clean", clean)
                .finish(),
            Message::Exit { runner, open } => f
                .debug_struct("Exit")
                .field("runner", runner)
                .field("open", open)
                .finish(),
        }
    }
}

/// Why a line is not a frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refusal {
    OversizeLine,
    Malformed,
    BadVersion,
    UnknownType,
    UnknownField(String),
    MissingField(String),
    WrongType(String),
    InvalidField(String),
    Oversize(String),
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

/// A message that holds a value no line carries: the member's path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invalid(pub &'static str);

/// The fields of the attempt an attempt's keys are bound to, in order.
const ATTEMPT_FIELDS: [&str; 6] = [
    "athanor_id",
    "execution_id",
    "attempt",
    "fence",
    "generation",
    "service",
];

/// Every type's wire name and its fields, in wire order.
const TYPES: [(&str, &[&str]); 7] = [
    ("assign", &["assignment", "input", "keys"]),
    ("cancel_child", &["execution_id"]),
    ("vouched", &["execution_id", "attempt", "signature"]),
    ("child", &["execution_id", "attempt"]),
    ("recipient", &["execution_id", "attempt", "public_key"]),
    ("complete", &["execution_id", "clean"]),
    ("exit", &["runner", "open"]),
];

impl Message {
    /// The message's type, as its line spells it.
    pub fn type_name(&self) -> &'static str {
        match self {
            Message::Assign { .. } => "assign",
            Message::CancelChild { .. } => "cancel_child",
            Message::Vouched { .. } => "vouched",
            Message::Child { .. } => "child",
            Message::Recipient { .. } => "recipient",
            Message::Complete { .. } => "complete",
            Message::Exit { .. } => "exit",
        }
    }
}

/// A member as a line writes it: its name, and its value's JSON.
fn member(name: &str, value: &str) -> String {
    format!("\"{name}\":{value}")
}

/// A member that is a text `is` finds its field's.
fn text(name: &'static str, value: &str, is: impl Fn(&str) -> bool) -> Result<String, Invalid> {
    is(value)
        .then(|| member(name, &json_string(value)))
        .ok_or(Invalid(name))
}

fn id(name: &'static str, value: &str) -> Result<String, Invalid> {
    text(name, value, is_value)
}

/// The line for `message`, its newline included. A value `decode` would
/// refuse is `Invalid`, naming its member.
///
/// An `assign` is the service's to write and a runner never does: its line,
/// and what it is put together from, hold plain copies of the token and of the
/// keys' hex.
pub fn encode(message: &Message) -> Result<Vec<u8>, Invalid> {
    let members = match message {
        Message::Assign {
            assignment,
            input,
            keyed,
        } => {
            let token = text("assignment", assignment.as_str(), is_text)?;
            if input.len() > MAX_INPUT_BYTES {
                return Err(Invalid("input"));
            }
            let input = member("input", &json_string(&b64::encode(input)));
            vec![token, input, member("keys", &keys_text(keyed)?)]
        }
        Message::CancelChild { execution_id } => vec![id("execution_id", execution_id)?],
        Message::Vouched {
            execution_id,
            attempt,
            signature,
        } => vec![
            id("execution_id", execution_id)?,
            id("attempt", attempt)?,
            text("signature", signature, is_signature)?,
        ],
        Message::Recipient {
            execution_id,
            attempt,
            public_key,
        } => vec![
            id("execution_id", execution_id)?,
            id("attempt", attempt)?,
            text("public_key", public_key, is_public_key)?,
        ],
        Message::Child {
            execution_id,
            attempt,
        } => vec![id("execution_id", execution_id)?, id("attempt", attempt)?],
        Message::Complete {
            execution_id,
            clean,
        } => vec![
            id("execution_id", execution_id)?,
            member("clean", &clean.to_string()),
        ],
        Message::Exit { runner, open } => {
            let runner = id("runner", runner)?;
            if open.len() > MAX_OPEN || !open.iter().all(|attempt| is_value(attempt)) {
                return Err(Invalid("open"));
            }
            let open: Vec<_> = open.iter().map(|it| json_string(it).to_string()).collect();
            vec![runner, member("open", &format!("[{}]", open.join(",")))]
        }
    };
    let name = message.type_name();
    let mut line = format!("{{\"v\":{VERSION},\"type\":\"{name}\"").into_bytes();
    for member in members {
        line.push(b',');
        line.extend_from_slice(member.as_bytes());
    }
    line.extend_from_slice(b"}\n");
    Ok(line)
}

// An attempt and its two keys, as an `assign` writes them.
fn keys_text(keyed: &Keyed) -> Result<String, Invalid> {
    let Attempt {
        athanor_id,
        execution_id,
        attempt,
        fence,
        generation,
        service,
    } = &keyed.attempt;
    for (value, name) in [
        (athanor_id, "keys.attempt.athanor_id"),
        (execution_id, "keys.attempt.execution_id"),
        (attempt, "keys.attempt.attempt"),
        (service, "keys.attempt.service"),
    ] {
        id(name, value)?;
    }
    within_integer(*fence, "keys.attempt.fence")?;
    within_integer(*generation, "keys.attempt.generation")?;
    let of = [
        id("athanor_id", athanor_id)?,
        id("execution_id", execution_id)?,
        id("attempt", attempt)?,
        member("fence", &fence.to_string()),
        member("generation", &generation.to_string()),
        id("service", service)?,
    ]
    .join(",");
    let key = |name, key: &Key| member(name, &json_string(&key_to_hex(key)));
    let (call, seal) = (&keyed.keys.call, &keyed.keys.seal);
    Ok(format!(
        "{{\"attempt\":{{{of}}},{},{}}}",
        key("call", call),
        key("seal", seal)
    ))
}

fn within_integer(value: u64, name: &'static str) -> Result<(), Invalid> {
    if value <= MAX_SAFE_INTEGER {
        Ok(())
    } else {
        Err(Invalid(name))
    }
}

/// The message one line carries, with or without the newline that ends
/// it, or the first reason it is not a frame.
pub fn decode(line: &[u8]) -> Result<Message, Refusal> {
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    if line.len() > MAX_LINE_BYTES {
        return Err(Refusal::OversizeLine);
    }
    // The parsed line's strings, the token and the keys' hex among them,
    // are cleared when it is dropped.
    let json = parse(line).ok_or(Refusal::Malformed)?;
    let Value::Object(object) = json.value() else {
        return Err(Refusal::Malformed);
    };
    if object.get("v").and_then(integer) != Some(Integer::Whole(VERSION)) {
        return Err(Refusal::BadVersion);
    }
    let Some((name, fields)) = object
        .get("type")
        .and_then(Value::as_str)
        .and_then(|name| TYPES.iter().find(|(known, _)| *known == name))
    else {
        return Err(Refusal::UnknownType);
    };
    let reader = Fields::of(object);
    reader.only(&[&["v", "type"], *fields].concat())?;
    match *name {
        "assign" => Ok(Message::Assign {
            assignment: Token::from_wire(reader.that("assignment", is_text)?),
            input: input(&reader)?,
            keyed: keyed(&reader.object("keys")?)?,
        }),
        "cancel_child" => Ok(Message::CancelChild {
            execution_id: reader.id("execution_id")?,
        }),
        "vouched" => Ok(Message::Vouched {
            execution_id: reader.id("execution_id")?,
            attempt: reader.id("attempt")?,
            signature: reader.that("signature", is_signature)?,
        }),
        "child" => Ok(Message::Child {
            execution_id: reader.id("execution_id")?,
            attempt: reader.id("attempt")?,
        }),
        "recipient" => Ok(Message::Recipient {
            execution_id: reader.id("execution_id")?,
            attempt: reader.id("attempt")?,
            public_key: reader.that("public_key", is_public_key)?,
        }),
        "complete" => Ok(Message::Complete {
            execution_id: reader.id("execution_id")?,
            clean: reader.boolean("clean")?,
        }),
        _exit => Ok(Message::Exit {
            runner: reader.id("runner")?,
            open: open(&reader)?,
        }),
    }
}

// An `assign`'s input. Base64 grows bytes by a third, so a text longer than the
// largest input's is refused before it is decoded.
fn input(frame: &Fields<'_>) -> Result<Zeroizing<Vec<u8>>, Refusal> {
    const FIELD: &str = "input";
    let value = frame.string(FIELD)?;
    if value.len() > b64::encoded_len(MAX_INPUT_BYTES) {
        return Err(Refusal::Oversize(frame.name(FIELD)));
    }
    // Held for wiping from the moment it is decoded, refused or not.
    let bytes = b64::decode_carried(value).ok_or_else(|| frame.invalid(FIELD))?;
    let bytes = Zeroizing::new(bytes);
    if bytes.len() > MAX_INPUT_BYTES {
        return Err(Refusal::Oversize(frame.name(FIELD)));
    }
    Ok(bytes)
}

// The attempt and the two keys an `assign` carries.
fn keyed(keys: &Fields<'_>) -> Result<Keyed, Refusal> {
    keys.only(&["attempt", "call", "seal"])?;
    let attempt = keys.object("attempt")?;
    attempt.only(&ATTEMPT_FIELDS)?;
    let integer = |field| attempt.integer(field, 0..=MAX_SAFE_INTEGER);
    let attempt = Attempt {
        athanor_id: attempt.id("athanor_id")?,
        execution_id: attempt.id("execution_id")?,
        attempt: attempt.id("attempt")?,
        fence: integer("fence")?,
        generation: integer("generation")?,
        service: attempt.id("service")?,
    };
    let key = |field| {
        let digits = keys.string(field)?;
        key_from_lower_hex(digits).ok_or_else(|| keys.invalid(field))
    };
    let keys = AttemptKeys {
        call: key("call")?,
        seal: key("seal")?,
    };
    Ok(Keyed {
        attempt,
        keys: Arc::new(keys),
    })
}

// The attempts an `exit` lists.
fn open(frame: &Fields<'_>) -> Result<Vec<String>, Refusal> {
    const FIELD: &str = "open";
    let values = frame.list(FIELD)?;
    if values.len() > MAX_OPEN {
        return Err(Refusal::Oversize(frame.name(FIELD)));
    }
    let attempts = values.iter().map(|value| match value.as_str() {
        Some(attempt) if is_value(attempt) => Ok(attempt.to_owned()),
        _ => Err(frame.invalid(FIELD).into()),
    });
    attempts.collect()
}

// ============================================================================
// The environment
// ============================================================================

/// The id the runner presents in its host calls.
pub const RUNNER_ID: &str = "RUNTIME_RUNNER_ID";
/// The worker service it presents from.
pub const SERVICE_ID: &str = "RUNTIME_SERVICE_ID";
/// The boot of that worker service.
pub const BOOT_ID: &str = "RUNTIME_BOOT_ID";
/// The descriptor of the control channel: 3 when unset, 0 for standard
/// input and output.
pub const CONTROL_FD: &str = "RUNTIME_CONTROL_FD";
/// The unix socket the test build's direct launcher names for the relay,
/// in place of descriptor 4.
pub const RELAY_SOCKET: &str = "RUNTIME_RELAY_SOCKET";

/// The control descriptor when its variable is unset.
pub const DEFAULT_CONTROL_FD: u32 = 3;
/// The relay's descriptor when no socket is named.
pub const RELAY_FD: u32 = 4;

/// Where a runner's relay is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Relay {
    Fd(u32),
    Socket(String),
}

/// What a runner reads from its environment: who it is and where its two
/// channels are.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Environment {
    pub runner_id: String,
    pub service_id: String,
    pub boot: String,
    pub control_fd: u32,
    pub relay: Relay,
}

/// Why an environment does not start a runner, and the variable it names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EnvironmentRefusal {
    Missing(&'static str),
    Malformed(&'static str),
}

impl std::fmt::Display for EnvironmentRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            EnvironmentRefusal::Missing(name) => write!(f, "{name} is not set"),
            EnvironmentRefusal::Malformed(name) => write!(f, "{name} is malformed"),
        }
    }
}

impl Environment {
    /// The runner an environment names, or the first refusal: the runner
    /// id, then the service, the boot, the control descriptor and the relay
    /// socket. A name it does not read is
    /// ignored; a value that is no text is malformed.
    pub fn read(
        variables: impl IntoIterator<Item = (OsString, OsString)>,
    ) -> Result<Self, EnvironmentRefusal> {
        let variables: BTreeMap<OsString, OsString> = variables.into_iter().collect();
        let get = |name: &'static str| match variables.get(&OsString::from(name)) {
            None => Ok(None),
            Some(value) => value
                .to_str()
                .map(Some)
                .ok_or(EnvironmentRefusal::Malformed(name)),
        };
        let required = |name: &'static str| get(name)?.ok_or(EnvironmentRefusal::Missing(name));
        let identifier = |name: &'static str| {
            let value = required(name)?;
            if is_value(value) {
                Ok(value.to_owned())
            } else {
                Err(EnvironmentRefusal::Malformed(name))
            }
        };
        let runner_id = identifier(RUNNER_ID)?;
        let service_id = identifier(SERVICE_ID)?;
        if !is_service_id(&service_id) {
            return Err(EnvironmentRefusal::Malformed(SERVICE_ID));
        }
        let boot = identifier(BOOT_ID)?;
        let control_fd = match get(CONTROL_FD)? {
            None => DEFAULT_CONTROL_FD,
            // A decimal with its sign, `-0` among them, that is no
            // descriptor below zero.
            Some(value) => value
                .parse::<i64>()
                .ok()
                .and_then(|fd| u32::try_from(fd).ok())
                .ok_or(EnvironmentRefusal::Malformed(CONTROL_FD))?,
        };
        let relay = match get(RELAY_SOCKET)? {
            None => Relay::Fd(RELAY_FD),
            Some(path) if is_normal_absolute(path) => Relay::Socket(path.to_owned()),
            Some(_path) => return Err(EnvironmentRefusal::Malformed(RELAY_SOCKET)),
        };
        Ok(Environment {
            runner_id,
            service_id,
            boot,
            control_fd,
            relay,
        })
    }
}

/// A worker service's id: `wrk_` and 1 to 64 letters, digits, `_` or `-`.
fn is_service_id(text: &str) -> bool {
    text.strip_prefix("wrk_").is_some_and(|rest| {
        (1..=64).contains(&rest.len())
            && rest
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    })
}

/// An absolute path that names itself: no empty, `.` or `..` step, and no
/// trailing slash but the root's.
fn is_normal_absolute(path: &str) -> bool {
    match path.strip_prefix('/') {
        Some("") => true,
        Some(rest) => rest
            .split('/')
            .all(|step| !step.is_empty() && step != "." && step != ".."),
        None => false,
    }
}

// ============================================================================
// The runner's end
// ============================================================================

/// What the runner reads from its control channel next.
#[derive(Debug)]
pub enum Received {
    /// A frame.
    Message(Message),
    /// A line that is not a frame, and why: ignored, and logged by its
    /// refusal alone.
    Refused(Refusal),
    /// A line past `MAX_LINE_BYTES` before its newline: the runner ends.
    Oversize,
    /// The channel's end.
    Closed,
}

/// The most bytes one read takes from the control channel.
const READ_BYTES: usize = 64 * 1024;

/// The runner's reading end of its control channel: lines from `reader`,
/// each decoded as it ends. `next` keeps what it has read between calls,
/// so a caller may stop waiting on it and call it again.
///
/// An `assign` line carries the token and the attempt's keys, so nothing
/// of a line outlives its reading: the read chunk is cleared once its
/// bytes are taken, and the buffer, reserved once for the longest line so
/// it never moves, has the room a taken line leaves cleared.
pub struct Lines<R> {
    reader: R,
    buffer: Vec<u8>,
    chunk: Vec<u8>,
    closed: bool,
}

impl<R> Drop for Lines<R> {
    // What is still written is cleared: the buffer's unread bytes (the
    // room a taken line left is cleared already) and the chunk. Clearing
    // the whole reservation would write every page of it.
    fn drop(&mut self) {
        self.buffer.as_mut_slice().zeroize();
        self.chunk.as_mut_slice().zeroize();
    }
}

impl<R: tokio::io::AsyncRead + Unpin> Lines<R> {
    pub fn new(reader: R) -> Self {
        Lines {
            reader,
            buffer: Vec::with_capacity(MAX_LINE_BYTES + 1 + READ_BYTES),
            chunk: vec![0u8; READ_BYTES],
            closed: false,
        }
    }

    /// The next line's message, refusal, overflow or the channel's end. A
    /// line past `MAX_LINE_BYTES` is an overflow however it arrived.
    pub async fn next(&mut self) -> Received {
        use tokio::io::AsyncReadExt as _;
        loop {
            if let Some(end) = self.buffer.iter().position(|byte| *byte == b'\n') {
                if end > MAX_LINE_BYTES {
                    return Received::Oversize;
                }
                let held = self.buffer.len();
                let line: Zeroizing<Vec<u8>> = Zeroizing::new(self.buffer.drain(..=end).collect());
                // The bytes moved down leave their old places behind.
                let left = self.buffer.len();
                self.buffer.resize(held, 0);
                self.buffer[left..].zeroize();
                self.buffer.truncate(left);
                return match decode(&line) {
                    Ok(message) => Received::Message(message),
                    Err(refusal) => Received::Refused(refusal),
                };
            }
            if self.buffer.len() > MAX_LINE_BYTES {
                return Received::Oversize;
            }
            if self.closed {
                return Received::Closed;
            }
            match self.reader.read(&mut self.chunk).await {
                Ok(0) | Err(_) => self.closed = true,
                Ok(read) => {
                    self.buffer.extend_from_slice(&self.chunk[..read]);
                    self.chunk[..read].zeroize();
                }
            }
        }
    }
}

/// How many lines the runner's writing end holds before a sender waits.
const QUEUED_LINES: usize = 64;

/// The runner's writing end of its control channel: one task writes every
/// line in the order sent, from a queue of at most `QUEUED_LINES`.
#[derive(Clone)]
pub struct Writer {
    lines: tokio::sync::mpsc::Sender<(Vec<u8>, tokio::sync::oneshot::Sender<()>)>,
}

/// Why a message was not written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unwritten {
    /// It holds a value no line carries: its member.
    Invalid(Invalid),
    /// The channel takes nothing more: its write failed, or it ended.
    Closed,
}

impl Writer {
    /// Start the writing task on `writer`, on the current Tokio runtime.
    pub fn start<W>(mut writer: W) -> Writer
    where
        W: tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        use tokio::io::AsyncWriteExt as _;
        let (lines, mut queue) =
            tokio::sync::mpsc::channel::<(Vec<u8>, tokio::sync::oneshot::Sender<()>)>(QUEUED_LINES);
        tokio::spawn(async move {
            while let Some((line, written)) = queue.recv().await {
                // A channel whose write failed takes nothing more: its
                // waiting senders hear it closed.
                if writer.write_all(&line).await.is_err() || writer.flush().await.is_err() {
                    return;
                }
                let _ = written.send(());
            }
        });
        Writer { lines }
    }

    /// Send `message` and wait until its line is written: `Closed` when the
    /// writer stopped first, its write failed or the channel ended.
    pub async fn send_flushed(&self, message: &Message) -> Result<(), Unwritten> {
        let line = encode(message).map_err(Unwritten::Invalid)?;
        let (written, done) = tokio::sync::oneshot::channel();
        self.lines
            .send((line, written))
            .await
            .map_err(|_| Unwritten::Closed)?;
        done.await.map_err(|_| Unwritten::Closed)
    }
}
