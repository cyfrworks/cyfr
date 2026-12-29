// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A runner's host calls (`Prima.HostAPI`): each sealed and signed afresh
//! for each try under its attempt's keys, posted through the relay
//! (`Post`), and its answer opened and read as the call's.
//!
//! What a call makes of what reaches it (`contracts/vectors/host_api.json`'s
//! `answer_outcomes`): a try that meets no answer within the callback's
//! timeout, a `200` that does not open or reads as no answer, or any other
//! status is lost, and is asked once more unless the callback's class is
//! `never`, when the call is uncertain at once, its effect perhaps done; a
//! second loss is lost. A `413` is final, too large: the same body is
//! refused again. An answer that opens and is nested past
//! `crate::wire::MAX_DEPTH` is final, too deep: the same answer comes
//! again. A refusal naming `unknown_version`, plain at any version
//! or sealed, is a host at another version, final and lost. CYFR's own
//! answers are never asked again. A body past the host's bound is too
//! large before it is posted.
//!
//! An answer reads as one (`Reading`) only when it is whole: a value; a
//! guest error with its type and message, both text, and a remediation
//! when it carries an object; a failure with its message; a refusal by a
//! name the host API gives, a pin's refusals for `egress_pin` alone; or a
//! guarded call's refusal by its number, naming that number
//! (`LINE_REFUSALS`). Anything else is no answer. The value of a call that
//! discloses one (`DISCLOSURES`) is a value sealed to the runner's own key
//! (`crate::recipient`) and nothing else: one that does not open as the
//! answer to that try, or is no text, is no answer either. What is read, a
//! disclosed value among it, is cleared when it is dropped and printed by no
//! `Debug`.

use std::future::Future;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value};
use zeroize::Zeroizing;

use crate::auth::{AttemptKeys, CallFields, Direction, host_call_header, open_call, seal_call};
use crate::recipient::Recipient;
use crate::wire::{self, Answer, Json, Unread, encode_base64url, parse, read_answer, request_body};

/// The most bytes a host call's posted body spans: the host's bound.
pub const MAX_BODY_BYTES: usize = 1_048_576;

/// What a client may do when a callback's answer is lost.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Retry {
    /// Asked again freely: the same answer comes back.
    Idempotent,
    /// Asked again: a second close of the same outcome is the first's.
    Outcome,
    /// Asked again under the same key.
    Keyed,
    /// Never asked again: its effect may have happened.
    Never,
}

/// Each callback a runner makes, its retry class and the time an answer
/// is waited for: the one list of the callbacks a `host_call` names.
const CALLBACKS: [(&str, Retry, u64); 17] = [
    ("attach", Retry::Idempotent, 30_000),
    ("renew", Retry::Idempotent, 30_000),
    ("complete", Retry::Outcome, 30_000),
    ("fail", Retry::Outcome, 30_000),
    ("push_deltas", Retry::Never, 30_000),
    ("oauth_token", Retry::Never, 30_000),
    ("take_rate", Retry::Never, 30_000),
    ("fetch_artifact", Retry::Idempotent, 30_000),
    ("storage", Retry::Never, 30_000),
    ("admit_child", Retry::Keyed, 30_000),
    ("tool_call", Retry::Never, 30_000),
    ("record_denial", Retry::Never, 30_000),
    ("release_child", Retry::Idempotent, 30_000),
    ("egress_pin", Retry::Idempotent, 30_000),
    ("question_ask", Retry::Keyed, 30_000),
    ("question_wait", Retry::Idempotent, 30_000),
    ("secret_get", Retry::Never, 30_000),
];

/// The callbacks whose answer may be large: a storage operation's (a
/// read's contents, a list's names) and a tool's result, each up to a host
/// answer's bound. Their answers are read as raw text, never as a tree
/// (`crate::wire::raw_ok`): a tree of an answer of tiny elements holds about
/// thirty times its text. Every other callback's answer is CYFR's own small
/// object (a pin, a token, a question's answer, a child's admission of a
/// few strings, an emit's replies), whose tree holds about its text, at
/// most a host answer's small ceiling of it, which one opening's fixed term
/// (`crate::budget::OPENING_BYTES`) holds many times over: those keep the
/// tree reading.
const LARGE_ANSWERS: [&str; 2] = ["storage", "tool_call"];

/// The callbacks that disclose a credential's value: CYFR passes it on as it
/// was sealed to the runner, and cannot open it.
const DISCLOSURES: [&str; 2] = ["oauth_token", "secret_get"];

/// The callbacks a guest's import makes on its behalf.
const GUEST_CALLS: [&str; 10] = [
    "push_deltas",
    "oauth_token",
    "take_rate",
    "storage",
    "admit_child",
    "tool_call",
    "egress_pin",
    "question_ask",
    "question_wait",
    "secret_get",
];

/// The refusals by name any callback's answer may be. `ended` is CYFR's
/// word for a call on an attempt whose row another's write already ended
/// (a cancel, a lapse, its parent's close): final, the row's end recorded
/// by that write.
pub const REFUSALS: [&str; 8] = [
    "lost",
    "unavailable",
    "replayed",
    "malformed",
    "bad_mac",
    "claim_expired",
    "not_found",
    "ended",
];

/// The refusals by name only an `egress_pin` answer may be
/// (`Prima.PinnedTarget.refusals/0`): its own, and a guarded call's
/// refusals by its number (`LINE_REFUSALS`).
pub const PIN_REFUSALS: [&str; 10] = [
    "domain",
    "denied",
    "metadata",
    "resolution",
    "redirect_credentials",
    "malformed",
    "asked",
    "line_denied",
    "spent",
    "call_mismatch",
];

/// A guarded call's refusals by its number, each naming the call's
/// `ask_no` beside it (`Prima.HostAPI.line_refusal/0`): its question waits
/// for the person, the person said no, the number already admitted its
/// effect, or the number is bound to another request.
pub const LINE_REFUSALS: [&str; 4] = ["asked", "line_denied", "spent", "call_mismatch"];

/// A callback a runner makes: one of every name a `host_call` may name,
/// the relay's too.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Op(usize);

impl Op {
    /// The callback of `name`, or none for a call no runner makes.
    pub fn named(name: &str) -> Option<Op> {
        CALLBACKS
            .iter()
            .position(|(callback, _, _)| *callback == name)
            .map(Op)
    }

    /// Every callback a runner makes, in the host API's order.
    pub fn all() -> impl Iterator<Item = Op> {
        (0..CALLBACKS.len()).map(Op)
    }

    pub fn name(self) -> &'static str {
        CALLBACKS[self.0].0
    }

    pub fn retry(self) -> Retry {
        CALLBACKS[self.0].1
    }

    /// Whether a guest starts the call, through an import: such calls
    /// share fewer places than the relay has, so none of them can keep the
    /// runner's own (an attach, a renewal, a close, a fetch of a
    /// reagent, a denial's report, a release) from a place.
    pub fn guest(self) -> bool {
        GUEST_CALLS.contains(&self.name())
    }

    /// Whether its answer is read as raw text (`LARGE_ANSWERS`).
    pub fn large(self) -> bool {
        LARGE_ANSWERS.contains(&self.name())
    }

    /// Whether its answer's value is sealed to the runner (`DISCLOSURES`).
    pub fn discloses(self) -> bool {
        DISCLOSURES.contains(&self.name())
    }

    /// How long an answer is waited for before the try is lost.
    pub fn timeout(self) -> Duration {
        Duration::from_millis(CALLBACKS[self.0].2)
    }
}

/// What reached the runner for one try: CYFR's status and its answer's
/// bytes. No answer at all is none.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reached {
    pub status: u16,
    pub body: Vec<u8>,
}

/// A place among the host calls the relay carries, which a call holds from
/// before it is signed until its answer, with what its run holds for it
/// (`crate::budget`'s permits and room) until then too.
pub struct Place {
    // Held, never read: dropped, each frees its place.
    _permit: Option<tokio::sync::OwnedSemaphorePermit>,
    _guest: Option<tokio::sync::OwnedSemaphorePermit>,
    _held: Vec<Box<dyn std::any::Any + Send + Sync>>,
}

impl Place {
    /// A place of the relay's.
    pub fn held(permit: tokio::sync::OwnedSemaphorePermit) -> Place {
        Place {
            _permit: Some(permit),
            _guest: None,
            _held: Vec::new(),
        }
    }

    /// A place of the relay's taken by a call a guest started, which holds
    /// one of the guests' share too.
    pub fn held_for_guest(
        permit: tokio::sync::OwnedSemaphorePermit,
        guest: tokio::sync::OwnedSemaphorePermit,
    ) -> Place {
        Place {
            _permit: Some(permit),
            _guest: Some(guest),
            _held: Vec::new(),
        }
    }

    /// A place of a poster that counts none.
    pub fn free() -> Place {
        Place {
            _permit: None,
            _guest: None,
            _held: Vec::new(),
        }
    }

    /// The place, holding `held` too until it is freed.
    pub fn holding(mut self, held: Vec<Box<dyn std::any::Any + Send + Sync>>) -> Place {
        self._held.extend(held);
        self
    }
}

/// The length of the body a host call `op` with `args` posts, before it is
/// sealed (`crate::wire::request_body`).
pub fn body_len(op: &str, args: &Map<String, Value>) -> usize {
    format!(
        "{{\"v\":{},\"op\":{},\"args\":",
        wire::VERSION,
        wire::json_string(op)
    )
    .len()
        + wire::json_len(args)
        + 1
}

/// The length of a sealed body of `body` bytes: its IV, tag and ciphertext
/// in unpadded base64url (`crate::auth::seal_call`).
pub fn sealed_text_len(body: usize) -> usize {
    (4 * (crate::auth::IV_BYTES + crate::auth::TAG_BYTES + body)).div_ceil(3)
}

/// The length of the sealed body a host call `op` with `args` posts, which
/// is past the host's bound when it is past `MAX_BODY_BYTES`.
pub fn sealed_len(op: &str, args: &Map<String, Value>) -> usize {
    sealed_text_len(body_len(op, args))
}

/// The relay's half of a host call: wait for a place to post it in, none
/// when no call is posted again; then post the header and sealed body, and
/// answer what reached the service, or none when nothing did.
pub trait Post {
    fn place(&mut self, op: Op) -> impl Future<Output = Option<Place>>;

    fn post(
        &mut self,
        op: Op,
        header: String,
        body: Vec<u8>,
        place: Place,
    ) -> impl Future<Output = Option<Reached>>;

    /// Whether the call's attempt was stopped, looked at last before a try
    /// is posted: a stopped attempt's try is not.
    fn stopped(&self) -> bool {
        false
    }
}

/// Who presents a call: the attempt's keys, the boot and runner it
/// presents from, the member its assignment names, and the key pair of the
/// attempt's that what is disclosed to it is sealed to.
#[derive(Debug, Clone)]
pub struct Caller {
    pub keys: AttemptKeys,
    pub boot: String,
    pub runner: String,
    pub member: String,
    pub recipient: Recipient,
}

/// A whole answer, as the call reads it.
#[derive(PartialEq)]
pub enum Reading {
    /// The answer's value.
    Ok(Json),
    /// A credential's value, opened.
    Disclosed(Zeroizing<String>),
    /// A large answer's value, as its text: the answer's opened text, and
    /// where in it the value is (`crate::wire::raw_ok`).
    Raw {
        text: Zeroizing<Vec<u8>>,
        at: std::ops::Range<usize>,
    },
    /// A refusal by its name.
    Refused(&'static str),
    /// A guarded call's refusal by its number (`LINE_REFUSALS`), and the
    /// number it names.
    Line { refusal: &'static str, ask_no: u64 },
    /// A guest error: its type and message, and its remediation when it
    /// carries one.
    GuestError {
        kind: Zeroizing<String>,
        message: Zeroizing<String>,
        remediation: Option<Json>,
    },
    /// The call failed, its message.
    Failed(Zeroizing<String>),
}

impl std::fmt::Debug for Reading {
    // A value, a type, a message or a payload never reaches a log.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Reading::Ok(_) => f.write_str("Ok(..)"),
            Reading::Disclosed(_) => f.write_str("Disclosed(..)"),
            Reading::Raw { .. } => f.write_str("Raw(..)"),
            Reading::Refused(name) => f.debug_tuple("Refused").field(name).finish(),
            Reading::Line { refusal, ask_no } => {
                f.debug_tuple("Line").field(refusal).field(ask_no).finish()
            }
            Reading::GuestError { .. } => f.write_str("GuestError(..)"),
            Reading::Failed(_) => f.write_str("Failed(..)"),
        }
    }
}

/// A call's end.
#[derive(Debug, PartialEq)]
pub enum Outcome {
    /// CYFR's answer, read whole.
    Answered(Reading),
    /// No answer, or a host at another version: whether it acted is unknown.
    Lost,
    /// Lost, for a call never asked again: its effect may have happened.
    Uncertain,
    /// The body is past the host's bound, refused before it was read.
    TooLarge,
    /// The answer opened, and is nested past `crate::wire::MAX_DEPTH`: the
    /// same answer comes again, so the call is not asked again, and its
    /// attempt ends.
    TooDeep,
    /// Not sent: its attempt's stop was given first, so nothing of it
    /// reached CYFR.
    Stopped,
}

/// One try's end: final, or lost and perhaps asked again.
enum Try {
    Final(Outcome),
    Lost,
}

/// Make the call `op` with `args`, through `post`: once, and once more
/// after a lost answer when its class allows.
pub async fn call(
    post: &mut impl Post,
    caller: &Caller,
    op: Op,
    args: &Map<String, Value>,
) -> Outcome {
    let body = request_body(op.name(), args);
    match attempt(post, caller, op, &body).await {
        Try::Final(outcome) => outcome,
        Try::Lost if op.retry() == Retry::Never => Outcome::Uncertain,
        Try::Lost => match attempt(post, caller, op, &body).await {
            Try::Final(outcome) => outcome,
            Try::Lost => Outcome::Lost,
        },
    }
}

// One try: it waits for its place, is signed and sealed once it has one,
// so its header is fresh when it is sent, and is posted; the wait and the
// answer together within the callback's timeout. A try that gives up
// before its place leaves nothing behind to be sent.
async fn attempt(post: &mut impl Post, caller: &Caller, op: Op, body: &str) -> Try {
    match tokio::time::timeout(op.timeout(), placed(post, caller, op, body)).await {
        Ok(Some(Ok(reached))) => {
            let (fields, reached) = reached;
            read(caller, op, &fields, reached)
        }
        Ok(Some(Err(outcome))) => Try::Final(outcome),
        Ok(None) | Err(_) => Try::Lost,
    }
}

// The try once placed: what reached the service and the fields it was
// signed with, a final outcome before it was posted, or none when nothing
// reached it.
async fn placed(
    post: &mut impl Post,
    caller: &Caller,
    op: Op,
    body: &str,
) -> Option<Result<(CallFields, Reached), Outcome>> {
    let place = post.place(op).await?;
    let fields = CallFields {
        attempt: caller.keys.attempt.clone(),
        boot: caller.boot.clone(),
        runner: caller.runner.clone(),
        member: caller.member.clone(),
        ts: now_ms(),
        nonce: nonce(),
    };
    let sealed = seal_call(
        &caller.keys.seal,
        Direction::Body,
        &fields,
        body.as_bytes(),
        &random(),
    )
    .ok()?;
    if sealed.len() > MAX_BODY_BYTES {
        return Some(Err(Outcome::TooLarge));
    }
    let header = host_call_header(&caller.keys.call, &fields, sealed.as_bytes()).ok()?;
    // The last look before the post. A stop given after it still lets
    // this try out: the post hands it to the relay at once, and nothing
    // the runner holds can take back what the relay has sent.
    if post.stopped() {
        return Some(Err(Outcome::Stopped));
    }
    let reached = post.post(op, header, sealed.into_bytes(), place).await?;
    Some(Ok((fields, reached)))
}

fn read(caller: &Caller, op: Op, fields: &CallFields, reached: Reached) -> Try {
    match reached.status {
        200 => {
            let opened = open_call(&caller.keys.seal, Direction::Answer, fields, &reached.body);
            // The sealed text goes as soon as it is opened.
            drop(reached);
            match opened {
                Ok(plain) => match answered(op, plain)
                    .and_then(|reading| disclosed(caller, op, fields, reading))
                {
                    Ok(reading) => Try::Final(Outcome::Answered(reading)),
                    Err(Unanswered::OtherVersion) => Try::Final(Outcome::Lost),
                    Err(Unanswered::TooDeep) => Try::Final(Outcome::TooDeep),
                    Err(Unanswered::Lost) => Try::Lost,
                },
                Err(_) => Try::Lost,
            }
        }
        413 => Try::Final(Outcome::TooLarge),
        // A listener that cannot read the header answers plain, at its own
        // version.
        _status => {
            let other = parse(&reached.body).is_some_and(|refusal| {
                refusal.value().get("error").and_then(Value::as_str) == Some("unknown_version")
            });
            if other {
                Try::Final(Outcome::Lost)
            } else {
                Try::Lost
            }
        }
    }
}

/// `reading`, or the credential's value it holds as the answer to the try
/// `fields` names, for a call that discloses one: the value of such an answer
/// is exactly HPKE's `enc` and `ciphertext`, which open for this caller alone.
fn disclosed(
    caller: &Caller,
    op: Op,
    fields: &CallFields,
    reading: Reading,
) -> Result<Reading, Unanswered> {
    let sealed = match &reading {
        Reading::Ok(sealed) if op.discloses() => sealed.value(),
        _ => return Ok(reading),
    };
    let open = || {
        let members = sealed.as_object().filter(|members| members.len() == 2)?;
        let text = |name: &str| members.get(name)?.as_str();
        let (enc, ciphertext) = (text("enc")?, text("ciphertext")?);
        let opened = caller.recipient.open(fields, enc, ciphertext).ok()?;
        let value = std::str::from_utf8(&opened).ok()?;
        Some(Zeroizing::new(value.to_owned()))
    };
    open().map(Reading::Disclosed).ok_or(Unanswered::Lost)
}

/// Why an opened answer is not one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unanswered {
    /// It reads as no answer at all.
    Lost,
    /// It is a host's at another version of the wire.
    OtherVersion,
    /// It is nested past `crate::wire::MAX_DEPTH`.
    TooDeep,
}

/// The reading of `op`'s opened answer `plain`: a large answer's value as
/// its text, any other answer as a tree.
pub fn answered(op: Op, plain: Zeroizing<Vec<u8>>) -> Result<Reading, Unanswered> {
    if op.large() {
        match wire::raw_ok(&plain) {
            Ok(Some(at)) => return Ok(Reading::Raw { text: plain, at }),
            Ok(None) => {}
            Err(Unread::TooDeep) => return Err(Unanswered::TooDeep),
            Err(Unread::Malformed) => return Err(Unanswered::Lost),
        }
    }
    let answer = match wire::read(&plain) {
        Ok(json) => read_answer(json).ok_or(Unanswered::Lost)?,
        Err(Unread::TooDeep) => return Err(Unanswered::TooDeep),
        Err(Unread::Malformed) => return Err(Unanswered::Lost),
    };
    let (name, mut fields) = match answer {
        Answer::Ok(value) => return Ok(Reading::Ok(value)),
        Answer::Error { name, fields } => (name, fields),
    };
    let text = |fields: &Json, member: &str| {
        fields
            .value()
            .get(member)
            .and_then(Value::as_str)
            .map(|text| Zeroizing::new(text.to_owned()))
    };
    let object = |json: &Option<Json>| json.as_ref().is_some_and(|json| json.value().is_object());
    match name.as_str() {
        "guest_error" => {
            let (Some(kind), Some(message)) = (text(&fields, "type"), text(&fields, "message"))
            else {
                return Err(Unanswered::Lost);
            };
            let remediation = Some(fields.take_member("remediation"))
                .filter(object)
                .flatten();
            Ok(Reading::GuestError {
                kind,
                message,
                remediation,
            })
        }
        "failed" => text(&fields, "message")
            .map(Reading::Failed)
            .ok_or(Unanswered::Lost),
        "unknown_version" => Err(Unanswered::OtherVersion),
        line if LINE_REFUSALS.contains(&line) => {
            let refusal = LINE_REFUSALS
                .iter()
                .find(|refusal| **refusal == line)
                .expect("a line refusal");
            fields
                .value()
                .get("ask_no")
                .and_then(|ask_no| wire::bounded(ask_no, 1..=wire::MAX_INTEGER).ok())
                .map(|ask_no| Reading::Line { refusal, ask_no })
                .ok_or(Unanswered::Lost)
        }
        _ => REFUSALS
            .iter()
            .chain(if op.name() == "egress_pin" {
                PIN_REFUSALS.iter()
            } else {
                [].iter()
            })
            .find(|refusal| **refusal == name.as_str())
            .map(|refusal| Reading::Refused(refusal))
            .ok_or(Unanswered::Lost),
    }
}

fn now_ms() -> u64 {
    let since = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    u64::try_from(since.as_millis()).unwrap_or(u64::MAX)
}

/// A fresh nonce: 18 random bytes in unpadded base64url.
fn nonce() -> String {
    encode_base64url(&random::<18>())
}

/// `N` bytes from the operating system's random source. A runner that
/// cannot read it cannot seal anything, and ends.
fn random<const N: usize>() -> [u8; N] {
    let mut bytes = [0u8; N];
    getrandom::fill(&mut bytes).expect("the operating system's random source answers");
    bytes
}
