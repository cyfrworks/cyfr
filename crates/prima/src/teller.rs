// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-teller/v1`: what `cyfrd` asks of `cyfr-teller` and is answered,
//! one job for each connection.
//!
//! A frame is a 4-byte big-endian length, one kind byte and its payload.
//! The length counts the payload alone, at most `MAX_FRAME_BYTES`. A
//! control frame is one JSON document in its canonical form (RFC 8785) and
//! no other, and a data frame raw bytes, of which there is one at least.
//!
//! The home speaks first, with its job. What follows is
//!
//! ```text
//! hello   ──►            ◄── hello
//! seal    ──►            ◄── sealed
//! send    ──► data… end  ◄── head  data… end
//! ```
//!
//! A `send` always has a body and it always ends, an empty one at once. The
//! head may come before the request's body has ended, and `refused` in the
//! place of any frame the teller has still to send: it is the last.
//!
//! Each end holds at most `MAX_IN_FLIGHT_BYTES` of data the other has not
//! acknowledged. An `ack` counts the data an end has taken since its last
//! one, and is owed after every `ACK_BYTES`. Control frames take no credit.
//! A frame this does not allow ends the connection.

use std::net::SocketAddr;

use serde::{Deserialize, Serialize};

use crate::dest::{Destination, Method};
use crate::digest::Digest;
use crate::id::{Activation, AthanorId, EntryId, Generation, HomeId, RunId};
use crate::jcs;
use crate::json;

/// The wire's version, the first member of `hello`.
pub const VERSION: &str = "cyfr-teller/v1";

/// The most bytes one frame's payload spans.
pub const MAX_FRAME_BYTES: usize = 64 * 1024;

/// The most unacknowledged bytes either side holds in flight.
pub const MAX_IN_FLIGHT_BYTES: usize = 1024 * 1024;

/// How many bytes an end takes before it owes an `ack`. A sender that waits
/// for room for one more frame has always sent this much.
pub const ACK_BYTES: usize = 256 * 1024;

const _: () = assert!(ACK_BYTES + MAX_FRAME_BYTES <= MAX_IN_FLIGHT_BYTES);

/// What a credential is. It decides what may be done with it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CredentialKind {
    ApiKey,
    Bundle,
    Oauth,
    OauthClient,
    Registry,
    Chat,
    Signing,
}

/// The account an OAuth credential was authorized with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OauthBinding {
    pub token_endpoint: String,
    pub client_id: String,
}

/// The canonical form of what `value` serializes to, or none when it has
/// none.
fn canonical(value: &impl Serialize) -> Option<String> {
    let text = serde_json::to_string(value).ok()?;
    let value = json::read(text.as_bytes()).ok()?;
    jcs::canonical(&value).ok()
}

/// What a secret was sealed for. Its canonical JSON is the additional data
/// of every seal, so a sealed secret opens under exactly these facts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Binding {
    pub home: HomeId,
    pub athanor: AthanorId,
    pub entry: EntryId,
    pub revision: u64,
    pub kind: CredentialKind,
    pub destination: Destination,
    pub disclosable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub oauth: Option<OauthBinding>,
}

/// A binding with no canonical form: its revision is past 2^53.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unbindable;

impl Binding {
    /// The bytes a seal is bound to.
    pub fn canonical(&self) -> Result<String, Unbindable> {
        canonical(self).ok_or(Unbindable)
    }

    /// What a person's confirmation names, so that what they signed, what
    /// they saw and what is stored are one thing.
    pub fn digest(&self) -> Result<Digest, Unbindable> {
        Ok(Digest::of(self.canonical()?.as_bytes()))
    }

    /// Whether this only narrows `other`: the same credential, revision and
    /// account, to no more places, and disclosable only if it was.
    pub fn is_within(&self, other: &Self) -> bool {
        self.home == other.home
            && self.athanor == other.athanor
            && self.entry == other.entry
            && self.revision == other.revision
            && self.kind == other.kind
            && self.oauth == other.oauth
            && self.destination.is_within(&other.destination)
            && (other.disclosable || !self.disclosable)
    }
}

/// Text holding `{}` exactly once, where the credential goes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct Template(String);

/// Text that holds `{}` never, or more than once.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidTemplate;

impl std::fmt::Display for InvalidTemplate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a template holds {} exactly once")
    }
}

impl std::error::Error for InvalidTemplate {}

impl Template {
    pub fn parse(text: &str) -> Result<Self, InvalidTemplate> {
        (text.matches("{}").count() == 1)
            .then(|| Self(text.to_owned()))
            .ok_or(InvalidTemplate)
    }

    /// What comes before the credential and after it.
    pub fn halves(&self) -> (&str, &str) {
        self.0.split_once("{}").unwrap_or((&self.0, ""))
    }
}

impl TryFrom<String> for Template {
    type Error = InvalidTemplate;

    fn try_from(text: String) -> Result<Self, InvalidTemplate> {
        Self::parse(&text)
    }
}

impl From<Template> for String {
    fn from(template: Template) -> Self {
        template.0
    }
}

/// Where in a request the credential goes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "in", rename_all = "snake_case", deny_unknown_fields)]
pub enum Placement {
    /// `authorization: Bearer {}`.
    Header {
        name: String,
        template: Template,
    },
    Query {
        name: String,
        template: Template,
    },
    /// The path itself, `/bot{}/sendMessage`: a chat platform's token and
    /// no other kind.
    Path {
        template: Template,
    },
}

impl Placement {
    /// Whether a credential of `kind` may be placed here.
    pub fn takes(&self, kind: CredentialKind) -> bool {
        match (self, kind) {
            (_, CredentialKind::OauthClient | CredentialKind::Signing) => false,
            (Self::Path { .. }, CredentialKind::Chat) => true,
            (
                Self::Path { .. },
                CredentialKind::ApiKey
                | CredentialKind::Bundle
                | CredentialKind::Oauth
                | CredentialKind::Registry,
            ) => false,
            (
                Self::Header { .. } | Self::Query { .. },
                CredentialKind::ApiKey
                | CredentialKind::Bundle
                | CredentialKind::Oauth
                | CredentialKind::Registry
                | CredentialKind::Chat,
            ) => true,
        }
    }
}

/// Who a disclosed value is sealed to. No job answers one unsealed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "to", rename_all = "snake_case", deny_unknown_fields)]
pub enum Recipient {
    /// One attempt of a run.
    Runner { run: RunId, attempt: Generation },
    /// One program session.
    Session { session: String, version: u64 },
}

/// An envelope as the home stores it: bytes nobody but the teller opens.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Envelope(pub String);

impl std::fmt::Debug for Envelope {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "an envelope of {} characters", self.0.len())
    }
}

/// A secret as a browser sealed it to the teller's intake key.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sealed {
    /// Which intake key.
    pub kid: String,
    /// HPKE's encapsulated key and ciphertext, each unpadded base64url.
    pub enc: String,
    pub ciphertext: String,
}

impl std::fmt::Debug for Sealed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a secret sealed to {}", self.kid)
    }
}

/// The key a browser seals a secret to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct IntakeKey {
    pub kid: String,
    /// The uncompressed P-256 point, unpadded base64url.
    pub public_key: String,
}

/// A request's head, before the credential is placed.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RequestHead {
    pub method: Method,
    pub url: String,
    pub headers: Vec<(String, String)>,
}

/// A URL's query and a header's value can carry what a log must not.
impl std::fmt::Debug for RequestHead {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a {:?} of {} headers", self.method, self.headers.len())
    }
}

/// What one request may take.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SendLimits {
    pub request_bytes: u64,
    pub response_bytes: u64,
    pub timeout_ms: u64,
}

/// One job: the first frame of a connection. Every job but a probe names
/// the opening that asks, and an older one is refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "job", rename_all = "snake_case", deny_unknown_fields)]
pub enum Job {
    /// Reads the floor. With `probe` it reads and raises nothing.
    Hello {
        v: String,
        home: HomeId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        opening: Option<Opening>,
    },
    /// Seals what a browser sealed, for keeping.
    Seal {
        generation: Generation,
        binding: Binding,
        sealed: Sealed,
    },
    /// Sends one request with the credential placed in it. The request's
    /// body follows as data frames, and then `end`.
    Send {
        generation: Generation,
        binding: Box<Binding>,
        envelope: Envelope,
        head: RequestHead,
        /// The address the caller pinned. The teller resolves no name.
        address: SocketAddr,
        placement: Placement,
        limits: SendLimits,
    },
}

/// The opening a `hello` raises the floor to. Without one it is a probe.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Opening {
    pub activation: Activation,
    pub generation: Generation,
}

/// What a job is answered. `Head` is followed by the body as data frames
/// and then `end`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "answer", rename_all = "snake_case", deny_unknown_fields)]
pub enum Answer {
    Hello {
        v: String,
        /// The highest generation served before this call, or none yet.
        floor: Option<Generation>,
        intake: IntakeKey,
    },
    Sealed {
        envelope: Envelope,
    },
    /// The response with the credential masked.
    Head {
        status: u16,
        headers: Vec<(String, String)>,
    },
    Refused {
        why: TellerRefusal,
    },
}

/// Which answer it is, and how many headers a head has: one can carry what
/// a log must not.
impl std::fmt::Debug for Answer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Hello { v, floor, .. } => write!(f, "{v} at floor {floor:?}"),
            Self::Sealed { envelope } => write!(f, "{envelope:?}"),
            Self::Head { status, headers } => {
                write!(f, "a head of status {status} and {} headers", headers.len())
            }
            Self::Refused { why } => write!(f, "refused: {why:?}"),
        }
    }
}

/// What either end says of the bodies in flight.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "flow", rename_all = "snake_case", deny_unknown_fields)]
pub enum Flow {
    /// The sender's body is whole: no data follows.
    End,
    /// The sender took this many more bytes of the other end's body.
    Ack { bytes: u64 },
}

/// Why the teller did not do a job. It names the rule and never what an
/// envelope holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TellerRefusal {
    /// The job's first frame, or its order, is none this wire has.
    Malformed,
    UnknownVersion,
    /// The opening is older than one already served.
    StaleGeneration,
    /// The job is another home's.
    OtherHome,
    /// The secret was sealed for other facts than these.
    BindingMismatch,
    /// The kind of credential does not do this job, or not placed so.
    KindRefused,
    /// The request goes outside the credential's destination.
    DestinationMismatch,
    /// The address is one that is never dialed.
    AddressRefused,
    /// A header only the client making the request sets.
    HeaderRefused,
    /// Past one of the job's limits.
    TooLarge,
    Timeout,
    /// The other end's certificate is not its host's.
    TlsFailed,
    ConnectFailed,
    /// The response was encoded, so a credential in it could not be masked.
    Unmaskable,
    Internal,
}

/// What a control frame says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Control {
    Job(Job),
    Answer(Answer),
    Flow(Flow),
}

/// Why a frame is none of this wire's. Whoever meets one closes the
/// connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WireRefusal {
    /// A payload past `MAX_FRAME_BYTES`.
    TooLarge,
    UnknownKind,
    /// A greeting at another version of this wire.
    UnknownVersion,
    /// No document of this wire, or one in another form than its canonical.
    Malformed,
    /// A frame that has no place here.
    OutOfOrder,
    /// Data past the credit its sender had, or an `ack` of what was never
    /// sent.
    PastCredit,
}

impl WireRefusal {
    pub const fn name(self) -> &'static str {
        match self {
            Self::TooLarge => "too_large",
            Self::UnknownKind => "unknown_kind",
            Self::UnknownVersion => "unknown_version",
            Self::Malformed => "malformed",
            Self::OutOfOrder => "out_of_order",
            Self::PastCredit => "past_credit",
        }
    }
}

impl std::fmt::Display for WireRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "a frame of the teller's wire is refused: {}",
            self.name()
        )
    }
}

impl std::error::Error for WireRefusal {}

impl Control {
    /// The payload of the frame that says this.
    pub fn encode(&self) -> Result<String, WireRefusal> {
        match self {
            Self::Job(job) => canonical(job),
            Self::Answer(answer) => canonical(answer),
            Self::Flow(flow) => canonical(flow),
        }
        .ok_or(WireRefusal::Malformed)
    }

    /// What `payload` says. The version is read before anything else of a
    /// greeting, and bytes that are not what `encode` writes are refused.
    pub fn decode(payload: &[u8]) -> Result<Self, WireRefusal> {
        let value = json::read(payload).map_err(|_| WireRefusal::Malformed)?;
        if value
            .get("v")
            .is_some_and(|version| version.as_text() != Some(VERSION))
        {
            return Err(WireRefusal::UnknownVersion);
        }
        let has = |tag: &str| value.get(tag).is_some();
        let read = match (has("job"), has("answer"), has("flow")) {
            (true, false, false) => serde_json::from_slice(payload).map(Self::Job),
            (false, true, false) => serde_json::from_slice(payload).map(Self::Answer),
            (false, false, true) => serde_json::from_slice(payload).map(Self::Flow),
            _ => return Err(WireRefusal::Malformed),
        }
        .map_err(|_| WireRefusal::Malformed)?;
        if read.encode()?.as_bytes() == payload {
            Ok(read)
        } else {
            Err(WireRefusal::Malformed)
        }
    }
}

/// The kind byte of a frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameKind {
    Control,
    Data,
}

/// The bytes before every frame's payload.
pub const FRAME_HEAD_BYTES: usize = 5;

impl FrameKind {
    /// The five bytes before a payload of `length` bytes.
    fn head(self, length: usize) -> Result<[u8; FRAME_HEAD_BYTES], WireRefusal> {
        let length = u32::try_from(length)
            .ok()
            .filter(|length| *length as usize <= MAX_FRAME_BYTES)
            .ok_or(WireRefusal::TooLarge)?;
        let [a, b, c, d] = length.to_be_bytes();
        let kind = match self {
            Self::Control => b'c',
            Self::Data => b'd',
        };
        Ok([a, b, c, d, kind])
    }

    /// The kind and payload length five bytes name, held to the bound
    /// before anything is allocated for it.
    pub fn read(head: [u8; FRAME_HEAD_BYTES]) -> Result<(Self, usize), WireRefusal> {
        let [a, b, c, d, kind] = head;
        let kind = match kind {
            b'c' => Self::Control,
            b'd' => Self::Data,
            _ => return Err(WireRefusal::UnknownKind),
        };
        let length = u32::from_be_bytes([a, b, c, d]) as usize;
        if length > MAX_FRAME_BYTES {
            Err(WireRefusal::TooLarge)
        } else {
            Ok((kind, length))
        }
    }
}

/// One frame.
#[derive(Clone, PartialEq, Eq)]
pub enum Frame {
    Control(Box<Control>),
    Data(Vec<u8>),
}

/// What a control frame says, and how much a data frame holds.
impl std::fmt::Debug for Frame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Control(control) => std::fmt::Debug::fmt(control, f),
            Self::Data(bytes) => write!(f, "{} bytes of data", bytes.len()),
        }
    }
}

impl From<Job> for Frame {
    fn from(job: Job) -> Self {
        Self::Control(Box::new(Control::Job(job)))
    }
}

impl From<Answer> for Frame {
    fn from(answer: Answer) -> Self {
        Self::Control(Box::new(Control::Answer(answer)))
    }
}

impl From<Flow> for Frame {
    fn from(flow: Flow) -> Self {
        Self::Control(Box::new(Control::Flow(flow)))
    }
}

impl Frame {
    /// The frame's bytes, its head first.
    pub fn write(&self) -> Result<Vec<u8>, WireRefusal> {
        let encoded;
        let (kind, payload) = match self {
            Self::Control(control) => {
                encoded = control.encode()?;
                (FrameKind::Control, encoded.as_bytes())
            }
            Self::Data(bytes) if bytes.is_empty() => return Err(WireRefusal::Malformed),
            Self::Data(bytes) => (FrameKind::Data, bytes.as_slice()),
        };
        Ok([kind.head(payload.len())?.as_slice(), payload].concat())
    }

    /// The frame of `kind` whose payload this is.
    pub fn read(kind: FrameKind, payload: Vec<u8>) -> Result<Self, WireRefusal> {
        match kind {
            FrameKind::Control => Ok(Self::Control(Box::new(Control::decode(&payload)?))),
            FrameKind::Data if payload.is_empty() => Err(WireRefusal::Malformed),
            FrameKind::Data => Ok(Self::Data(payload)),
        }
    }
}

/// An end of a connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    /// `cyfrd`, which asks.
    Home,
    Teller,
}

/// One end's body, as the frames so far have it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
struct Body {
    /// Whether data may be sent.
    open: bool,
    in_flight: usize,
}

/// How far an answer has come.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Asked {
    /// Nothing is asked yet.
    Nothing,
    Hello,
    Seal,
    Send,
    /// A `send` whose head is out.
    Answering,
    /// The answer's last frame is out.
    Done,
}

/// The order and the credit of one connection. Each end keeps its own and
/// passes every frame through it, those it sends before it sends them and
/// those it receives before it acts on them, so both refuse the same ones.
#[derive(Debug)]
pub struct Exchange {
    asked: Asked,
    home: Body,
    teller: Body,
}

impl Default for Exchange {
    fn default() -> Self {
        Self::new()
    }
}

impl Exchange {
    pub fn new() -> Self {
        Self {
            asked: Asked::Nothing,
            home: Body::default(),
            teller: Body::default(),
        }
    }

    /// Whether the job is answered whole. Nothing follows.
    pub fn done(&self) -> bool {
        self.asked == Asked::Done
    }

    /// How many bytes of data `from` may send now.
    pub fn room(&self, from: End) -> usize {
        let body = match from {
            End::Home => &self.home,
            End::Teller => &self.teller,
        };
        if body.open && !self.done() {
            MAX_IN_FLIGHT_BYTES - body.in_flight
        } else {
            0
        }
    }

    /// Takes the next frame, which `from` sends. A refused one changes
    /// nothing.
    pub fn pass(&mut self, from: End, frame: &Frame) -> Result<(), WireRefusal> {
        if self.done() {
            return Err(WireRefusal::OutOfOrder);
        }
        match frame {
            Frame::Data(bytes) => self.data(from, bytes.len()),
            Frame::Control(control) => match control.as_ref() {
                Control::Job(job) => self.job(from, job),
                Control::Answer(answer) => self.answer(from, answer),
                Control::Flow(Flow::End) => self.end(from),
                Control::Flow(Flow::Ack { bytes }) => self.ack(from, *bytes),
            },
        }
    }

    fn sent_by(&mut self, end: End) -> &mut Body {
        match end {
            End::Home => &mut self.home,
            End::Teller => &mut self.teller,
        }
    }

    fn job(&mut self, from: End, job: &Job) -> Result<(), WireRefusal> {
        if (from, self.asked) != (End::Home, Asked::Nothing) {
            return Err(WireRefusal::OutOfOrder);
        }
        self.asked = match job {
            Job::Hello { .. } => Asked::Hello,
            Job::Seal { .. } => Asked::Seal,
            Job::Send { .. } => Asked::Send,
        };
        self.home.open = self.asked == Asked::Send;
        Ok(())
    }

    fn answer(&mut self, from: End, answer: &Answer) -> Result<(), WireRefusal> {
        self.asked = match (from, self.asked, answer) {
            (End::Teller, Asked::Hello, Answer::Hello { .. })
            | (End::Teller, Asked::Seal, Answer::Sealed { .. })
            | (
                End::Teller,
                Asked::Hello | Asked::Seal | Asked::Send | Asked::Answering,
                Answer::Refused { .. },
            ) => Asked::Done,
            (End::Teller, Asked::Send, Answer::Head { .. }) => {
                self.teller.open = true;
                Asked::Answering
            }
            _ => return Err(WireRefusal::OutOfOrder),
        };
        Ok(())
    }

    fn data(&mut self, from: End, bytes: usize) -> Result<(), WireRefusal> {
        let body = self.sent_by(from);
        if !body.open {
            return Err(WireRefusal::OutOfOrder);
        }
        let in_flight = body.in_flight + bytes;
        if in_flight > MAX_IN_FLIGHT_BYTES {
            return Err(WireRefusal::PastCredit);
        }
        body.in_flight = in_flight;
        Ok(())
    }

    fn end(&mut self, from: End) -> Result<(), WireRefusal> {
        let body = self.sent_by(from);
        if !body.open {
            return Err(WireRefusal::OutOfOrder);
        }
        body.open = false;
        if from == End::Teller {
            self.asked = Asked::Done;
        }
        Ok(())
    }

    /// `from` took data of the other end's. It may still say so once that
    /// body has ended.
    fn ack(&mut self, from: End, bytes: u64) -> Result<(), WireRefusal> {
        let body = self.sent_by(match from {
            End::Home => End::Teller,
            End::Teller => End::Home,
        });
        let taken = usize::try_from(bytes)
            .ok()
            .filter(|taken| (1..=body.in_flight).contains(taken))
            .ok_or(WireRefusal::PastCredit)?;
        body.in_flight -= taken;
        Ok(())
    }
}

/// What an end owes the other for the data it takes.
#[derive(Debug, Default)]
pub struct Owed {
    bytes: usize,
}

impl Owed {
    /// Counts `bytes` more as taken: no longer held, but passed on. Answers
    /// the `ack` to send, once one is owed.
    pub fn take(&mut self, bytes: usize) -> Option<Flow> {
        self.bytes += bytes;
        if self.bytes < ACK_BYTES {
            return None;
        }
        let bytes = std::mem::take(&mut self.bytes) as u64;
        Some(Flow::Ack { bytes })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dest::{HostPattern, Scheme};
    use crate::testkit::{integer, own_vectors, text, unhex};

    fn binding() -> Binding {
        Binding {
            home: HomeId::parse("abcdefghijklmnop").unwrap(),
            athanor: AthanorId::parse("ath_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
            entry: EntryId::parse("ent_01a09fee-045b-770b-b745-a62792bb8799").unwrap(),
            revision: 1,
            kind: CredentialKind::ApiKey,
            destination: Destination {
                hosts: vec![HostPattern::parse("api.openai.com").unwrap()],
                scheme: Scheme::Https,
                port: 443,
                methods: vec![Method::Post],
                paths: vec![],
            },
            disclosable: false,
            oauth: None,
        }
    }

    #[test]
    fn a_binding_has_one_canonical_form() {
        assert_eq!(
            binding().canonical().unwrap(),
            concat!(
                r#"{"athanor":"ath_01a09fee-045b-770b-b745-a62792bb8798","#,
                r#""destination":{"hosts":["api.openai.com"],"methods":["POST"],"paths":[],"#,
                r#""port":443,"scheme":"https"},"disclosable":false,"#,
                r#""entry":"ent_01a09fee-045b-770b-b745-a62792bb8799","#,
                r#""home":"abcdefghijklmnop","kind":"api_key","revision":1}"#
            )
        );
        let other = Binding {
            revision: 2,
            ..binding()
        };
        assert_ne!(binding().digest(), other.digest());
        assert_eq!(
            Binding {
                revision: 1 << 53,
                ..binding()
            }
            .canonical(),
            Err(Unbindable)
        );
    }

    #[test]
    fn a_binding_only_narrows() {
        let open = Binding {
            disclosable: true,
            ..binding()
        };
        assert!(binding().is_within(&open));
        assert!(!open.is_within(&binding()));
        let mut wider = binding();
        wider.destination.methods.push(Method::Get);
        assert!(!wider.is_within(&binding()));
        assert!(binding().is_within(&wider));
        assert!(
            !Binding {
                kind: CredentialKind::Chat,
                ..binding()
            }
            .is_within(&binding())
        );
    }

    #[test]
    fn a_path_takes_a_chat_token_alone() {
        let template = |text| Template::parse(text).unwrap();
        let path = Placement::Path {
            template: template("/bot{}/sendMessage"),
        };
        let header = Placement::Header {
            name: "authorization".into(),
            template: template("Bearer {}"),
        };
        assert!(path.takes(CredentialKind::Chat) && !path.takes(CredentialKind::ApiKey));
        assert!(header.takes(CredentialKind::Chat) && header.takes(CredentialKind::ApiKey));
        for kind in [CredentialKind::Signing, CredentialKind::OauthClient] {
            assert!(!path.takes(kind) && !header.takes(kind));
        }
        assert_eq!(template("Bearer {}").halves(), ("Bearer ", ""));
        for text in ["", "Bearer", "{}{}"] {
            assert_eq!(Template::parse(text), Err(InvalidTemplate), "{text}");
        }
    }

    #[test]
    fn jobs_and_answers_read_back() {
        let hello = Job::Hello {
            v: VERSION.into(),
            home: binding().home,
            opening: None,
        };
        let json = Control::Job(hello.clone()).encode().unwrap();
        assert_eq!(
            json,
            r#"{"home":"abcdefghijklmnop","job":"hello","v":"cyfr-teller/v1"}"#
        );
        assert_eq!(Control::decode(json.as_bytes()), Ok(Control::Job(hello)));
        for control in [Control::Job(send()), Control::Answer(head())] {
            let payload = control.encode().unwrap();
            assert_eq!(Control::decode(payload.as_bytes()), Ok(control));
        }
    }

    fn send() -> Job {
        Job::Send {
            generation: Generation::FIRST,
            binding: Box::new(binding()),
            envelope: Envelope("AAAA".into()),
            head: RequestHead {
                method: Method::Post,
                url: "https://api.openai.com/v1/chat/completions".into(),
                headers: vec![],
            },
            address: "104.18.6.192:443".parse().unwrap(),
            placement: Placement::Path {
                template: Template::parse("/{}").unwrap(),
            },
            limits: SendLimits {
                request_bytes: 1,
                response_bytes: 2,
                timeout_ms: 3,
            },
        }
    }

    fn head() -> Answer {
        Answer::Head {
            status: 200,
            headers: vec![("content-type".into(), "text/plain".into())],
        }
    }

    /// An end of a connection: its own exchange, and what it was sent.
    struct Party {
        end: End,
        exchange: Exchange,
        owed: Owed,
        taken: Vec<u8>,
    }

    impl Party {
        fn new(end: End) -> Self {
            Self {
                end,
                exchange: Exchange::new(),
                owed: Owed::default(),
                taken: Vec::new(),
            }
        }

        fn send(&mut self, frame: Frame, wire: &mut Vec<u8>) {
            self.exchange.pass(self.end, &frame).unwrap();
            wire.extend(frame.write().unwrap());
        }

        /// Sends what of `body` there is room for, a frame at a time, and
        /// its end once it is whole.
        fn send_body(&mut self, body: &mut Vec<u8>, wire: &mut Vec<u8>) {
            while !body.is_empty() {
                let next = body.len().min(MAX_FRAME_BYTES);
                if self.exchange.room(self.end) < next {
                    return;
                }
                let rest = body.split_off(next);
                self.send(Frame::Data(std::mem::replace(body, rest)), wire);
            }
            if self.exchange.room(self.end) > 0 {
                self.send(Flow::End.into(), wire);
            }
        }

        /// Takes every whole frame of `wire`, and answers what it owes.
        fn receive(&mut self, wire: &mut Vec<u8>, back: &mut Vec<u8>) -> Vec<Control> {
            let from = if self.end == End::Home {
                End::Teller
            } else {
                End::Home
            };
            let mut said = Vec::new();
            for frame in frames(&std::mem::take(wire)) {
                self.exchange.pass(from, &frame).unwrap();
                match frame {
                    Frame::Control(control) => said.push(*control),
                    Frame::Data(bytes) => {
                        self.taken.extend(&bytes);
                        if let Some(ack) = self.owed.take(bytes.len()) {
                            self.send(ack.into(), back);
                        }
                    }
                }
            }
            said
        }
    }

    /// The frames `wire` holds, one after another.
    fn frames(mut wire: &[u8]) -> Vec<Frame> {
        let mut read = Vec::new();
        while let Some((head, rest)) = wire.split_first_chunk() {
            let (kind, length) = FrameKind::read(*head).unwrap();
            let (payload, rest) = rest.split_at(length);
            read.push(Frame::read(kind, payload.to_vec()).unwrap());
            wire = rest;
        }
        read
    }

    #[test]
    fn a_send_crosses_whole_however_long_its_bodies_are() {
        for length in [0, 1, MAX_FRAME_BYTES, 3 * MAX_IN_FLIGHT_BYTES + 7] {
            let body: Vec<u8> = (0..length).map(|at| (at % 251) as u8).collect();
            let (mut home, mut teller) = (Party::new(End::Home), Party::new(End::Teller));
            let (mut there, mut back) = (Vec::new(), Vec::new());
            home.send(send().into(), &mut there);

            let mut rest = body.clone();
            loop {
                home.send_body(&mut rest, &mut there);
                let said = teller.receive(&mut there, &mut back);
                home.receive(&mut back, &mut there);
                if said.contains(&Control::Flow(Flow::End)) {
                    break;
                }
            }
            assert!(teller.taken == body, "a request of {length} bytes");

            teller.send(head().into(), &mut back);
            let mut rest = body.clone();
            while !home.exchange.done() {
                teller.send_body(&mut rest, &mut back);
                home.receive(&mut back, &mut there);
                if !home.exchange.done() {
                    teller.receive(&mut there, &mut back);
                }
            }
            assert!(home.taken == body, "an answer of {length} bytes");
            assert!(teller.exchange.done());
        }
    }

    #[test]
    fn a_waiting_sender_is_owed_an_ack() {
        let mut exchange = Exchange::new();
        exchange.pass(End::Home, &send().into()).unwrap();
        let full = Frame::Data(vec![0; MAX_FRAME_BYTES]);
        let mut owed = Owed::default();
        let mut acked = None;
        while exchange.room(End::Home) >= MAX_FRAME_BYTES {
            exchange.pass(End::Home, &full).unwrap();
            acked = owed.take(MAX_FRAME_BYTES).or(acked);
        }
        assert_eq!(
            exchange.pass(End::Home, &full),
            Err(WireRefusal::PastCredit)
        );
        let ack = acked.unwrap();
        assert_eq!(
            ack,
            Flow::Ack {
                bytes: ACK_BYTES as u64
            }
        );
        exchange.pass(End::Teller, &ack.into()).unwrap();
        assert_eq!(exchange.room(End::Home), ACK_BYTES);
    }

    #[test]
    fn teller_wire() {
        let vectors = own_vectors("teller_wire");
        vectors.assert_sections(
            &[
                "limits",
                "jobs",
                "refusals",
                "frames",
                "refused",
                "exchanges",
            ],
            &[],
        );
        assert_eq!(
            *vectors.section("limits"),
            serde_json::json!({
                "version": VERSION,
                "frame_bytes": MAX_FRAME_BYTES,
                "in_flight_bytes": MAX_IN_FLIGHT_BYTES,
                "ack_bytes": ACK_BYTES,
            })
        );
        for name in vectors.texts("refusals") {
            let payload = format!(r#"{{"answer":"refused","why":"{name}"}}"#);
            assert!(Control::decode(payload.as_bytes()).is_ok(), "{name}");
        }
        let mut jobs = Vec::new();
        for case in vectors.cases("frames") {
            let bytes = unhex(&case["frame_hex"]);
            let mut read = frames(&bytes);
            let frame = read.pop().unwrap();
            assert!(read.is_empty(), "{}", case["why"]);
            assert_eq!(frame.write().unwrap(), bytes, "{}", case["why"]);
            match &frame {
                Frame::Data(data) => assert_eq!(*data, unhex(&case["data_hex"])),
                Frame::Control(control) => {
                    let said: serde_json::Value =
                        serde_json::from_str(&control.encode().unwrap()).unwrap();
                    assert_eq!(said, case["control"], "{}", case["why"]);
                    jobs.extend(said.get("job").map(|name| text(name).to_owned()));
                }
            }
        }
        jobs.dedup();
        assert_eq!(jobs, vectors.texts("jobs"));
        for case in vectors.cases("refused") {
            let bytes = unhex(&case["frame_hex"]);
            let (head, payload) = bytes.split_first_chunk().unwrap();
            let read =
                FrameKind::read(*head).and_then(|(kind, _)| Frame::read(kind, payload.to_vec()));
            assert_eq!(
                read.map_err(WireRefusal::name),
                Err(text(&case["error"])),
                "{}",
                case["why"]
            );
        }
        for case in vectors.cases("exchanges") {
            let mut exchange = Exchange::new();
            let mut refused = None;
            for step in case["frames"].as_array().unwrap() {
                let from = match text(&step["from"]) {
                    "home" => End::Home,
                    "teller" => End::Teller,
                    other => panic!("{other}"),
                };
                let frame = match step.get("data_bytes") {
                    Some(count) => Frame::Data(vec![0; usize::try_from(integer(count)).unwrap()]),
                    None => {
                        let payload = json::read(step["control"].to_string().as_bytes()).unwrap();
                        let payload = jcs::canonical(&payload).unwrap();
                        Frame::read(FrameKind::Control, payload.into_bytes()).unwrap()
                    }
                };
                if let Err(why) = exchange.pass(from, &frame) {
                    refused = Some(why.name());
                    break;
                }
            }
            assert_eq!(refused, case["refused"].as_str(), "{}", case["why"]);
            assert_eq!(exchange.done(), case["done"] == true, "{}", case["why"]);
        }
    }

    #[test]
    fn a_frame_is_bounded_before_it_is_read() {
        let largest = Frame::Data(vec![1; MAX_FRAME_BYTES]);
        assert_eq!(frames(&largest.write().unwrap()), [largest]);
        let larger = Frame::Data(vec![1; MAX_FRAME_BYTES + 1]);
        assert_eq!(larger.write(), Err(WireRefusal::TooLarge));
        assert_eq!(Frame::Data(Vec::new()).write(), Err(WireRefusal::Malformed));
        assert_eq!(
            FrameKind::read([0xff, 0xff, 0xff, 0xff, b'd']),
            Err(WireRefusal::TooLarge)
        );
    }
}
