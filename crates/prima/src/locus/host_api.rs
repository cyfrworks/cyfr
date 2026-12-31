// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! HostAPI: what a runner asks of the home that started it, and what its
//! worker service reports, each over the home's stream (`stream`).
//!
//! A call's header is verified before a byte of its body is read. Its body
//! and its answer are sealed with the attempt's seal key as that half of
//! that call, so neither opens as anything else. The home holds that key too:
//! a credential's value is in an answer only as the teller sealed it to a key
//! of the runner's own (`recipient`).

use std::sync::Arc;

use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::dest::Method;
use crate::digest::Digest;
use crate::json::{self, MAX_VALUES, Members, Value, object};
use crate::locus::envelope::{self, BodyRefusal, Retry};
use crate::locus::worker::{Attempt, AttemptKeys, Token};
use crate::mac::{Envelope, Field, FieldType, InvalidField, Key, Unchecked, Unverified, is_value};
use crate::seal::{self, IV_BYTES, Unsealable};
use crate::{Class, Reason, Refusal, b64};

/// The most bytes an answer spans.
pub const MAX_ANSWER_BYTES: usize = 5 * 1024 * 1024;

/// How long every caller waits for an answer.
pub const ANSWER_WITHIN_MS: u64 = 30_000;

/// What a runner or its worker service may ask.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Callback {
    Attach,
    Renew,
    Complete,
    Fail,
    PushDeltas,
    OauthToken,
    TakeRate,
    FetchArtifact,
    Storage,
    AdmitChild,
    ToolCall,
    RecordDenial,
    ReleaseChild,
    EgressPin,
    AttachedFetch,
    QuestionAsk,
    QuestionWait,
    SecretGet,
    /// The worker service's: a runner of its ended.
    RunnerExited,
    /// The worker service's: what its runners did, for the operator.
    ReportEvents,
}

impl Callback {
    pub const ALL: [Self; 20] = [
        Self::Attach,
        Self::Renew,
        Self::Complete,
        Self::Fail,
        Self::PushDeltas,
        Self::OauthToken,
        Self::TakeRate,
        Self::FetchArtifact,
        Self::Storage,
        Self::AdmitChild,
        Self::ToolCall,
        Self::RecordDenial,
        Self::ReleaseChild,
        Self::EgressPin,
        Self::AttachedFetch,
        Self::QuestionAsk,
        Self::QuestionWait,
        Self::SecretGet,
        Self::RunnerExited,
        Self::ReportEvents,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            Self::Attach => "attach",
            Self::Renew => "renew",
            Self::Complete => "complete",
            Self::Fail => "fail",
            Self::PushDeltas => "push_deltas",
            Self::OauthToken => "oauth_token",
            Self::TakeRate => "take_rate",
            Self::FetchArtifact => "fetch_artifact",
            Self::Storage => "storage",
            Self::AdmitChild => "admit_child",
            Self::ToolCall => "tool_call",
            Self::RecordDenial => "record_denial",
            Self::ReleaseChild => "release_child",
            Self::EgressPin => "egress_pin",
            Self::AttachedFetch => "attached_fetch",
            Self::QuestionAsk => "question_ask",
            Self::QuestionWait => "question_wait",
            Self::SecretGet => "secret_get",
            Self::RunnerExited => "runner_exited",
            Self::ReportEvents => "report_events",
        }
    }

    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL
            .into_iter()
            .find(|callback| callback.name() == name)
    }

    pub const fn retry(self) -> Retry {
        match self {
            Self::Attach
            | Self::Renew
            | Self::FetchArtifact
            | Self::ReleaseChild
            | Self::EgressPin
            | Self::QuestionWait
            | Self::RunnerExited => Retry::Idempotent,
            Self::AdmitChild | Self::QuestionAsk => Retry::Keyed,
            Self::Complete | Self::Fail => Retry::Outcome,
            Self::PushDeltas
            | Self::OauthToken
            | Self::TakeRate
            | Self::Storage
            | Self::ToolCall
            | Self::RecordDenial
            | Self::AttachedFetch
            | Self::SecretGet
            | Self::ReportEvents => Retry::Never,
        }
    }

    /// Whether a worker service reports it for itself, rather than a runner
    /// calling it under its attempt's keys.
    pub const fn is_report(self) -> bool {
        matches!(self, Self::RunnerExited | Self::ReportEvents)
    }
}

/// Who makes a call, and which.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CallFields {
    pub attempt: Attempt,
    pub boot: String,
    pub runner: String,
    /// The opening the call is for.
    pub member: String,
    pub ts: u64,
    pub nonce: String,
}

pub(super) const CALL: Envelope = Envelope {
    label: "cyfr-locus/v1/runtime",
    kind: "call",
    fields: &[
        ("athanor_id", FieldType::Text),
        ("execution_id", FieldType::Text),
        ("attempt", FieldType::Text),
        ("fence", FieldType::Integer),
        ("generation", FieldType::Integer),
        ("service", FieldType::Text),
        ("boot", FieldType::Text),
        ("runner", FieldType::Text),
        ("member", FieldType::Text),
        ("ts", FieldType::Integer),
        ("nonce", FieldType::Text),
    ],
};

/// The most bytes a call's header spans.
pub const MAX_CALL_HEADER_BYTES: usize = CALL.max_bytes();

/// What the opening that answers a call holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Standing<'a> {
    pub generation: u64,
    pub member: &'a str,
}

/// Why a call is refused before its body is read, in the order it is
/// decided. A nonce seen before is the listener's own to refuse.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CallRefusal {
    Header(Unverified),
    /// The call is for another generation of this home.
    GenerationMismatch,
    /// The call is for another opening.
    MemberMismatch,
}

impl CallRefusal {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Header(why) => why.name(),
            Self::GenerationMismatch => "generation_mismatch",
            Self::MemberMismatch => "member_mismatch",
        }
    }
}

/// Which half of a call a sealed value is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Half {
    Body,
    Answer,
    /// What admits a child, beside the answer to its `admit_child`: what the
    /// runtime of a Locus opens of it (`admission`).
    Admits,
}

impl Half {
    pub(super) const fn label(self) -> &'static str {
        match self {
            Self::Body => "cyfr-locus/v1/runtime/call-body",
            Self::Answer => "cyfr-locus/v1/runtime/call-answer",
            Self::Admits => "cyfr-locus/v1/runtime/call-admits",
        }
    }
}

/// What answers an `admit_child` that admits one: `admits`, sealed as
/// `Half::Admits`, a dot, and `answer`, sealed as `Half::Answer`. The runtime
/// of a Locus opens the first alone and passes both on.
#[must_use]
pub fn admission(admits: &str, answer: &str) -> String {
    format!("{admits}.{answer}")
}

/// The two parts of an `admission`, or none for an answer that admits nobody.
#[must_use]
pub fn admission_parts(sealed: &str) -> Option<(&str, &str)> {
    sealed.split_once('.')
}

impl CallFields {
    pub(super) fn fields(&self) -> [Field<'_>; 11] {
        let [athanor, execution, attempt, fence, generation, service] = self.attempt.fields();
        [
            athanor,
            execution,
            attempt,
            fence,
            generation,
            service,
            Field::Text(&self.boot),
            Field::Text(&self.runner),
            Field::Text(&self.member),
            Field::Integer(self.ts),
            Field::Text(&self.nonce),
        ]
    }

    /// The call a header names.
    fn named(read: &Unchecked<'_>) -> Result<Self, Unverified> {
        let text = |index| read.text(index).map(str::to_owned);
        Ok(Self {
            attempt: Attempt {
                athanor_id: text(0)?,
                execution_id: text(1)?,
                attempt: text(2)?,
                fence: read.integer(3)?,
                generation: read.integer(4)?,
                service: text(5)?,
            },
            boot: text(6)?,
            runner: text(7)?,
            member: text(8)?,
            ts: read.integer(9)?,
            nonce: text(10)?,
        })
    }

    /// The header over `body`, which is the bytes posted: the sealed ones.
    pub fn sign(&self, call: &Key, body: &[u8]) -> Result<String, InvalidField> {
        CALL.sign(call, &self.fields(), body)
    }

    /// The call a header names, its attempt's keys and the hash of the body
    /// it is for. `keys_of` derives the keys of the attempt the header
    /// names.
    pub fn verify(
        header: &str,
        now: u64,
        standing: Standing<'_>,
        keys_of: impl FnOnce(&Attempt) -> Result<AttemptKeys, InvalidField>,
    ) -> Result<(Self, AttemptKeys, Digest), CallRefusal> {
        let read = CALL.parse(header).map_err(CallRefusal::Header)?;
        let fields = Self::named(&read).map_err(CallRefusal::Header)?;
        let keys =
            keys_of(&fields.attempt).map_err(|_| CallRefusal::Header(Unverified::Malformed))?;
        CALL.verify(&keys.call, &read, fields.ts, now)
            .map_err(CallRefusal::Header)?;
        if fields.attempt.generation != standing.generation {
            return Err(CallRefusal::GenerationMismatch);
        }
        if fields.member != standing.member {
            return Err(CallRefusal::MemberMismatch);
        }
        Ok((fields, keys, read.body()))
    }

    /// The call a header names, its MAC checked under `call`, a key its reader
    /// holds already: whose it is, and at which opening, is theirs to hold it
    /// to.
    pub fn verify_under(call: &Key, header: &str, now: u64) -> Result<Self, Unverified> {
        let read = CALL.parse(header)?;
        let fields = Self::named(&read)?;
        CALL.verify(call, &read, fields.ts, now)?;
        Ok(fields)
    }

    /// One half of this call, sealed.
    pub fn seal(
        &self,
        seal: &Key,
        half: Half,
        plaintext: &[u8],
        iv: &[u8; IV_BYTES],
    ) -> Result<String, InvalidField> {
        seal::seal(seal, half.label(), &self.fields(), plaintext, iv)
    }

    /// What `seal` sealed as the same half of the same call.
    pub fn open(
        &self,
        seal: &Key,
        half: Half,
        sealed: &str,
    ) -> Result<Zeroizing<Vec<u8>>, Unsealable> {
        seal::open(seal, half.label(), &self.fields(), sealed)
    }
}

/// The arguments of a call opened as `callback`. A body is read as the
/// operation it was opened as alone.
pub fn read_call(callback: Callback, body: &[u8]) -> Result<Members, BodyRefusal> {
    let (op, args) = envelope::read_request(body)?;
    (op == callback.name())
        .then_some(args)
        .ok_or(BodyRefusal::Malformed)
}

/// Exactly these members, each of the kind its reader takes.
fn only<const N: usize>(args: &Members, names: [&str; N]) -> Option<()> {
    (args.len() == N && names.iter().all(|name| args.contains_key(name))).then_some(())
}

fn text(args: &Members, name: &str) -> Option<String> {
    args.get(name)?.as_text().map(str::to_owned)
}

fn texts(args: &Members, name: &str) -> Option<Vec<String>> {
    args.get(name)?
        .as_list()?
        .iter()
        .map(|item| item.as_text().map(str::to_owned))
        .collect()
}

/// A guarded call's number within its attempt, from 1.
fn ask_no(args: &Members) -> Option<u64> {
    args.get("ask_no")?
        .as_integer()
        .filter(|number| *number > 0)
}

/// `attach`: the runner claims the attempt its assignment names.
pub fn read_attach(args: &Members) -> Option<Token> {
    only(args, ["assignment"])?;
    text(args, "assignment").map(Token::from_wire)
}

/// `renew`: the attempts one runner still holds.
pub fn read_renew(args: &Members) -> Option<Vec<String>> {
    only(args, ["attempts"])?;
    texts(args, "attempts")
}

/// `take_rate`: one use of a bucket of the run's rate.
pub fn read_take_rate(args: &Members) -> Option<String> {
    only(args, ["bucket"])?;
    text(args, "bucket")
}

/// `fetch_artifact`: the bytes of the reagent to run.
pub fn read_fetch_artifact(args: &Members) -> Option<Digest> {
    only(args, ["digest"])?;
    Digest::parse(args.get("digest")?.as_text()?).ok()
}

/// One event a guest emitted.
#[derive(Clone, PartialEq, Eq)]
pub struct Delta {
    pub execution_id: String,
    pub attempt: String,
    pub fence: u64,
    /// The event, as JSON text.
    pub event: String,
}

/// Whose it is and never what it says.
impl std::fmt::Debug for Delta {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "an event of {} bytes from {}",
            self.event.len(),
            self.execution_id
        )
    }
}

/// `push_deltas`: events in the order they were emitted.
pub fn read_push_deltas(args: &Members) -> Option<Vec<Delta>> {
    only(args, ["deltas"])?;
    let delta = |value: &Value| {
        let delta = value.as_object()?;
        only(delta, ["attempt", "event", "execution_id", "fence"])?;
        Some(Delta {
            execution_id: text(delta, "execution_id")?,
            attempt: text(delta, "attempt")?,
            fence: delta.get("fence")?.as_integer()?,
            event: text(delta, "event")?,
        })
    };
    args.get("deltas")?.as_list()?.iter().map(delta).collect()
}

/// `record_denial`: a request the worker service itself refused.
#[derive(Clone, PartialEq, Eq)]
pub struct Denial {
    pub kind: String,
    pub message: String,
}

/// Its sentence can name what a guest asked for.
impl std::fmt::Debug for Denial {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a denial {} of {} bytes", self.kind, self.message.len())
    }
}

pub fn read_record_denial(args: &Members) -> Option<Denial> {
    only(args, ["message", "type"])?;
    Some(Denial {
        kind: text(args, "type")?,
        message: text(args, "message")?,
    })
}

/// Why the runner's JSON boundary refused a call before the reagent ran.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BoundaryRefusal {
    UnknownFunction,
    MissingArgument,
    InvalidArguments,
    UnsupportedType,
    ArgumentsTooLarge,
}

impl BoundaryRefusal {
    pub const ALL: [Self; 5] = [
        Self::UnknownFunction,
        Self::MissingArgument,
        Self::InvalidArguments,
        Self::UnsupportedType,
        Self::ArgumentsTooLarge,
    ];

    pub const fn name(self) -> &'static str {
        match self {
            Self::UnknownFunction => "call_unknown_function",
            Self::MissingArgument => "call_missing_argument",
            Self::InvalidArguments => "call_invalid_arguments",
            Self::UnsupportedType => "call_unsupported_type",
            Self::ArgumentsTooLarge => "call_arguments_too_large",
        }
    }

    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|reason| reason.name() == name)
    }

    pub const fn message(self) -> &'static str {
        match self {
            Self::UnknownFunction => "The reagent does not export the named function.",
            Self::MissingArgument => "The call is missing a required input.",
            Self::InvalidArguments => "The call does not match the function's JSON input.",
            Self::UnsupportedType => "The function uses a type with no JSON form.",
            Self::ArgumentsTooLarge => "The call's arguments exceed the runner's memory budget.",
        }
    }
}

impl From<BoundaryRefusal> for Refusal {
    fn from(reason: BoundaryRefusal) -> Self {
        Self::new(
            Class::InvalidArgument,
            Reason::new(reason.name()),
            reason.message(),
        )
    }
}

/// How an attempt closed.
#[derive(Clone, PartialEq)]
pub enum End {
    /// The function returned, whatever case its result holds.
    Completed { output: Value },
    /// The run ended in this sentence. `abandoned` when it was stopped, so
    /// what it did is not known.
    Failed { error: String, abandoned: bool },
    /// The call itself was refused before anything of the reagent ran.
    Refused { reason: BoundaryRefusal },
}

const OUT_OF_TIME: &str = "Execution timeout";

/// The sentence a runner closes a run in that used up its own time, the
/// `timeout_ms` of its assignment, or that was over at its deadline and had
/// waited for nobody. More may follow it.
pub fn out_of_time(timeout_ms: u64) -> String {
    format!("{OUT_OF_TIME} after {timeout_ms}ms")
}

/// The same of a run that was over at its deadline and had waited for its
/// person, itself or for a run it called: it had not used up its own time.
pub fn waited_too_long() -> String {
    format!("{OUT_OF_TIME}: it waited at cards for as long as a run may")
}

/// The same of a run that was over with the one that called it.
pub fn caller_out_of_time() -> String {
    format!("{OUT_OF_TIME}: the run that called it was out of time")
}

/// Whether `error` is one of those. None of the others a runner has begins so,
/// whatever its guest does.
pub fn is_out_of_time(error: &str) -> bool {
    error.starts_with(OUT_OF_TIME)
}

/// Which end it is, and how long what it says is.
impl std::fmt::Debug for End {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Completed { output } => write!(f, "completed with {output:?}"),
            Self::Failed { error, abandoned } => {
                let how = if *abandoned { "abandoned" } else { "failed" };
                write!(f, "{how} in {} bytes", error.len())
            }
            Self::Refused { reason } => write!(f, "refused: {}", reason.name()),
        }
    }
}

/// A post whose effect the runner cannot know.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Uncertain {
    pub op: String,
    pub key: String,
}

/// What a post can be uncertain of: a request, then every call that is
/// never asked again.
pub const UNCERTAIN_OPS: [&str; 7] = [
    "fetch",
    "push_deltas",
    "oauth_token",
    "storage",
    "tool_call",
    "record_denial",
    "secret_get",
];

/// What `complete` and `fail` carry.
#[derive(Debug, Clone, PartialEq)]
pub struct Outcome {
    pub execution_id: String,
    pub attempt: String,
    pub fence: u64,
    pub end: End,
    pub uncertain: Vec<Uncertain>,
}

/// The outcome `complete` or `fail` carries. Neither reads the other's.
pub fn read_outcome(callback: Callback, args: &Members) -> Option<Outcome> {
    only(args, ["outcome"])?;
    let outcome = args.get("outcome")?.as_object()?;
    let status = outcome.get("status")?.as_text()?;
    let error = || text(outcome, "error");
    // The five members every outcome carries, and its end's own.
    let (own, end) = match (callback, status) {
        (Callback::Complete, "completed") => (
            1,
            End::Completed {
                output: outcome.get("output")?.clone(),
            },
        ),
        (Callback::Fail, "failed") => {
            let abandoned = outcome.get("abandoned")?.as_bool()?;
            (
                2,
                End::Failed {
                    error: error()?,
                    abandoned,
                },
            )
        }
        (Callback::Fail, "refused") => (
            1,
            End::Refused {
                reason: BoundaryRefusal::from_name(&text(outcome, "reason")?)?,
            },
        ),
        _ => return None,
    };
    let uncertain = read_uncertain(outcome.get("uncertain")?)?;
    // A call that ran nothing left nothing uncertain.
    let nothing_ran = matches!(end, End::Refused { .. });
    if outcome.len() != 5 + own || nothing_ran && !uncertain.is_empty() {
        return None;
    }
    Some(Outcome {
        execution_id: text(outcome, "execution_id")?,
        attempt: text(outcome, "attempt")?,
        fence: outcome
            .get("fence")?
            .as_integer()
            .filter(|fence| *fence > 0)?,
        end,
        uncertain,
    })
}

fn read_uncertain(value: &Value) -> Option<Vec<Uncertain>> {
    let is_key = |key: &str| {
        (1..=128).contains(&key.len())
            && key
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    };
    let post = |value: &Value| {
        let post = value.as_object()?;
        only(post, ["key", "op"])?;
        let (op, key) = (text(post, "op")?, text(post, "key")?);
        (UNCERTAIN_OPS.contains(&op.as_str()) && is_key(&key)).then_some(Uncertain { op, key })
    };
    value.as_list()?.iter().map(post).collect()
}

/// What an address is pinned for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PinPurpose {
    Fetch,
    Stream,
    /// A redirect's hop, naming the pin it came from.
    Redirect {
        from: String,
    },
}

/// `egress_pin`: may this URL be requested, and at which address?
#[derive(Clone, PartialEq, Eq)]
pub struct PinRequest {
    pub ask_no: u64,
    pub purpose: PinPurpose,
    pub url: String,
    /// The worker service asks again about a pin its runner holds.
    pub recheck: bool,
}

/// A URL's query can carry what a log must not.
impl std::fmt::Debug for PinRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "ask {} of a pin for a URL of {} bytes",
            self.ask_no,
            self.url.len()
        )
    }
}

/// A pin's id: 1 to 128 letters, digits, `_` or `-`.
pub fn is_pin_id(text: &str) -> bool {
    (1..=128).contains(&text.len())
        && text
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

/// Whether `url` is an http or https URL that names a host and carries no
/// credential.
fn is_fetchable(url: &str) -> bool {
    let Some((scheme, rest)) = url.split_once("://") else {
        return false;
    };
    let authority = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
    let host = authority.strip_prefix('@').unwrap_or(authority);
    (scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https"))
        && !host.is_empty()
        && !host.starts_with(':')
        && !host.contains('@')
        && url.bytes().all(|b| b.is_ascii_graphic())
}

pub fn read_egress_pin(args: &Members) -> Option<PinRequest> {
    let from = args
        .get("from")
        .map(|from| from.as_text().filter(|from| is_pin_id(from)));
    let purpose = match (args.get("purpose")?.as_text()?, from) {
        ("fetch", None) => PinPurpose::Fetch,
        ("stream", None) => PinPurpose::Stream,
        ("redirect", Some(Some(from))) => PinPurpose::Redirect {
            from: from.to_owned(),
        },
        _ => return None,
    };
    let recheck = match args.get("recheck") {
        None => false,
        // Absent unless it is true.
        Some(value) => value.as_bool().filter(|recheck| *recheck)?,
    };
    let own = usize::from(matches!(purpose, PinPurpose::Redirect { .. })) + usize::from(recheck);
    let request = PinRequest {
        ask_no: ask_no(args)?,
        purpose,
        url: text(args, "url").filter(|url| is_fetchable(url))?,
        recheck,
    };
    (args.len() == 3 + own).then_some(request)
}

/// The address one request was pinned to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pin {
    pub id: String,
    pub ask_no: u64,
    pub scheme: String,
    pub host: String,
    pub address: std::net::SocketAddr,
    pub expires_at: u64,
}

impl Pin {
    pub fn to_json(&self) -> Value {
        let family: u64 = if self.address.is_ipv4() { 4 } else { 6 };
        object([
            ("ask_no", self.ask_no.into()),
            ("expires_at", self.expires_at.into()),
            ("family", family.into()),
            ("host", self.host.as_str().into()),
            ("id", self.id.as_str().into()),
            ("ip", self.address.ip().to_string().as_str().into()),
            ("port", u64::from(self.address.port()).into()),
            ("scheme", self.scheme.as_str().into()),
        ])
    }
}

/// `attached_fetch`: a request whose credential the home attaches. It is
/// answered with frames under the runner's own `call_id`.
#[derive(Clone, PartialEq, Eq)]
pub struct AttachedRequest {
    pub ask_no: u64,
    pub call_id: String,
    /// The need of the manifest the credential is for.
    pub connection: String,
    pub method: Method,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    pub stream: bool,
}

/// A guest's URL, headers and body never reach a log.
impl std::fmt::Debug for AttachedRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "an attached request of {} bytes for {}",
            self.body.len(),
            self.connection
        )
    }
}

/// The most headers a request or its answer carries, and the bounds of each.
pub const MAX_HEADERS: usize = 128;
pub const MAX_HEADER_NAME_BYTES: usize = 256;
pub const MAX_HEADER_VALUE_BYTES: usize = 8_192;
/// The most bytes a request's URL spans.
pub const MAX_URL_BYTES: usize = 8_192;

fn method(text: &str) -> Option<Method> {
    Some(match text {
        "GET" => Method::Get,
        "HEAD" => Method::Head,
        "POST" => Method::Post,
        "PUT" => Method::Put,
        "PATCH" => Method::Patch,
        "DELETE" => Method::Delete,
        "OPTIONS" => Method::Options,
        _ => return None,
    })
}

/// An attached request's id: 16 bytes in unpadded base64url.
pub fn is_call_id(text: &str) -> bool {
    b64::decode_url(text).is_some_and(|bytes| bytes.len() == 16)
}

/// A header's name: an HTTP token.
pub fn is_header_name(text: &str) -> bool {
    let token = |b: u8| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b);
    (1..=MAX_HEADER_NAME_BYTES).contains(&text.len()) && text.bytes().all(token)
}

/// A header's value, in which a tab is the one control character.
pub fn is_header_value(text: &str) -> bool {
    text.len() <= MAX_HEADER_VALUE_BYTES && !text.chars().any(|c| c.is_ascii_control() && c != '\t')
}

fn header(value: &Value) -> Option<(String, String)> {
    let [Value::Text(name), Value::Text(value)] = value.as_list()? else {
        return None;
    };
    (is_header_name(name) && is_header_value(value)).then(|| (name.clone(), value.clone()))
}

pub fn read_attached_fetch(args: &Members) -> Option<AttachedRequest> {
    let body = match (args.get("body"), args.get("body_encoding")) {
        (None, None) => Vec::new(),
        (Some(Value::Text(body)), Some(Value::Text(encoding))) if encoding == "base64" => {
            b64::decode_carried(body)?
        }
        _ => return None,
    };
    let own = if args.contains_key("body") { 2 } else { 0 };
    let headers = args
        .get("headers")?
        .as_list()
        .filter(|headers| headers.len() <= MAX_HEADERS)?;
    let request = AttachedRequest {
        ask_no: ask_no(args)?,
        call_id: text(args, "call_id").filter(|id| is_call_id(id))?,
        connection: text(args, "connection").filter(|name| is_value(name))?,
        method: method(args.get("method")?.as_text()?)?,
        url: text(args, "url").filter(|url| url.len() <= MAX_URL_BYTES && is_fetchable(url))?,
        headers: headers.iter().map(header).collect::<Option<_>>()?,
        body,
        stream: match args.get("purpose")?.as_text()? {
            "fetch" => false,
            "stream" => true,
            _ => return None,
        },
    };
    (args.len() == 7 + own).then_some(request)
}

/// Why a runner ended when its memory was the reason.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MemoryEnd {
    /// Its own bound.
    Cap,
    /// The machine's.
    Machine,
    Either,
}

/// Why the keeper refused a runner that a worker service reports ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunnerRefusal {
    Capacity,
    MemoryUnavailable,
    ExecFailed,
    GuardUnavailable,
    HostsUnresolved,
}

/// `runner_exited`: the attempts a runner held when it ended, and why it did
/// where its service knows: its keeper refused it, or a memory limit ended it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunnerExited {
    pub member: String,
    pub runner: String,
    pub attempts: Vec<String>,
    pub refusal: Option<RunnerRefusal>,
    pub memory: Option<MemoryEnd>,
}

pub fn read_runner_exited(args: &Members) -> Option<RunnerExited> {
    let memory = match args.get("memory") {
        None => None,
        Some(value) => Some(match value.as_text()? {
            "cap" => MemoryEnd::Cap,
            "machine" => MemoryEnd::Machine,
            "either" => MemoryEnd::Either,
            _ => return None,
        }),
    };
    let refusal = match args.get("refusal") {
        None => None,
        Some(value) => Some(match value.as_text()? {
            "capacity" => RunnerRefusal::Capacity,
            "memory_unavailable" => RunnerRefusal::MemoryUnavailable,
            "exec_failed" => RunnerRefusal::ExecFailed,
            "guard_unavailable" => RunnerRefusal::GuardUnavailable,
            "hosts_unresolved" => RunnerRefusal::HostsUnresolved,
            _ => return None,
        }),
    };
    let exited = RunnerExited {
        member: text(args, "member")?,
        runner: text(args, "runner")?,
        attempts: texts(args, "attempts")?,
        refusal,
        memory,
    };
    let said = usize::from(refusal.is_some()) + usize::from(memory.is_some());
    (args.len() == 3 + said).then_some(exited)
}

/// What an admitted `attached_fetch` is answered with, in this order: one
/// head, its chunks, an end; or an error in place of any of them.
#[derive(Clone, PartialEq, Eq)]
pub enum Frame {
    Head {
        status: u16,
        headers: Vec<(String, String)>,
    },
    Chunk(Vec<u8>),
    End,
    Error {
        kind: String,
        message: String,
    },
}

impl std::fmt::Debug for Frame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Head { status, .. } => write!(f, "a head of status {status}"),
            Self::Chunk(bytes) => write!(f, "a chunk of {} bytes", bytes.len()),
            Self::End => f.write_str("an end"),
            Self::Error { kind, .. } => write!(f, "an error {kind}"),
        }
    }
}

/// The most bytes a frame spans after its length.
pub const MAX_FRAME_BYTES: usize = 65_536;
/// The most body one chunk carries.
pub const MAX_CHUNK_BYTES: usize = 32_768;
/// The most bytes an error's sentence spans.
pub const MAX_FRAME_MESSAGE_BYTES: usize = 512;

pub(super) const FRAME_LABEL: &str = "cyfr-locus/v1/runtime/frame-answer";

/// Why an answer of frames ends as an error, never as a shorter body.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameRefusal {
    FrameTooLarge,
    Malformed,
    UnknownKind,
    OutOfSequence,
    Unsealable,
}

impl FrameRefusal {
    pub const fn name(self) -> &'static str {
        match self {
            Self::FrameTooLarge => "frame_too_large",
            Self::Malformed => "malformed",
            Self::UnknownKind => "unknown_kind",
            Self::OutOfSequence => "out_of_sequence",
            Self::Unsealable => "unsealable",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    Head,
    Chunk,
    End,
    Error,
}

impl Kind {
    const ALL: [(Self, u8, &'static str); 4] = [
        (Self::Head, b'h', "head"),
        (Self::Chunk, b'c', "chunk"),
        (Self::End, b'e', "end"),
        (Self::Error, b'x', "error"),
    ];
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Place {
    Head,
    Body,
    Done,
}

impl Place {
    /// Where the answer stands after `kind`, or none when it has no place
    /// here.
    fn after(self, kind: Kind) -> Option<Self> {
        match (self, kind) {
            (Self::Head, Kind::Head) | (Self::Body, Kind::Chunk) => Some(Self::Body),
            (Self::Head | Self::Body, Kind::Error) | (Self::Body, Kind::End) => Some(Self::Done),
            (Self::Head, Kind::Chunk | Kind::End)
            | (Self::Body, Kind::Head)
            | (Self::Done, Kind::Head | Kind::Chunk | Kind::End | Kind::Error) => None,
        }
    }
}

/// The attempt's seal key, as whoever writes or reads its frames has it.
enum Sealing<'a> {
    Lent(&'a Key),
    Shared(Arc<AttemptKeys>),
}

impl Sealing<'_> {
    fn key(&self) -> &Key {
        match self {
            Self::Lent(key) => key,
            Self::Shared(keys) => &keys.seal,
        }
    }
}

/// One answer's frames, written or read in order. Each is sealed as its
/// call, its place and its kind.
pub struct Frames<'a> {
    seal: Sealing<'a>,
    call_id: String,
    seq: u64,
    place: Place,
}

impl Frames<'static> {
    /// The frames of an answer read for as long as it takes to come: they hold
    /// the attempt's keys with it.
    pub fn shared(keys: Arc<AttemptKeys>, call_id: &str) -> Self {
        Self::of(Sealing::Shared(keys), call_id)
    }
}

impl<'a> Frames<'a> {
    pub fn new(seal: &'a Key, call_id: &str) -> Self {
        Self::of(Sealing::Lent(seal), call_id)
    }

    fn of(seal: Sealing<'a>, call_id: &str) -> Self {
        Self {
            seal,
            call_id: call_id.to_owned(),
            seq: 0,
            place: Place::Head,
        }
    }

    /// The call the frames answer.
    pub fn call_id(&self) -> &str {
        &self.call_id
    }

    /// Whether the answer's last frame has passed.
    pub fn done(&self) -> bool {
        self.place == Place::Done
    }

    fn fields<'f>(&'f self, name: &'f str) -> [Field<'f>; 3] {
        [
            Field::Text(&self.call_id),
            Field::Integer(self.seq),
            Field::Text(name),
        ]
    }

    /// The bytes of the next frame, its length first.
    pub fn write(&mut self, frame: &Frame, iv: &[u8; IV_BYTES]) -> Result<Vec<u8>, FrameRefusal> {
        let (kind, plaintext) = match frame {
            Frame::Head { status, headers } => {
                let pair = |(name, value): &(String, String)| {
                    Value::List(vec![name.as_str().into(), value.as_str().into()])
                };
                let status = Value::from(u64::from(*status));
                let headers = Value::List(headers.iter().map(pair).collect());
                (Kind::Head, two(("status", &status), ("headers", &headers)))
            }
            Frame::Chunk(bytes) if bytes.len() > MAX_CHUNK_BYTES => {
                return Err(FrameRefusal::FrameTooLarge);
            }
            Frame::Chunk(bytes) => (Kind::Chunk, bytes.clone()),
            Frame::End => (Kind::End, Vec::new()),
            Frame::Error { message, .. } if message.len() > MAX_FRAME_MESSAGE_BYTES => {
                return Err(FrameRefusal::FrameTooLarge);
            }
            Frame::Error { kind, message } => {
                let (kind, message) = (kind.as_str().into(), message.as_str().into());
                (Kind::Error, two(("type", &kind), ("message", &message)))
            }
        };
        let place = self.place.after(kind).ok_or(FrameRefusal::OutOfSequence)?;
        let (_, byte, name) = Kind::ALL[kind as usize];
        let sealed = seal::seal(
            self.seal.key(),
            FRAME_LABEL,
            &self.fields(name),
            &plaintext,
            iv,
        )
        .map_err(|_| FrameRefusal::Malformed)?;
        let length = u32::try_from(1 + sealed.len())
            .ok()
            .filter(|length| *length as usize <= MAX_FRAME_BYTES)
            .ok_or(FrameRefusal::FrameTooLarge)?;
        self.seq += 1;
        self.place = place;
        Ok([length.to_be_bytes().as_slice(), &[byte], sealed.as_bytes()].concat())
    }

    /// The next frame, from the bytes after its length.
    pub fn read(&mut self, frame: &[u8]) -> Result<Frame, FrameRefusal> {
        let (byte, sealed) = frame
            .split_first()
            .filter(|(_, sealed)| !sealed.is_empty())
            .ok_or(FrameRefusal::Malformed)?;
        if frame.len() > MAX_FRAME_BYTES {
            return Err(FrameRefusal::FrameTooLarge);
        }
        let (kind, _, name) = Kind::ALL
            .into_iter()
            .find(|(_, known, _)| known == byte)
            .ok_or(FrameRefusal::UnknownKind)?;
        let place = self.place.after(kind).ok_or(FrameRefusal::OutOfSequence)?;
        let sealed = std::str::from_utf8(sealed).map_err(|_| FrameRefusal::Unsealable)?;
        let mut plaintext = seal::open(self.seal.key(), FRAME_LABEL, &self.fields(name), sealed)
            .map_err(|_| FrameRefusal::Unsealable)?;
        let read = match kind {
            Kind::Head => read_head(&plaintext).ok_or(FrameRefusal::Malformed)?,
            Kind::Chunk if plaintext.len() > MAX_CHUNK_BYTES => {
                return Err(FrameRefusal::FrameTooLarge);
            }
            // Moved out and never copied: whoever reads it is its one holder.
            Kind::Chunk => Frame::Chunk(std::mem::take(&mut *plaintext)),
            Kind::End if plaintext.is_empty() => Frame::End,
            Kind::End => return Err(FrameRefusal::Malformed),
            Kind::Error => read_error(&plaintext).ok_or(FrameRefusal::Malformed)?,
        };
        self.seq += 1;
        self.place = place;
        Ok(read)
    }
}

/// An object of two members in this order.
fn two(first: (&str, &Value), second: (&str, &Value)) -> Vec<u8> {
    let mut out = String::new();
    json::write_members([first, second].into_iter(), &mut out);
    out.into_bytes()
}

fn read_head(plaintext: &[u8]) -> Option<Frame> {
    let head = Zeroizing::new(json::read_carried(plaintext, MAX_VALUES).ok()?);
    let members = head.as_object()?;
    only(members, ["headers", "status"])?;
    let status = members.get("status")?.as_integer()?;
    let pair = |value: &Value| match value.as_list()? {
        [Value::Text(name), Value::Text(value)] => Some((name.clone(), value.clone())),
        _ => None,
    };
    Some(Frame::Head {
        status: u16::try_from(status)
            .ok()
            .filter(|status| (100..600).contains(status))?,
        headers: members
            .get("headers")?
            .as_list()?
            .iter()
            .map(pair)
            .collect::<Option<_>>()?,
    })
}

fn read_error(plaintext: &[u8]) -> Option<Frame> {
    let error = Zeroizing::new(json::read_carried(plaintext, MAX_VALUES).ok()?);
    let members = error.as_object()?;
    only(members, ["message", "type"])?;
    let (kind, message) = (text(members, "type")?, text(members, "message")?);
    (!kind.is_empty() && message.len() <= MAX_FRAME_MESSAGE_BYTES)
        .then_some(Frame::Error { kind, message })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::locus::envelope::{Answer, read_answer, write_error, write_ok};
    use crate::locus::worker::{Assignment, Root};
    use crate::mac;
    use crate::secret::Secret;
    use crate::testkit::{case_bytes, hex, integer, text, unhex, vectors};

    type Json = serde_json::Value;

    fn root() -> Root {
        let vectors = vectors("host_api");
        Root::new(Secret::new(
            unhex(&vectors.section("keys")["root_hex"])
                .try_into()
                .unwrap(),
        ))
    }

    fn iv(hex: &Json) -> [u8; IV_BYTES] {
        unhex(hex).try_into().unwrap()
    }

    fn fields(value: &Json) -> CallFields {
        let text = |name: &str| super::tests::text(&value[name]).to_owned();
        CallFields {
            attempt: Attempt {
                athanor_id: text("athanor_id"),
                execution_id: text("execution_id"),
                attempt: text("attempt"),
                fence: integer(&value["fence"]),
                generation: integer(&value["generation"]),
                service: text("service"),
            },
            boot: text("boot"),
            runner: text("runner"),
            member: text("member"),
            ts: integer(&value["ts"]),
            nonce: text("nonce"),
        }
    }

    fn args(value: &Json) -> Members {
        let Ok(Value::Object(members)) = json::read(value.to_string().as_bytes()) else {
            panic!("{value}")
        };
        members
    }

    /// The callbacks whose arguments nothing here reads yet. Whoever writes
    /// a reader takes its callback off this list, and the test that goes
    /// through the calls fails until they do.
    const DEFERRED_ARGUMENTS: [Callback; 9] = [
        Callback::OauthToken,
        Callback::Storage,
        Callback::AdmitChild,
        Callback::ToolCall,
        Callback::ReleaseChild,
        Callback::QuestionAsk,
        Callback::QuestionWait,
        Callback::SecretGet,
        // Its own section, `events_report`, is unread too.
        Callback::ReportEvents,
    ];

    #[test]
    fn host_api_sections() {
        vectors("host_api").assert_sections(
            &[
                "version",
                "retries",
                "timeouts_ms",
                "max_body_bytes",
                "max_body_values",
                "max_answer_bytes",
                "outcome_cases",
                "uncertain_ops",
                "window_ms",
                "standing",
                "keys",
                "calls",
                "recipients",
                "pre_body_refusals",
                "body_refusals",
                "report",
                "frame_cases",
                "framing_headers",
                "override_headers",
                "override_prefixes",
                "credential_headers",
                "domain_cases",
                "header_rules",
                "attached_requests",
                "pin_requests",
                "pin_purposes",
                "edge_checks",
            ],
            &[
                // The runner's own side, and its worker service's.
                "answer_outcomes",
                "answer_bounds",
                "frame_splits",
                "frame_body_bytes",
                "pin_answer_refusals",
                "pin_expiry",
                "request_sizes",
                "host_headers",
                "pinned_urls",
                "urls",
                "domain_bytes",
                "method_bytes",
                "upcase_special",
                "connect_timeout_ms",
                // Calls whose arguments nothing here reads, and what the owner
                // of runs decides of those it does.
                "max_report_events",
                "events_report",
                "retry_identity",
                "connection_cases",
                "question_cases",
                "egress_pin_cases",
                "egress_policy_cases",
                "egress_pin_internal_purposes",
                "pin_refusal_names",
                "guarded_cases",
            ],
        );
    }

    #[test]
    fn host_api_callbacks() {
        let vectors = vectors("host_api");
        assert_eq!(vectors.section("version"), envelope::VERSION);
        assert_eq!(vectors.section("max_body_bytes"), envelope::MAX_BODY_BYTES);
        assert_eq!(
            vectors.section("max_body_values"),
            envelope::MAX_BODY_VALUES
        );
        assert_eq!(vectors.section("max_answer_bytes"), MAX_ANSWER_BYTES);
        assert_eq!(vectors.section("window_ms"), mac::WINDOW_MS);
        assert_eq!(vectors.texts("uncertain_ops"), UNCERTAIN_OPS);
        for callback in Callback::ALL {
            assert_eq!(
                vectors.section("retries")[callback.name()],
                callback.retry().name()
            );
            assert_eq!(
                vectors.section("timeouts_ms")[callback.name()],
                ANSWER_WITHIN_MS
            );
            assert_eq!(Callback::from_name(callback.name()), Some(callback));
        }
        assert_eq!(Callback::from_name(""), None);
        assert_eq!(Callback::from_name("start"), None);
    }

    #[test]
    fn host_api_calls() {
        let vectors = vectors("host_api");
        let (root, standing) = (root(), vectors.section("standing"));
        let standing = Standing {
            generation: integer(&standing["generation"]),
            member: text(&standing["member"]),
        };
        let mut unread = Vec::new();
        for case in vectors.cases("calls") {
            let callback = Callback::from_name(text(&case["callback"])).unwrap();
            let fields = fields(&case["fields"]);
            let keys = root.attempt_keys(&fields.attempt).unwrap();
            let sealed = text(&case["body_sealed"]);
            let header = text(&case["header"]);
            let body = text(&case["body"]).as_bytes();
            // As the runner writes it.
            let written = fields.seal(&keys.seal, Half::Body, body, &iv(&case["body_iv_hex"]));
            assert_eq!(written.as_deref(), Ok(sealed));
            assert_eq!(
                fields.sign(&keys.call, sealed.as_bytes()).as_deref(),
                Ok(header)
            );

            // As the home reads it.
            let now = fields.ts;
            let verified = CallFields::verify(header, now, standing, |it| root.attempt_keys(it));
            let (read, keys, hash) = verified.unwrap_or_else(|why| panic!("{why:?}"));
            assert_eq!(read, fields);
            assert_eq!(hash, Digest::of(sealed.as_bytes()));
            // As who holds the attempt's key already reads it.
            let under = |key: &Key| CallFields::verify_under(key, header, now);
            assert_eq!(under(&keys.call).as_ref(), Ok(&fields));
            assert_eq!(under(&keys.seal), Err(Unverified::BadMac));
            assert!(header.len() <= MAX_CALL_HEADER_BYTES);
            assert_eq!(*read.open(&keys.seal, Half::Body, sealed).unwrap(), body);
            assert_eq!(read.open(&keys.seal, Half::Answer, sealed), Err(Unsealable));
            let args = read_call(callback, body).unwrap();
            let read_args = match callback {
                deferred if DEFERRED_ARGUMENTS.contains(&deferred) => {
                    unread.push(deferred.name());
                    None
                }
                Callback::Attach => {
                    Some(read_attach(&args).is_some_and(|token| Assignment::read(&token).is_ok()))
                }
                Callback::Renew => Some(read_renew(&args).is_some()),
                Callback::Complete | Callback::Fail => {
                    Some(read_outcome(callback, &args).is_some())
                }
                Callback::PushDeltas => Some(read_push_deltas(&args).is_some()),
                Callback::TakeRate => Some(read_take_rate(&args).is_some()),
                Callback::FetchArtifact => Some(read_fetch_artifact(&args).is_some()),
                Callback::RecordDenial => Some(read_record_denial(&args).is_some()),
                Callback::EgressPin => Some(read_egress_pin(&args).is_some()),
                Callback::AttachedFetch => Some(read_attached_fetch(&args).is_some()),
                Callback::OauthToken
                | Callback::Storage
                | Callback::AdmitChild
                | Callback::ToolCall
                | Callback::ReleaseChild
                | Callback::QuestionAsk
                | Callback::QuestionWait
                | Callback::SecretGet => panic!("{} has no reader", callback.name()),
                // A worker service's own, which `report` and `events_report`
                // hold.
                Callback::RunnerExited | Callback::ReportEvents => {
                    panic!("{} is no runner's call", callback.name())
                }
            };
            assert_ne!(read_args, Some(false), "{}", callback.name());

            // As the home answers it.
            let mut answers = vec![case];
            answers.extend(case["refusals"].as_array().unwrap());
            for answer in answers {
                let Some(plain) = answer.get("answer").and_then(Json::as_str) else {
                    continue;
                };
                let written = match read_answer(plain.as_bytes()) {
                    Answer::Ok(value) => write_ok(&value),
                    Answer::Refused { error, fields } => write_error(&error, &fields),
                    Answer::Lost => panic!("{plain}"),
                };
                assert_eq!(written, plain, "{}", callback.name());
                if let Some(sealed) = answer.get("answer_sealed").and_then(Json::as_str) {
                    let iv = iv(&answer["answer_iv_hex"]);
                    let written = read.seal(&keys.seal, Half::Answer, written.as_bytes(), &iv);
                    assert_eq!(written.as_deref(), Ok(sealed));
                }
            }
            let admits = case.get("admits").and_then(Json::as_str);
            assert_eq!(admits.is_some(), callback == Callback::AdmitChild);
            if let Some(admits) = admits {
                let (iv, sealed) = (iv(&case["admits_iv_hex"]), text(&case["admits_sealed"]));
                let written = read.seal(&keys.seal, Half::Admits, admits.as_bytes(), &iv);
                assert_eq!(written.as_deref(), Ok(sealed));
                assert_eq!(read.open(&keys.seal, Half::Answer, sealed), Err(Unsealable));
                let answer = text(&case["answer_sealed"]);
                assert_eq!(
                    admission_parts(&admission(sealed, answer)),
                    Some((sealed, answer))
                );
                assert_eq!(admission_parts(answer), None);
            }
        }
        // Every callback without a reader is one that says so, and each was
        // met: the list holds nothing that is read.
        unread.sort_unstable();
        unread.dedup();
        let mut deferred = DEFERRED_ARGUMENTS.map(Callback::name).to_vec();
        deferred.retain(|name| *name != Callback::ReportEvents.name());
        deferred.sort_unstable();
        assert_eq!(unread, deferred);
    }

    #[test]
    fn host_api_refusals() {
        let (vectors, root) = (vectors("host_api"), root());
        for case in vectors.cases("pre_body_refusals") {
            let standing = Standing {
                generation: integer(&case["standing"]["generation"]),
                member: text(&case["standing"]["member"]),
            };
            let now = integer(&case["now"]);
            let read = CallFields::verify(text(&case["header"]), now, standing, |it| {
                root.attempt_keys(it)
            });
            // A nonce seen before is refused by whoever remembers them.
            if case["error"] == "replayed" {
                assert!(read.is_ok());
                continue;
            }
            let why = read.map(drop).map_err(CallRefusal::name);
            assert_eq!(why, Err(text(&case["error"])), "{}", case["name"]);
        }
        for case in vectors.cases("body_refusals") {
            let read = read_call(Callback::Renew, text(&case["body"]).as_bytes());
            assert_eq!(
                read.map_err(BodyRefusal::name),
                Err(text(&case["error"])),
                "{}",
                case["name"]
            );
        }
    }

    #[test]
    fn worker_auth_calls() {
        let vectors = vectors("worker_auth");
        let (root, call, sealed) = (
            root(),
            vectors.section("call"),
            vectors.section("sealed_call"),
        );
        let attempt = vectors.section("attempt");
        let named = CallFields {
            attempt: Attempt {
                athanor_id: text(&attempt["athanor_id"]).into(),
                execution_id: text(&attempt["execution_id"]).into(),
                attempt: text(&attempt["attempt"]).into(),
                fence: integer(&attempt["fence"]),
                generation: integer(&attempt["generation"]),
                service: text(&attempt["service"]).into(),
            },
            boot: text(vectors.section("boot")).into(),
            runner: text(&call["runner"]).into(),
            member: text(vectors.section("member")).into(),
            ts: integer(&call["ts"]),
            nonce: text(&call["nonce"]).into(),
        };
        let keys = root.attempt_keys(&named.attempt).unwrap();
        let body = text(&call["body"]).as_bytes();
        let canonical = CALL.canonical(&named.fields(), &Digest::of(body).hex());
        assert_eq!(canonical.as_deref(), Ok(text(&call["canonical"])));
        assert_eq!(
            named.sign(&keys.call, body).as_deref(),
            Ok(text(&call["header"]))
        );
        for (half, plain, iv_hex, expected) in [
            (
                Half::Body,
                text(&call["body"]),
                "body_iv_hex",
                "body_sealed",
            ),
            (
                Half::Answer,
                text(&sealed["answer"]),
                "answer_iv_hex",
                "answer_sealed",
            ),
        ] {
            let written = named.seal(&keys.seal, half, plain.as_bytes(), &iv(&sealed[iv_hex]));
            assert_eq!(written.as_deref(), Ok(text(&sealed[expected])));
        }
        for case in vectors.cases("open_call") {
            let call = fields(&case["call"]);
            let half = if case["direction"] == "body" {
                Half::Body
            } else {
                Half::Answer
            };
            let opened = call.open(&keys.seal, half, text(&case["sealed"]));
            match case.get("plaintext_b64") {
                Some(_) if case.get("error").is_none() => {
                    assert_eq!(
                        *opened.unwrap(),
                        case_bytes(case, "plaintext_b64"),
                        "{}",
                        case["why"]
                    );
                }
                _ => assert_eq!(opened, Err(Unsealable), "{}", case["why"]),
            }
        }
        for case in vectors.cases("body_checks") {
            let same = Digest::of(&case_bytes(case, "body_b64")).hex() == text(&case["body_hash"]);
            assert_eq!(same, case["error"].is_null(), "{}", case["why"]);
        }
    }

    #[test]
    fn worker_auth_call_headers() {
        let (vectors, root) = (vectors("worker_auth"), root());
        let headers = vectors.section("headers");
        let cases = [
            &headers["accepted"],
            &headers["refused"],
            vectors.section("verify"),
        ];
        let mut held = 0;
        for case in cases
            .into_iter()
            .flat_map(|cases| cases.as_array().unwrap())
        {
            if case["kind"] != "call" {
                continue;
            }
            held += 1;
            let expected = case
                .get("fields")
                .filter(|fields| fields.is_object())
                .map(fields);
            let standing = expected.as_ref().map_or(
                Standing {
                    generation: 0,
                    member: "",
                },
                |it| Standing {
                    generation: it.attempt.generation,
                    member: &it.member,
                },
            );
            let read = CallFields::verify(
                text(&case["header"]),
                integer(&case["now"]),
                standing,
                |attempt| root.attempt_keys(attempt),
            );
            match case.get("error").and_then(Json::as_str) {
                Some(error) => {
                    let why = read.map(drop).map_err(CallRefusal::name);
                    assert_eq!(why, Err(error), "{}", case["why"]);
                }
                None => {
                    let (read, _, body) =
                        read.unwrap_or_else(|why| panic!("{}: {why:?}", case["why"]));
                    assert_eq!(Some(read), expected, "{}", case["why"]);
                    assert_eq!(body.hex(), text(&case["body_hash"]), "{}", case["why"]);
                }
            }
        }
        assert!(held > 30, "{held} call headers");
    }

    #[test]
    fn host_api_outcomes() {
        for case in vectors("host_api").cases("outcome_cases") {
            let callback = Callback::from_name(text(&case["callback"])).unwrap();
            let args = args(&serde_json::json!({ "outcome": case["outcome"] }));
            let read = read_outcome(callback, &args);
            let end = case.get("end").and_then(Json::as_str);
            let expected = read.as_ref().map(|read| match &read.end {
                End::Completed { .. } => "completed",
                End::Failed {
                    abandoned: false, ..
                } => "failed",
                End::Failed {
                    abandoned: true, ..
                } => "abandoned",
                End::Refused { reason } => {
                    assert_eq!(reason.name(), text(&case["outcome"]["reason"]));
                    "refused"
                }
            });
            assert_eq!(expected, end, "{}", case["why"]);
        }
    }

    #[test]
    fn host_api_requests() {
        let vectors = vectors("host_api");
        assert_eq!(
            vectors.texts("pin_purposes"),
            ["fetch", "stream", "redirect"]
        );
        for case in vectors.cases("pin_requests") {
            let read = read_egress_pin(&args(&case["args"]));
            assert_eq!(read.is_some(), case["read"] == true, "{}", case["why"]);
        }
        for case in vectors.cases("attached_requests") {
            let sent: Json = serde_json::from_str(text(&case["args"])).unwrap();
            let read =
                read_attached_fetch(&args(&sent)).unwrap_or_else(|| panic!("{}", case["why"]));
            let expected = &case["request"];
            let headers = expected["headers"].as_array().unwrap();
            let expected = AttachedRequest {
                ask_no: integer(&expected["ask_no"]),
                call_id: text(&expected["call_id"]).into(),
                connection: text(&expected["connection"]).into(),
                method: method(text(&expected["method"])).unwrap(),
                url: text(&expected["url"]).into(),
                headers: headers
                    .iter()
                    .map(|pair| (text(&pair[0]).into(), text(&pair[1]).into()))
                    .collect(),
                body: case_bytes(expected, "body_b64"),
                stream: expected["purpose"] == "stream",
            };
            assert!(read == expected, "{}", case["why"]);
        }
    }

    #[test]
    fn a_run_out_of_time_is_known_by_its_sentence() {
        assert_eq!(out_of_time(1_000), "Execution timeout after 1000ms");
        for why in [out_of_time(1_000), waited_too_long(), caller_out_of_time()] {
            assert!(is_out_of_time(&why), "{why}");
        }
        let vectors = vectors("host_api");
        for case in vectors.cases("outcome_cases") {
            let Some(error) = case["outcome"]["error"].as_str() else {
                continue;
            };
            assert_eq!(is_out_of_time(error), case["end"] == "abandoned", "{case}");
        }
        let trap = "Reagent call failed for Execution timeout after 1000ms: no";
        assert!(!is_out_of_time(trap));
    }

    #[test]
    fn host_api_pins() {
        let vectors = vectors("host_api");
        let call = vectors
            .cases("calls")
            .iter()
            .find(|case| case["callback"] == "egress_pin")
            .unwrap();
        let answer: Json = serde_json::from_str(text(&call["answer"])).unwrap();
        let pinned = &answer["ok"];
        let pin = Pin {
            id: text(&pinned["id"]).into(),
            ask_no: integer(&pinned["ask_no"]),
            scheme: text(&pinned["scheme"]).into(),
            host: text(&pinned["host"]).into(),
            address: format!("{}:{}", text(&pinned["ip"]), pinned["port"])
                .parse()
                .unwrap(),
            expires_at: integer(&pinned["expires_at"]),
        };
        assert_eq!(write_ok(&pin.to_json()), text(&call["answer"]));
    }

    #[test]
    fn host_api_report() {
        let vectors = vectors("host_api");
        let report = vectors.section("report");
        for case in [report, &report["cross_member"], &report["memory"]] {
            let body = text(&case["body"]).as_bytes();
            let args = read_call(Callback::RunnerExited, body).unwrap();
            let exited = read_runner_exited(&args).unwrap();
            assert_eq!(
                exited.memory.is_some(),
                std::ptr::eq(case, &report["memory"])
            );
            assert_eq!(exited.refusal, None);
        }
        // Each code a service's report may carry, and none beside them.
        let mut carried = Vec::new();
        for case in crate::testkit::cases(&report["refusals"]) {
            let args = read_call(Callback::RunnerExited, text(&case["body"]).as_bytes()).unwrap();
            assert!(read_runner_exited(&args).unwrap().refusal.is_some());
            carried.push(args.get("refusal").unwrap().as_text().unwrap().to_owned());
        }
        let service = crate::testkit::vectors("worker_api");
        assert_eq!(
            service.section("report_refusals")["carried"],
            serde_json::json!(carried)
        );
        let refused = ["memory_refusals", "refusal_refusals"];
        for case in refused
            .map(|cases| crate::testkit::cases(&report[cases]))
            .concat()
        {
            let args = read_call(Callback::RunnerExited, text(&case["body"]).as_bytes()).unwrap();
            assert_eq!(read_runner_exited(&args), None, "{case}");
        }
    }

    #[test]
    fn host_api_frames() {
        let vectors = vectors("host_api");
        let frames = vectors.section("frame_cases");
        let named = fields(&vectors.cases("calls")[0]["fields"]).attempt;
        let keys = Arc::new(root().attempt_keys(&named).unwrap());
        for case in crate::testkit::cases(&frames["cases"]) {
            // As the runner holds it, beside the attempt it is for.
            let mut reader = Frames::shared(keys.clone(), text(&frames["call_id"]));
            let mut read = Vec::new();
            let mut error = None;
            for frame in case["frames"].as_array().unwrap() {
                let bytes = unhex(&frame["frame_hex"]);
                let (length, frame) = bytes.split_first_chunk::<4>().unwrap();
                let long = u32::from_be_bytes(*length) as usize > MAX_FRAME_BYTES;
                let next = if long {
                    Err(FrameRefusal::FrameTooLarge)
                } else {
                    reader.read(frame)
                };
                match next {
                    Ok(frame) => read.push(frame),
                    Err(why) => {
                        error = Some(why.name());
                        break;
                    }
                }
            }
            assert_eq!(error, case["expect"]["error"].as_str(), "{}", case["why"]);
            let expected = case["expect"]["read"].as_array().unwrap();
            assert_eq!(read.len(), expected.len(), "{}", case["why"]);
            for (read, expected) in read.iter().zip(expected) {
                let same = match read {
                    Frame::Head { status, headers } => {
                        expected["kind"] == "head"
                            && expected["status"] == *status
                            && expected["headers"] == serde_json::json!(headers)
                    }
                    Frame::Chunk(body) => *body == case_bytes(expected, "body_b64"),
                    Frame::End => expected["kind"] == "end",
                    Frame::Error { kind, message } => {
                        expected["type"] == *kind && expected["message"] == *message
                    }
                };
                assert!(same, "{}: {read:?}", case["why"]);
            }
        }
    }

    #[test]
    fn worker_auth_frames() {
        let vectors = vectors("worker_auth");
        let section = vectors.section("sealed_frames");
        let keys = {
            let host = super::tests::vectors("host_api");
            root()
                .attempt_keys(&fields(&host.cases("calls")[0]["fields"]).attempt)
                .unwrap()
        };
        let frames = crate::testkit::cases(&section["frames"]);
        let mut reader = Frames::new(&keys.seal, text(&section["call_id"]));
        let mut writer = Frames::new(&keys.seal, text(&section["call_id"]));
        for case in frames {
            let bytes = unhex(&case["frame_hex"]);
            // An answer that failed before its head stands alone.
            if case["seq"] == 0 {
                reader = Frames::new(&keys.seal, text(&case["call_id"]));
                writer = Frames::new(&keys.seal, text(&case["call_id"]));
            }
            // Each frame is the next of its answer: one out of its place is
            // never passed over.
            assert_eq!(reader.seq, integer(&case["seq"]), "{case}");
            let read = reader
                .read(&bytes[4..])
                .unwrap_or_else(|why| panic!("{case}: {why:?}"));
            let written = writer.write(&read, &iv(&case["iv_hex"])).unwrap();
            assert_eq!(hex(&written), text(&case["frame_hex"]));
        }
    }
}
