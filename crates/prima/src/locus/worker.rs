// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! WorkerAPI: what a home asks of its worker service, and the keys and
//! assignments it starts a run with.
//!
//! Every key comes from one root the home holds. A worker service holds its
//! worker key alone, and a runner its attempt's two, so neither signs what
//! another would accept.

use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::b64;
use crate::digest::Digest;
use crate::jcs;
use crate::json::{self, Members, Value, object};
use crate::locus::envelope::{self, Answer, Retry};
use crate::locus::pool::Held;
use crate::mac::{self, Envelope, Field, FieldType, InvalidField, Key, is_value};
use crate::seal::{self, IV_BYTES, Unsealable};
use crate::secret::{Secret, eq_ct};

pub(super) const LABEL: &str = "cyfr-locus/v1/runtime";
pub(super) const ASSIGN: &str = "cyfr-locus/v1/runtime/assign";
pub(super) const DISPATCH: &str = "cyfr-locus/v1/runtime/dispatch";
pub(super) const DISPATCH_SEAL: &str = "cyfr-locus/v1/runtime/dseal";
const POOL: &str = "cyfr-locus/v1/runtime/pool";
pub(super) const ATTEMPT_CALL: &str = "cyfr-locus/v1/runtime/call";
pub(super) const ATTEMPT_SEAL: &str = "cyfr-locus/v1/runtime/seal";
pub(super) const ATTEMPT_KEYS: &str = "cyfr-locus/v1/runtime/attempt-keys";

/// The attempt a run's keys are bound to, each id as the wire writes it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Attempt {
    pub athanor_id: String,
    pub execution_id: String,
    pub attempt: String,
    pub fence: u64,
    pub generation: u64,
    /// The worker service it was given to.
    pub service: String,
}

impl Attempt {
    pub(crate) fn fields(&self) -> [Field<'_>; 6] {
        [
            Field::Text(&self.athanor_id),
            Field::Text(&self.execution_id),
            Field::Text(&self.attempt),
            Field::Integer(self.fence),
            Field::Integer(self.generation),
            Field::Text(&self.service),
        ]
    }

    fn to_json(&self) -> Value {
        object([
            ("athanor_id", self.athanor_id.as_str().into()),
            ("execution_id", self.execution_id.as_str().into()),
            ("attempt", self.attempt.as_str().into()),
            ("fence", self.fence.into()),
            ("generation", self.generation.into()),
            ("service", self.service.as_str().into()),
        ])
    }

    fn from_json(value: &Value) -> Option<Self> {
        let members = value.as_object().filter(|members| members.len() == 6)?;
        let text = |name: &str| members.get(name)?.as_text().map(str::to_owned);
        let integer = |name: &str| members.get(name)?.as_integer();
        Some(Self {
            athanor_id: text("athanor_id")?,
            execution_id: text("execution_id")?,
            attempt: text("attempt")?,
            fence: integer("fence")?,
            generation: integer("generation")?,
            service: text("service")?,
        })
    }
}

/// The secret every runtime key of a home comes from.
pub struct Root(Key);

impl Root {
    pub fn new(key: Key) -> Self {
        Self(key)
    }

    fn named(&self, label: &str) -> Key {
        mac::derive(&self.0, label, &[]).expect("a label alone derives a key")
    }

    /// Signs assignments. The home alone holds it.
    pub fn assign_key(&self) -> Key {
        self.named(ASSIGN)
    }

    /// The one secret the worker service `service` holds.
    pub fn worker_key(&self, service: &str) -> Result<WorkerKey, InvalidField> {
        mac::derive(&self.0, LABEL, &[Field::Text(service)]).map(WorkerKey)
    }

    /// The two keys the runner of `attempt` holds.
    pub fn attempt_keys(&self, attempt: &Attempt) -> Result<AttemptKeys, InvalidField> {
        Ok(AttemptKeys {
            call: mac::derive(&self.0, ATTEMPT_CALL, &attempt.fields())?,
            seal: mac::derive(&self.0, ATTEMPT_SEAL, &attempt.fields())?,
        })
    }
}

/// A worker service's own secret.
pub struct WorkerKey(Key);

impl WorkerKey {
    /// Signs requests to the service, and its reports.
    pub fn dispatch(&self) -> Key {
        mac::derive(&self.0, DISPATCH, &[]).expect("a label alone derives a key")
    }

    /// Seals the keys of an attempt started on the service.
    pub fn dispatch_seal(&self) -> Key {
        mac::derive(&self.0, DISPATCH_SEAL, &[]).expect("a label alone derives a key")
    }

    /// Signs requests for the service's report of the memory it counted.
    pub fn pool(&self) -> Key {
        mac::derive(&self.0, POOL, &[]).expect("a label alone derives a key")
    }
}

/// What a runner signs its host calls with, and seals them with.
pub struct AttemptKeys {
    pub call: Key,
    pub seal: Key,
}

/// `keys` sealed for the worker service that starts `attempt`.
pub fn seal_attempt_keys(
    dispatch_seal: &Key,
    attempt: &Attempt,
    keys: &AttemptKeys,
    iv: &[u8; IV_BYTES],
) -> Result<String, InvalidField> {
    let plain = Zeroizing::new([*keys.call.expose_secret(), *keys.seal.expose_secret()].concat());
    let sealed = seal::seal(dispatch_seal, ATTEMPT_KEYS, &attempt.fields(), &plain, iv)?;
    let named = json::write(&attempt.to_json());
    Ok(format!("{}.{sealed}", b64::encode_url(named.as_bytes())))
}

/// The attempt and keys `seal_attempt_keys` sealed.
pub fn open_attempt_keys(
    dispatch_seal: &Key,
    sealed: &str,
) -> Result<(Attempt, AttemptKeys), Unsealable> {
    let (named, sealed) = sealed.split_once('.').ok_or(Unsealable)?;
    let attempt = b64::decode_url_carried(named)
        .and_then(|json| json::read_carried(&json).ok())
        .and_then(|value| Attempt::from_json(&value))
        .ok_or(Unsealable)?;
    let plain = seal::open(dispatch_seal, ATTEMPT_KEYS, &attempt.fields(), sealed)?;
    let (call, seal) = plain.split_first_chunk::<32>().ok_or(Unsealable)?;
    let seal: &[u8; 32] = seal.try_into().map_err(|_| Unsealable)?;
    let keys = AttemptKeys {
        call: Secret::new(*call),
        seal: Secret::new(*seal),
    };
    Ok((attempt, keys))
}

/// What a home asks of a worker service.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Callback {
    Start,
    Status,
    Kill,
}

impl Callback {
    pub const ALL: [Self; 3] = [Self::Start, Self::Status, Self::Kill];

    pub const fn name(self) -> &'static str {
        match self {
            Self::Start => "start",
            Self::Status => "status",
            Self::Kill => "kill",
        }
    }

    pub const fn route(self) -> &'static str {
        match self {
            Self::Start => "/worker/v1/start",
            Self::Status => "/worker/v1/status",
            Self::Kill => "/worker/v1/kill",
        }
    }

    pub const fn retry(self) -> Retry {
        match self {
            Self::Start => Retry::Never,
            Self::Status | Self::Kill => Retry::Idempotent,
        }
    }

    pub const fn timeout_ms(self) -> u64 {
        match self {
            Self::Start => 30_000,
            Self::Status | Self::Kill => 5_000,
        }
    }
}

/// The header fields of a request to a worker service and of its reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Dispatch {
    pub service: String,
    /// The service's own start, which it gives anew each time.
    pub boot: String,
    pub ts: u64,
    pub nonce: String,
}

const DISPATCH_FIELDS: [(&str, FieldType); 4] = [
    ("service", FieldType::Text),
    ("boot", FieldType::Text),
    ("ts", FieldType::Integer),
    ("nonce", FieldType::Text),
];

pub(super) const REQUEST: Envelope = Envelope {
    label: LABEL,
    kind: "request",
    fields: &DISPATCH_FIELDS,
};
pub(super) const REPORT: Envelope = Envelope {
    label: LABEL,
    kind: "report",
    fields: &DISPATCH_FIELDS,
};

/// Which way a header signed with a dispatch key goes. Neither verifies as
/// the other.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DispatchKind {
    /// The home's request to the service.
    Request,
    /// The service's report to the home.
    Report,
}

impl DispatchKind {
    const fn envelope(self) -> &'static Envelope {
        match self {
            Self::Request => &REQUEST,
            Self::Report => &REPORT,
        }
    }
}

impl Dispatch {
    fn fields(&self) -> [Field<'_>; 4] {
        [
            Field::Text(&self.service),
            Field::Text(&self.boot),
            Field::Integer(self.ts),
            Field::Text(&self.nonce),
        ]
    }

    /// The header over `body`.
    pub fn sign(&self, kind: DispatchKind, key: &Key, body: &[u8]) -> Result<String, InvalidField> {
        kind.envelope().sign(key, &self.fields(), body)
    }

    /// The fields a header names and the hash of the body it is for, its
    /// MAC checked under the key `key_of` finds for its service.
    pub fn verify(
        kind: DispatchKind,
        header: &str,
        now: u64,
        key_of: impl FnOnce(&str) -> Option<Key>,
    ) -> Result<(Self, Digest), mac::Unverified> {
        let envelope = kind.envelope();
        let read = envelope.parse(header)?;
        let dispatch = Self {
            service: read.text(0)?.to_owned(),
            boot: read.text(1)?.to_owned(),
            ts: read.integer(2)?,
            nonce: read.text(3)?.to_owned(),
        };
        if dispatch.ts.abs_diff(now) > mac::WINDOW_MS {
            return Err(mac::Unverified::OutsideWindow);
        }
        let key = key_of(&dispatch.service).ok_or(mac::Unverified::BadMac)?;
        envelope.verify(&key, &read, dispatch.ts, now)?;
        Ok((dispatch, read.body()))
    }
}

/// What a start hands a worker service.
#[derive(Clone)]
pub struct Start {
    pub assignment: Token,
    /// The JSON text the assignment's `input_digest` is of.
    pub input: String,
    pub sealed_keys: String,
}

impl std::fmt::Debug for Start {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a start with an input of {} bytes", self.input.len())
    }
}

impl Start {
    pub fn body(&self) -> String {
        let args = object([
            ("assignment", self.assignment.as_str().into()),
            ("input", self.input.as_str().into()),
            ("sealed_keys", self.sealed_keys.as_str().into()),
        ]);
        request(Callback::Start, &args)
    }
}

/// The body that asks for a run to be ended.
pub fn kill_body(execution_id: &str) -> String {
    request(
        Callback::Kill,
        &object([("execution_id", execution_id.into())]),
    )
}

pub fn status_body() -> String {
    request(Callback::Status, &object([]))
}

fn request(callback: Callback, args: &Value) -> String {
    let none = Members::new();
    envelope::write_request(callback.name(), args.as_object().unwrap_or(&none))
}

/// What a start or a kill is answered.
#[derive(Debug, Clone, PartialEq)]
pub enum Dispatched {
    Done,
    /// Nothing happened, and why.
    Refused(Refused),
    /// No answer that says: it may have happened.
    Lost,
}

/// Why a worker service did not do what it was asked. It did nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refused {
    /// By the name of the rule: the request's header does not verify, or
    /// what it asks is malformed or not there.
    Named(String),
    /// Its keeper starts no runner at all, and says why.
    Keeper(KeeperRefusal),
    /// Its keeper found no room for the runner, and says what holds the
    /// memory.
    NoMemory(Held),
}

/// Reads the answer of a start or a kill at its HTTP status. A 503 refuses
/// a start only when it says why: anything else in its place is a lost
/// answer, a report of memory that does not read among them.
pub fn read_dispatched(status: u16, body: &[u8]) -> Dispatched {
    match (status, envelope::read_answer(body)) {
        (200, Answer::Ok(Value::Bool(true))) => Dispatched::Done,
        (200 | 401, Answer::Refused { error, .. }) => Dispatched::Refused(Refused::Named(error)),
        (503, Answer::Refused { error, fields }) => {
            let refused = match error.as_str() {
                "no_memory" if fields.len() == 1 => fields
                    .get("held")
                    .and_then(Held::read)
                    .map(Refused::NoMemory),
                "unavailable" => KeeperRefusal::read(&Value::Object(fields)).map(Refused::Keeper),
                _ => None,
            };
            refused.map_or(Dispatched::Lost, Dispatched::Refused)
        }
        _ => Dispatched::Lost,
    }
}

/// What a status is answered: what the service holds, or its refusal of the
/// request, or nothing that says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reported {
    Status(Status),
    Refused(String),
    Lost,
}

/// Reads the answer of a status at its HTTP status.
pub fn read_reported(status: u16, body: &[u8]) -> Reported {
    match (status, envelope::read_answer(body)) {
        (200, Answer::Ok(value)) => Status::read(&value).map_or(Reported::Lost, Reported::Status),
        (200 | 401, Answer::Refused { error, .. }) => Reported::Refused(error),
        _ => Reported::Lost,
    }
}

/// Why a worker service starts no runner, for whoever runs the machine.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeeperRefusal {
    pub reason: String,
    pub message: String,
}

impl KeeperRefusal {
    fn read(value: &Value) -> Option<Self> {
        let members = value.as_object().filter(|members| members.len() == 2)?;
        let reason = members.get("reason")?.as_text()?;
        let message = members.get("message")?.as_text()?;
        let named = (1..=64).contains(&reason.len())
            && reason
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_');
        let said = (1..=1_024).contains(&message.len()) && !message.chars().any(char::is_control);
        (named && said).then(|| Self {
            reason: reason.to_owned(),
            message: message.to_owned(),
        })
    }
}

/// What a worker service holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Status {
    pub service: String,
    pub boot: String,
    pub busy: u64,
    pub fresh: u64,
    pub idle: u64,
    pub tainted: u64,
    pub attempts: Vec<String>,
    /// The memory each runner is bounded to, or none where nothing bounds
    /// it.
    pub memory_bytes: Option<u64>,
    pub refusal: Option<KeeperRefusal>,
}

impl Status {
    pub fn read(value: &Value) -> Option<Self> {
        let members = value.as_object().filter(|members| members.len() == 6)?;
        let runners = members
            .get("runners")?
            .as_object()
            .filter(|runners| runners.len() == 4)?;
        let count = |name: &str| runners.get(name)?.as_integer();
        let text = |name: &str| members.get(name)?.as_text().map(str::to_owned);
        Some(Self {
            service: text("service")?,
            boot: text("boot")?,
            busy: count("busy")?,
            fresh: count("fresh")?,
            idle: count("idle")?,
            tainted: count("tainted")?,
            attempts: members
                .get("attempts")?
                .as_list()?
                .iter()
                .map(|attempt| attempt.as_text().map(str::to_owned))
                .collect::<Option<_>>()?,
            memory_bytes: nullable(members.get("memory_bytes")?, positive)?,
            refusal: nullable(members.get("refusal")?, KeeperRefusal::read)?,
        })
    }
}

/// An assignment as it is handed over: `payload.mac`, both unpadded
/// base64url.
#[derive(Clone)]
pub struct Token(String);

impl PartialEq for Token {
    fn eq(&self, other: &Self) -> bool {
        eq_ct(self.0.as_bytes(), other.0.as_bytes())
    }
}

impl Eq for Token {}

impl Token {
    /// Text that may be a token. `Assignment::verify` says whether it is.
    pub fn from_wire(text: String) -> Self {
        Self(text)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for Token {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "an assignment of {} characters", self.0.len())
    }
}

/// The reagent an assignment runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reagent {
    /// `r:namespace.name:version`.
    pub reference: String,
    pub digest: Digest,
    pub declared_needs: Vec<String>,
    pub activation_digest: Option<Digest>,
    /// How many libraries are composed into it.
    pub libraries: u64,
}

/// The step of a turn that started a run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Step {
    pub id: String,
    pub generation: u64,
}

/// One attempt of one run, signed by the home that gives it out. Times are
/// Unix milliseconds.
#[derive(Clone, PartialEq)]
pub struct Assignment {
    pub attempt: Attempt,
    pub boot: String,
    /// Which opening gave it out. That opening alone answers its calls.
    pub member: String,
    pub host_url: Option<String>,
    pub issued_at: u64,
    pub claim_by: u64,
    pub parent_execution_id: Option<String>,
    pub root_execution_id: String,
    pub step: Option<Step>,
    pub actor: Value,
    pub authority: Value,
    pub reagent: Reagent,
    pub input_digest: Digest,
    pub timeout_ms: u64,
    pub deadline: u64,
    pub lease_until: u64,
}

impl std::fmt::Debug for Assignment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Assignment")
            .field("attempt", &self.attempt)
            .finish_non_exhaustive()
    }
}

/// The version an assignment carries as `v`.
const ASSIGNMENT_VERSION: u64 = 1;
const MAX_NEEDS: usize = 256;
const MAX_LIBRARIES: u64 = 2;

/// Why a token is no assignment of this home's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenRefusal {
    Malformed,
    BadMac,
    UnknownVersion,
    /// Its time to be claimed is past.
    ClaimExpired,
}

/// An assignment the wire cannot carry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unassignable;

impl Assignment {
    /// The token a worker service is started with.
    pub fn sign(&self, assign: &Key) -> Result<Token, Unassignable> {
        let wire = self.to_json();
        // What is given out reads back as what was meant.
        if Self::from_json(&wire).as_ref() != Ok(self) {
            return Err(Unassignable);
        }
        let payload = jcs::canonical(&wire).map_err(|_| Unassignable)?;
        let mac = mac::tag(assign, payload.as_bytes());
        Ok(Token(format!(
            "{}.{mac}",
            b64::encode_url(payload.as_bytes())
        )))
    }

    /// The assignment this home signed as `token`, still to be claimed at
    /// `now`.
    pub fn verify(token: &Token, assign: &Key, now: u64) -> Result<Self, TokenRefusal> {
        let (payload, mac) = split(token)?;
        if !eq_ct(mac::tag(assign, &payload).as_bytes(), mac.as_bytes()) {
            return Err(TokenRefusal::BadMac);
        }
        let assignment = Self::read(token)?;
        if now > assignment.claim_by {
            return Err(TokenRefusal::ClaimExpired);
        }
        Ok(assignment)
    }

    /// What `token` says, its MAC unchecked: a worker service reads one so.
    pub fn read(token: &Token) -> Result<Self, TokenRefusal> {
        let (payload, _) = split(token)?;
        let value = json::read_carried(&payload).map_err(|_| TokenRefusal::Malformed)?;
        Self::from_json(&value)
    }

    fn to_json(&self) -> Value {
        let mut members = Members::new();
        let mut put = |name: &str, value: Value| {
            members.insert(name.to_owned(), value);
        };
        put("v", ASSIGNMENT_VERSION.into());
        put("generation", self.attempt.generation.into());
        put("service", self.attempt.service.as_str().into());
        put("boot", self.boot.as_str().into());
        put("member", self.member.as_str().into());
        put("issued_at", self.issued_at.into());
        put("claim_by", self.claim_by.into());
        put("execution_id", self.attempt.execution_id.as_str().into());
        put("attempt", self.attempt.attempt.as_str().into());
        put("fence", self.attempt.fence.into());
        put("root_execution_id", self.root_execution_id.as_str().into());
        put("athanor_id", self.attempt.athanor_id.as_str().into());
        put("actor", self.actor.clone());
        put("authority", self.authority.clone());
        put("reagent", self.reagent.to_json());
        put(
            "input_digest",
            self.input_digest.to_string().as_str().into(),
        );
        put("timeout_ms", self.timeout_ms.into());
        put("deadline", self.deadline.into());
        put("lease_until", self.lease_until.into());
        if let Some(url) = &self.host_url {
            put("host_url", url.as_str().into());
        }
        if let Some(parent) = &self.parent_execution_id {
            put("parent_execution_id", parent.as_str().into());
        }
        if let Some(step) = &self.step {
            let generation = step.generation.into();
            put(
                "step",
                object([("id", step.id.as_str().into()), ("generation", generation)]),
            );
        }
        Value::Object(members)
    }

    fn from_json(value: &Value) -> Result<Self, TokenRefusal> {
        let members = value.as_object().ok_or(TokenRefusal::Malformed)?;
        match members.get("v") {
            Some(Value::Integer(version)) if version.as_u64() == Some(ASSIGNMENT_VERSION) => {}
            Some(Value::Integer(_)) => return Err(TokenRefusal::UnknownVersion),
            _ => return Err(TokenRefusal::Malformed),
        }
        Self::from_members(members).ok_or(TokenRefusal::Malformed)
    }

    fn from_members(members: &Members) -> Option<Self> {
        let mut reader = Reader { members, read: 1 };
        let assignment = Self {
            attempt: Attempt {
                athanor_id: reader.need("athanor_id", id)?,
                execution_id: reader.need("execution_id", id)?,
                attempt: reader.need("attempt", id)?,
                fence: reader.need("fence", positive)?,
                generation: reader.need("generation", positive)?,
                service: reader.need("service", id)?,
            },
            boot: reader.need("boot", id)?,
            member: reader.need("member", id)?,
            host_url: reader.may("host_url", |value| {
                let text = value.as_text()?;
                envelope::host_url(text)
                    .filter(|base| base.len() == text.len())
                    .map(str::to_owned)
            })?,
            issued_at: reader.need("issued_at", Value::as_integer)?,
            claim_by: reader.need("claim_by", Value::as_integer)?,
            parent_execution_id: reader.may("parent_execution_id", id)?,
            root_execution_id: reader.need("root_execution_id", id)?,
            step: reader.may("step", Step::from_json)?,
            actor: reader.need("actor", an_object)?,
            authority: reader.need("authority", an_object)?,
            reagent: reader.need("reagent", Reagent::from_json)?,
            input_digest: reader.need("input_digest", digest)?,
            timeout_ms: reader.need("timeout_ms", positive)?,
            deadline: reader.need("deadline", Value::as_integer)?,
            lease_until: reader.need("lease_until", Value::as_integer)?,
        };
        reader.done().then_some(assignment)
    }
}

/// Reads an object's members by name and knows when it holds one more.
struct Reader<'a> {
    members: &'a Members,
    read: usize,
}

impl Reader<'_> {
    fn need<T>(&mut self, name: &str, read: impl Fn(&Value) -> Option<T>) -> Option<T> {
        self.read += 1;
        read(self.members.get(name)?)
    }

    /// An absent member is none. A `null` is no way to leave one out.
    fn may<T>(&mut self, name: &str, read: impl Fn(&Value) -> Option<T>) -> Option<Option<T>> {
        match self.members.get(name) {
            None => Some(None),
            Some(value) => {
                self.read += 1;
                read(value).map(Some)
            }
        }
    }

    fn done(&self) -> bool {
        self.members.len() == self.read
    }
}

/// A member that is always there, and `null` when it holds nothing.
fn nullable<T>(value: &Value, read: impl Fn(&Value) -> Option<T>) -> Option<Option<T>> {
    if *value == Value::Null {
        Some(None)
    } else {
        read(value).map(Some)
    }
}

fn id(value: &Value) -> Option<String> {
    value
        .as_text()
        .filter(|text| is_value(text))
        .map(str::to_owned)
}

fn digest(value: &Value) -> Option<Digest> {
    Digest::parse(value.as_text()?).ok()
}

fn positive(value: &Value) -> Option<u64> {
    value.as_integer().filter(|value| *value > 0)
}

fn an_object(value: &Value) -> Option<Value> {
    value.as_object().map(|_| value.clone())
}

fn split(token: &Token) -> Result<(Vec<u8>, &str), TokenRefusal> {
    let read = || {
        let (payload, mac) = token.0.split_once('.')?;
        let payload = b64::decode_url(payload)?;
        (b64::decode_url(mac)?.len() == 32).then_some((payload, mac))
    };
    read().ok_or(TokenRefusal::Malformed)
}

impl Step {
    fn from_json(value: &Value) -> Option<Self> {
        let mut reader = Reader {
            members: value.as_object()?,
            read: 0,
        };
        let step = Self {
            id: reader.need("id", id)?,
            generation: reader.need("generation", Value::as_integer)?,
        };
        reader.done().then_some(step)
    }
}

/// A need's name: a lowercase letter, then up to 31 of `a-z0-9_-`.
fn is_need(text: &str) -> bool {
    let rest = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-');
    (1..=32).contains(&text.len())
        && text.as_bytes()[0].is_ascii_lowercase()
        && text.bytes().all(rest)
}

impl Reagent {
    fn to_json(&self) -> Value {
        let needs = self
            .declared_needs
            .iter()
            .map(|need| need.as_str().into())
            .collect();
        let mut members = Members::from([
            ("ref".to_owned(), self.reference.as_str().into()),
            ("digest".to_owned(), self.digest.to_string().as_str().into()),
            ("declared_needs".to_owned(), Value::List(needs)),
        ]);
        if let Some(digest) = &self.activation_digest {
            members.insert(
                "activation_digest".into(),
                digest.to_string().as_str().into(),
            );
        }
        // None is written as no member at all.
        if self.libraries > 0 {
            members.insert("libraries".into(), self.libraries.into());
        }
        Value::Object(members)
    }

    fn from_json(value: &Value) -> Option<Self> {
        let mut reader = Reader {
            members: value.as_object()?,
            read: 0,
        };
        let reagent = Self {
            reference: reader.need("ref", id)?,
            digest: reader.need("digest", digest)?,
            declared_needs: reader.need("declared_needs", |value| {
                let needs = value.as_list().filter(|needs| needs.len() <= MAX_NEEDS)?;
                let need = |need: &Value| {
                    need.as_text()
                        .filter(|text| is_need(text))
                        .map(str::to_owned)
                };
                needs.iter().map(need).collect()
            })?,
            activation_digest: reader.may("activation_digest", digest)?,
            libraries: reader
                .may("libraries", |value| {
                    positive(value).filter(|count| *count <= MAX_LIBRARIES)
                })?
                .unwrap_or(0),
        };
        reader.done().then_some(reagent)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{Vectors, hex, integer, text, unhex, vectors};

    type Json = serde_json::Value;

    fn key(hex: &Json) -> Key {
        Secret::new(unhex(hex).try_into().unwrap())
    }

    fn iv(hex: &Json) -> [u8; IV_BYTES] {
        unhex(hex).try_into().unwrap()
    }

    fn shown(key: &Key) -> String {
        hex(key.expose_secret())
    }

    fn attempt(value: &Json) -> Attempt {
        Attempt {
            athanor_id: text(&value["athanor_id"]).into(),
            execution_id: text(&value["execution_id"]).into(),
            attempt: text(&value["attempt"]).into(),
            fence: integer(&value["fence"]),
            generation: integer(&value["generation"]),
            service: text(&value["service"]).into(),
        }
    }

    fn dispatch(value: &Json) -> Dispatch {
        Dispatch {
            service: text(&value["service"]).into(),
            boot: text(&value["boot"]).into(),
            ts: integer(&value["ts"]),
            nonce: text(&value["nonce"]).into(),
        }
    }

    fn root(vectors: &Vectors) -> Root {
        Root::new(key(vectors.section("root_hex")))
    }

    #[test]
    fn the_key_of_a_service_s_report_is_locus_pool_json_s() {
        let wire = vectors("locus_pool").section("wire");
        let held: [u8; 32] = unhex(&wire["key_hex"]).try_into().unwrap();
        let pool = WorkerKey(Secret::new(held)).pool();
        let expected = unhex(&wire["services"]["runtime"]["pool_key_hex"]);
        assert_eq!(pool.expose_secret().as_slice(), expected);
    }

    #[test]
    fn worker_auth_sections() {
        vectors("worker_auth").assert_sections(
            &[
                "root_hex",
                "root_text",
                "keys",
                "service",
                "boot",
                "member",
                "attempt",
                "host_url",
                "assignment",
                "assignment_reads",
                "request",
                "report",
                "call",
                "sealed_call",
                "sealed_attempt_keys",
                "sealed_frames",
                "headers",
                "verify",
                "body_checks",
                "open_attempt_keys",
                "open_call",
            ],
            // What a worker service reads otherwise than its home.
            &["assignment_service_reads"],
        );
    }

    #[test]
    fn worker_auth_keys() {
        let vectors = vectors("worker_auth");
        let (root, keys) = (root(&vectors), vectors.section("keys"));
        let worker = root.worker_key(text(vectors.section("service"))).unwrap();
        let attempt_keys = root
            .attempt_keys(&attempt(vectors.section("attempt")))
            .unwrap();
        assert_eq!(shown(&root.assign_key()), text(&keys["assign_hex"]));
        assert_eq!(shown(&worker.0), text(&keys["worker_hex"]));
        assert_eq!(shown(&worker.dispatch()), text(&keys["dispatch_hex"]));
        assert_eq!(
            shown(&worker.dispatch_seal()),
            text(&keys["dispatch_seal_hex"])
        );
        assert_eq!(shown(&attempt_keys.call), text(&keys["attempt_call_hex"]));
        assert_eq!(shown(&attempt_keys.seal), text(&keys["attempt_seal_hex"]));

        let read =
            |text: &Json| mac::key_from_hex(&Secret::new(super::tests::text(text).to_owned()));
        let texts = vectors.section("root_text");
        for valid in texts["valid"].as_array().unwrap() {
            assert_eq!(
                shown(&read(valid).unwrap()),
                text(vectors.section("root_hex"))
            );
        }
        for invalid in texts["invalid"].as_array().unwrap() {
            assert!(read(invalid).is_none(), "{invalid}");
        }
    }

    #[test]
    fn worker_auth_assignment() {
        let vectors = vectors("worker_auth");
        let (assign, case) = (root(&vectors).assign_key(), vectors.section("assignment"));
        let token = Token(text(&case["token"]).to_owned());
        let now = integer(&case["now"]);
        let assignment = Assignment::verify(&token, &assign, now).unwrap();
        assert_eq!(assignment.sign(&assign), Ok(token.clone()));
        assert_eq!(assignment.member, text(vectors.section("member")));
        assert_eq!(
            assignment.host_url.as_deref(),
            Some(text(vectors.section("host_url")))
        );
        assert_eq!(
            jcs::canonical(&assignment.to_json()).unwrap(),
            text(&case["payload"])
        );

        let late = assignment.claim_by + 1;
        assert_eq!(
            Assignment::verify(&token, &assign, late),
            Err(TokenRefusal::ClaimExpired)
        );
        let other = Secret::new([1; 32]);
        assert_eq!(
            Assignment::verify(&token, &other, now),
            Err(TokenRefusal::BadMac)
        );
        let unbounded = Assignment {
            timeout_ms: 0,
            ..assignment
        };
        assert_eq!(unbounded.sign(&assign), Err(Unassignable));
    }

    #[test]
    fn worker_auth_assignment_reads() {
        let vectors = vectors("worker_auth");
        let reads = vectors.section("assignment_reads");
        for case in reads["valid"].as_array().unwrap() {
            let read = Assignment::read(&Token(text(&case["token"]).into()));
            assert!(read.is_ok(), "{}: {read:?}", case["why"]);
        }
        for case in reads["invalid"].as_array().unwrap() {
            let expected = match text(&case["reason"]) {
                "malformed" => TokenRefusal::Malformed,
                "unknown_version" => TokenRefusal::UnknownVersion,
                other => panic!("{other}"),
            };
            let read = Assignment::read(&Token(text(&case["token"]).into()));
            assert_eq!(read, Err(expected), "{}", case["why"]);
        }
    }

    #[test]
    fn worker_auth_attempt_keys() {
        let vectors = vectors("worker_auth");
        let root = root(&vectors);
        let dispatch_seal = root
            .worker_key(text(vectors.section("service")))
            .unwrap()
            .dispatch_seal();
        let case = vectors.section("sealed_attempt_keys");
        let named = attempt(vectors.section("attempt"));
        let keys = root.attempt_keys(&named).unwrap();
        let sealed = seal_attempt_keys(&dispatch_seal, &named, &keys, &iv(&case["iv_hex"]));
        assert_eq!(sealed.as_deref(), Ok(text(&case["sealed"])));

        for case in vectors.cases("open_attempt_keys") {
            let opened = open_attempt_keys(&dispatch_seal, text(&case["sealed"]));
            // A name nested past every other reader's depth: the carried one
            // takes it.
            if case.get("error").is_some() || case.get("go").is_some() {
                assert_eq!(opened.err(), Some(Unsealable), "{}", case["why"]);
                continue;
            }
            let (read, keys) = opened.unwrap_or_else(|_| panic!("{}", case["why"]));
            assert_eq!(read, attempt(&case["attempt"]));
            assert_eq!(shown(&keys.call), text(&case["call_hex"]));
            assert_eq!(shown(&keys.seal), text(&case["seal_hex"]));
        }
    }

    #[test]
    fn worker_auth_dispatch_headers() {
        let vectors = vectors("worker_auth");
        let root = root(&vectors);
        let key_of = |service: &str| Some(root.worker_key(service).ok()?.dispatch());
        for (kind, section) in [
            (DispatchKind::Request, "request"),
            (DispatchKind::Report, "report"),
        ] {
            let case = vectors.section(section);
            let fields = Dispatch {
                service: text(vectors.section("service")).into(),
                boot: text(vectors.section("boot")).into(),
                ts: integer(&case["ts"]),
                nonce: text(&case["nonce"]).into(),
            };
            let body = text(&case["body"]).as_bytes();
            let key = key_of(&fields.service).unwrap();
            assert_eq!(
                fields.sign(kind, &key, body).as_deref(),
                Ok(text(&case["header"]))
            );
            let canonical = kind
                .envelope()
                .canonical(&fields.fields(), &Digest::of(body).hex());
            assert_eq!(canonical.as_deref(), Ok(text(&case["canonical"])));

            let mut held = 0;
            let headers = vectors.section("headers");
            let cases = [
                &headers["accepted"],
                &headers["refused"],
                vectors.section("verify"),
            ];
            for case in cases
                .into_iter()
                .flat_map(|cases| cases.as_array().unwrap())
            {
                if case["kind"] != section {
                    continue;
                }
                held += 1;
                let read =
                    Dispatch::verify(kind, text(&case["header"]), integer(&case["now"]), key_of);
                match case.get("error").and_then(Json::as_str) {
                    Some(error) => assert_eq!(read.map_err(named), Err(error), "{}", case["why"]),
                    None => {
                        let (read, body) =
                            read.unwrap_or_else(|why| panic!("{}: {why:?}", case["why"]));
                        assert_eq!(read, dispatch(&case["fields"]), "{}", case["why"]);
                        assert_eq!(body.hex(), text(&case["body_hash"]), "{}", case["why"]);
                    }
                }
            }
            assert!(held > 30, "{held} {section} headers");
        }
    }

    fn named(why: mac::Unverified) -> &'static str {
        why.name()
    }

    #[test]
    fn worker_api() {
        let vectors = vectors("worker_api");
        vectors.assert_sections(
            &[
                "version",
                "routes",
                "retries",
                "timeouts_ms",
                "requests",
                "status",
                "max_body_bytes",
                "window_ms",
                "request_bodies",
                "answers",
                "answer_writes",
                "base_urls",
                "host_urls",
            ],
            // A worker service's own side: how its listener answers, what a
            // report of its runners holds and which nonces it remembers.
            &[
                "listener",
                "starts",
                "max_report_attempts",
                "keeper_refusals",
                "report_refusals",
                "nonces",
            ],
        );
        assert_eq!(vectors.section("version"), envelope::VERSION);
        assert_eq!(vectors.section("max_body_bytes"), envelope::MAX_BODY_BYTES);
        assert_eq!(vectors.section("window_ms"), mac::WINDOW_MS);
        assert_eq!(
            vectors.section("routes").as_object().unwrap().len(),
            Callback::ALL.len()
        );
        for callback in Callback::ALL {
            let name = callback.name();
            assert_eq!(vectors.section("routes")[name], callback.route());
            assert_eq!(vectors.section("timeouts_ms")[name], callback.timeout_ms());
            assert_eq!(vectors.section("retries")[name], callback.retry().name());
        }
    }

    #[test]
    fn worker_api_requests() {
        let auth = vectors("worker_auth");
        let key = root(&auth)
            .worker_key(text(auth.section("service")))
            .unwrap()
            .dispatch();
        for case in vectors("worker_api").cases("requests") {
            let sent: Json = serde_json::from_str(text(&case["body"])).unwrap();
            let args = &sent["args"];
            let body = match text(&case["callback"]) {
                "start" => Start {
                    assignment: Token(text(&args["assignment"]).into()),
                    input: text(&args["input"]).into(),
                    sealed_keys: text(&args["sealed_keys"]).into(),
                }
                .body(),
                "kill" => kill_body(text(&args["execution_id"])),
                "status" => status_body(),
                other => panic!("{other}"),
            };
            assert_eq!(body, text(&case["body"]));
            let header =
                dispatch(&case["fields"]).sign(DispatchKind::Request, &key, body.as_bytes());
            assert_eq!(header.as_deref(), Ok(text(&case["header"])));

            let answer = text(&case["answer"]).as_bytes();
            let refusals = case["refusals"].as_array().unwrap().iter().map(|refusal| {
                let status = u16::try_from(integer(&refusal["status"])).unwrap();
                (status, text(&refusal["answer"]).as_bytes())
            });
            if case["callback"] == "status" {
                let Reported::Status(status) = read_reported(200, answer) else {
                    panic!("a status is answered")
                };
                assert_eq!(status.service, text(auth.section("service")));
                let read: Vec<_> = refusals
                    .map(|(status, answer)| read_reported(status, answer))
                    .collect();
                let refused = |name: &str| Reported::Refused(name.into());
                assert_eq!(
                    read,
                    ["bad_mac", "unknown_version", "replayed"].map(refused)
                );
                continue;
            }
            assert_eq!(read_dispatched(200, answer), Dispatched::Done);
            let read: Vec<_> = refusals
                .map(|(status, answer)| read_dispatched(status, answer))
                .collect();
            let refused = |name: &str| Dispatched::Refused(Refused::Named(name.into()));
            let expected = if case["callback"] == "kill" {
                ["not_found", "bad_mac", "unknown_version", "replayed"]
                    .map(refused)
                    .to_vec()
            } else {
                vec![
                    refused("malformed"),
                    Dispatched::Refused(Refused::Keeper(KeeperRefusal {
                        reason: "memory_unavailable".into(),
                        message: "writable-cgroups=true is missing".into(),
                    })),
                    // No reason, one of no code's shape, and one beside a
                    // member more.
                    Dispatched::Lost,
                    Dispatched::Lost,
                    Dispatched::Lost,
                    Dispatched::Refused(Refused::NoMemory(Held {
                        need: 41_943_040,
                        free: 0,
                        mine: vec![],
                        others_bytes: 2_147_483_648,
                    })),
                    // A sentence beside the report, and nothing at all.
                    Dispatched::Lost,
                    Dispatched::Lost,
                    refused("bad_mac"),
                    refused("unknown_version"),
                    refused("replayed"),
                ]
            };
            assert_eq!(read, expected);
        }
    }

    #[test]
    fn a_report_of_memory_that_does_not_read_is_a_lost_answer() {
        let answer = |held: &str| format!(r#"{{"v":4,"error":"no_memory","held":{held}}}"#);
        let holding = r#"{"free":1,"mine":[HOLDING],"need":2,"others_bytes":3}"#;
        let mine = answer(&holding.replace("HOLDING", r#"{"kind":"run","bytes":4}"#));
        assert!(matches!(
            read_dispatched(503, mine.as_bytes()),
            Dispatched::Refused(Refused::NoMemory(Held { need: 2, .. }))
        ));
        for held in [
            "{}".to_owned(),
            "null".to_owned(),
            r#"{"free":-1,"mine":[],"need":2,"others_bytes":3}"#.to_owned(),
            r#"{"free":1,"mine":[],"need":2}"#.to_owned(),
            holding.replace("HOLDING", r#"{"kind":"browser","bytes":4}"#),
            holding.replace("HOLDING", r#"{"kind":"run","bytes":4,"athanor":"a"}"#),
        ] {
            let read = read_dispatched(503, answer(&held).as_bytes());
            assert_eq!(read, Dispatched::Lost, "{held}");
        }
    }

    #[test]
    fn worker_api_status() {
        let vectors = vectors("worker_api");
        let read =
            |case: &Json| Status::read(&json::read(case["wire"].to_string().as_bytes()).unwrap());
        for case in vectors.section("status")["valid"].as_array().unwrap() {
            let status = read(case).unwrap_or_else(|| panic!("{}", case["why"]));
            assert_eq!(status.memory_bytes, case["wire"]["memory_bytes"].as_u64());
            assert_eq!(
                status.refusal.is_some(),
                case["wire"]["refusal"].is_object()
            );
        }
        for case in vectors.section("status")["invalid"].as_array().unwrap() {
            assert_eq!(read(case), None, "{}", case["why"]);
        }
    }
}
