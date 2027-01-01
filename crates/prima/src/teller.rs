// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-teller/v1`: what `cyfrd` asks of `cyfr-teller` and is answered,
//! one job for each connection.
//!
//! A frame is a 4-byte big-endian length, one kind byte and its payload.
//! The length counts the payload alone. A control frame is one JSON document
//! in its canonical form (RFC 8785) and no other, at most `MAX_FRAME_BYTES`
//! of it, and a data frame raw bytes, one at least and at most
//! `MAX_DATA_BYTES`.
//!
//! The home speaks first, with its job. What follows is
//!
//! ```text
//! hello     ──►                    ◄── hello
//! seal      ──►                    ◄── sealed
//! rewrap    ──►                    ◄── sealed
//! send      ──► data… end          ◄── head  data… end
//! exchange  ──►                    ◄── begun, or granted for a code and a refresh
//! disclose  ──►                    ◄── disclosed
//! mask      ──►                    ◄── masking
//!               data… end or cut   ◄── data… end
//! verify    ──► data… end          ◄── verified
//! socket    ──►                    ◄── head
//!               inject data… end   ◄── data… end
//! ```
//!
//! A `send` always has a body and it always ends, an empty one at once. It
//! is as long as its job said (`SendLimits`), so that the upstream is told
//! before the body is there. The head may come before the request's body has
//! ended, and `refused` in the place of any frame the teller has still to
//! send: it is the last.
//!
//! What a `mask` or a `socket` carries begins once the teller has answered:
//! a `socket`'s with a head of status 101 and no other, since a platform
//! that did not upgrade has nothing more to say. A `socket` takes `inject`
//! once, and nothing of the home's before it: the message with the token is
//! the first that the platform is sent.
//!
//! Each end holds at most `MAX_IN_FLIGHT_BYTES` of data the other has not
//! acknowledged. An `ack` counts the data an end has taken since its last
//! one, and is owed after every `ACK_BYTES`. Control frames take no credit.
//! A frame this does not allow ends the connection. So a job whose data
//! nobody takes stands still, and holds no more than that wherever it does:
//! the teller has some hundreds of them at once in very little memory.

use std::collections::BTreeMap;
use std::net::SocketAddr;

use serde::{Deserialize, Serialize};

use crate::dest::{Destination, Method};
use crate::digest::Digest;
use crate::id::{Activation, AthanorId, EntryId, Generation, HomeId, Mark};
use crate::locus::host_api::CallFields;
use crate::locus::instance;
use crate::locus::recipient::{self, Disclosed, Vouched};
use crate::mac::InvalidField;
use crate::placement::Placement;
use crate::{jcs, json};

/// The wire's version, the first member of `hello`.
pub const VERSION: &str = "cyfr-teller/v1";

/// The most bytes one frame's payload spans.
pub const MAX_FRAME_BYTES: usize = 64 * 1024;

/// The most of them that are data.
pub const MAX_DATA_BYTES: usize = 16 * 1024;

/// The longest text of a credential: one a request's head has room for.
pub const MAX_VALUE_BYTES: usize = 8 * 1024;

/// The longest form a credential's text is looked for in, of those a mask
/// knows.
pub const MAX_FORM_BYTES: usize = MAX_VALUE_BYTES * crate::mask::LONGEST_ENCODING;

/// The most unacknowledged bytes either side holds in flight.
pub const MAX_IN_FLIGHT_BYTES: usize = 32 * 1024;

/// How many bytes an end takes before it owes an `ack`. A sender that waits
/// for room for one more frame has always sent this much.
pub const ACK_BYTES: usize = 16 * 1024;

const _: () = assert!(ACK_BYTES + MAX_DATA_BYTES <= MAX_IN_FLIGHT_BYTES);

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
    let text = json::text(value)?;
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
    /// The one place of a request it goes in. One without it goes in none
    /// that the home asks for: a client's secret goes to its provider alone,
    /// in what the teller asks there itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placement: Option<Placement>,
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

    /// Whether this only narrows `other`: the same credential and account,
    /// at this revision of the entry or a later one, in the same place of a
    /// request, sent to no more of them, and disclosable only if it was.
    pub fn is_within(&self, other: &Self) -> bool {
        self.home == other.home
            && self.athanor == other.athanor
            && self.entry == other.entry
            && self.revision >= other.revision
            && self.kind == other.kind
            && self.oauth == other.oauth
            && self.placement == other.placement
            && self.destination.is_within(&other.destination)
            && (other.disclosable || !self.disclosable)
    }
}

/// Text holding `{}` exactly once, where a socket's token goes.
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

/// Text the home passes on and nothing prints: how long it is, and never
/// what it says.
macro_rules! unsaid {
    ($($name:ident: $what:literal),+ $(,)?) => {$(
        impl std::fmt::Debug for $name {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                write!(f, "{} of {} characters", $what, self.0.len())
            }
        }
    )+};
}

unsaid!(
    Envelope: "an envelope",
    GrantCode: "a code",
);

/// Who a disclosed value is sealed to, by a key of its own that the home's
/// Locus vouches for (`locus::recipient`). No job answers one unsealed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "to", rename_all = "snake_case", deny_unknown_fields)]
pub enum Recipient {
    /// The runner of one attempt, as the answer to the one host call that
    /// asked: a `secret_get`, or an `oauth_token` (`host_api.json`).
    Runner {
        /// The key the runner drew for the attempt.
        key: Vouched,
        call: Box<CallFields>,
    },
    /// The backends service, as the environment of the programs of one
    /// owner version, which no other lifetime of the service opens
    /// (`locus_backends.json`).
    Session {
        /// The key the service drew as it started.
        key: Vouched,
        /// What the Locus it is of is called.
        service: String,
        owner: SessionOwner,
        /// Each program, and what each variable of its environment holds.
        programs: BTreeMap<String, BTreeMap<String, Variable>>,
    },
}

/// The owner version a session's environment is for, and the lifetime of
/// the service it is sent to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SessionOwner {
    pub athanor: AthanorId,
    pub server: String,
    pub generation: u64,
    pub epoch: u64,
    pub boot: String,
}

/// What one variable of a program's environment holds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Variable {
    /// This text, which is nobody's secret.
    Text(String),
    /// The value disclosed at this place of the job's.
    Value(usize),
}

impl Recipient {
    /// Whether it is a runner or a session of this athanor's, at the home's
    /// opening `generation`. A runner says its athanor as Locus is told it, by
    /// the home that it is of: one of the same name in another home is
    /// another's. One of another opening is no recipient, whatever a Locus once
    /// signed for its key: what was let in then is let in no more.
    pub fn is_of(&self, home: HomeId, athanor: AthanorId, generation: Generation) -> bool {
        match self {
            Self::Runner { call, .. } => {
                let named = instance::decode(&call.attempt.athanor_id);
                named.is_ok_and(|(at, local)| at == home && local == athanor.to_string())
                    && call.attempt.generation == generation.get()
            }
            Self::Session { owner, .. } => {
                owner.athanor == athanor && owner.generation == generation.get()
            }
        }
    }

    /// Its key, and what is said for it.
    pub fn key(&self) -> &Vouched {
        match self {
            Self::Runner { key, .. } | Self::Session { key, .. } => key,
        }
    }

    /// What the Locus signed for its key. It is made of the recipient's own
    /// facts here, so a signature for any other key, attempt or start is none
    /// for this.
    pub fn statement(&self) -> Result<String, InvalidField> {
        match self {
            Self::Runner { key, call } => recipient::runner_statement(&key.public_key, call),
            Self::Session {
                key,
                service,
                owner,
                ..
            } => recipient::session_statement(&key.public_key, service, &owner.boot),
        }
    }

    /// What a value disclosed to it by `home` is bound to.
    pub fn context(&self, home: HomeId) -> Result<String, InvalidField> {
        match self {
            Self::Runner { call, .. } => recipient::runner_context(call),
            Self::Session { service, owner, .. } => {
                recipient::session_context(home, service, owner)
            }
        }
    }
}

/// An envelope as the home stores it: bytes nobody but the teller opens.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Envelope(pub String);

/// An envelope and what it is said to have been sealed for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Held {
    pub binding: Box<Binding>,
    pub envelope: Envelope,
}

/// One value to disclose: a field of what an envelope holds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Disclosing {
    pub binding: Box<Binding>,
    pub envelope: Envelope,
    pub field: String,
}

/// The code a provider sent a person back with. It is spent with the
/// verifier the teller sealed, and by nobody without it.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct GrantCode(pub String);

/// One step of an account's grant at its provider.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "step", rename_all = "snake_case", deny_unknown_fields)]
pub enum Grant {
    /// Draws the attempt's verifier and answers its challenge. Nothing is
    /// sent.
    Begin,
    /// Trades the code for the account's tokens, sealed as `account`'s.
    Code {
        code: GrantCode,
        /// The attempt as `begun` answered it, under the client's binding.
        attempt: Envelope,
        redirect_uri: String,
        account: Box<Binding>,
        address: SocketAddr,
    },
    /// Trades the account's refresh token for new ones, sealed under the
    /// account's binding at its next revision. An entry is renewed once at a
    /// time. Asked again with either of the last two envelopes whose refresh
    /// token the provider took, or may have, the teller answers as it did
    /// and sends nothing, for as long as it remembers: it does the 256
    /// entries asked for last, until its process ends. Past that, and where
    /// the token is surely unspent, the provider is asked again.
    Refresh { account: Held, address: SocketAddr },
}

/// How a signature is made of a shared secret and what was signed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MacScheme {
    HmacSha256,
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
    /// The most bytes its body may have, as whoever asks for it says that. In
    /// a job it is how many there are, which the upstream is told: no more
    /// are taken, and with fewer the connection ends.
    pub request_bytes: u64,
    pub response_bytes: u64,
    pub timeout_ms: u64,
}

/// One job: the first frame of a connection. Every job but a probe names
/// the opening that asks, and an older one is refused.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "job", rename_all = "snake_case", deny_unknown_fields)]
pub enum Job {
    /// Reads the floor, and raises it to `opening`. Without one it raises
    /// nothing.
    Hello {
        v: String,
        home: HomeId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        opening: Option<Opening>,
    },
    /// Seals what a browser sealed, for keeping.
    Seal {
        generation: Generation,
        binding: Box<Binding>,
        sealed: Sealed,
    },
    /// Sends one request with the credential in the place its binding says.
    /// The request's body follows as data frames, and then `end`.
    Send {
        generation: Generation,
        binding: Box<Binding>,
        envelope: Envelope,
        head: RequestHead,
        /// The address the caller pinned. The teller resolves no name.
        address: SocketAddr,
        limits: SendLimits,
    },
    /// Seals a stored secret for no more than it was sealed for: under the
    /// home's primary master key, and as `narrower`'s.
    Rewrap {
        generation: Generation,
        binding: Box<Binding>,
        envelope: Envelope,
        narrower: Box<Binding>,
    },
    /// Takes one step of an account's grant at its provider, as the client
    /// the account is of.
    Exchange {
        generation: Generation,
        client: Held,
        grant: Grant,
        timeout_ms: u64,
    },
    /// Seals disclosable values for the one recipient that may read them: a
    /// runner's one value, or all of a session's environment. The home cannot
    /// say whose the recipient's key is: its Locus does.
    Disclose {
        generation: Generation,
        values: Vec<Disclosing>,
        to: Recipient,
    },
    /// Masks what one attempt or session writes, of everything it was
    /// disclosed.
    Mask {
        generation: Generation,
        disclosed: Vec<Held>,
    },
    /// Says whether `signature` is the MAC of the body that follows, under
    /// a shared secret.
    Verify {
        generation: Generation,
        binding: Box<Binding>,
        envelope: Envelope,
        scheme: MacScheme,
        /// The MAC's own bytes, unpadded base64url.
        signature: String,
    },
    /// Says, by the home's lasting key, that `key` answers for it for now: the
    /// public half of one that the home drew for this opening, in unpadded
    /// base64url (`device::whose`). Each opening has one, as often as it is asked
    /// for. Nothing else is ever signed by the lasting key.
    Vouch {
        generation: Generation,
        home: HomeId,
        key: String,
    },
    /// Opens a WebSocket and passes its bytes both ways. The token goes in
    /// `message` and nowhere in the request: a JSON text with `{}` as the
    /// member that the binding's place names, written as a text frame when
    /// `inject` asks.
    Socket {
        generation: Generation,
        binding: Box<Binding>,
        envelope: Envelope,
        head: RequestHead,
        address: SocketAddr,
        message: Template,
        /// How long the upgrade may take.
        timeout_ms: u64,
    },
}

/// How long after its head a `socket` takes `inject`.
pub const INJECT_WITHIN_MS: u64 = 30_000;

/// The most bytes a `socket`'s message has with the token in it.
pub const MAX_MESSAGE_BYTES: usize = 4 * 1024;

/// The opening a `hello` raises the floor to, and how many commits took
/// authority away by then. Without one it is a probe. The masks and sockets an
/// earlier opening still has are refused there.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Opening {
    pub activation: Activation,
    pub generation: Generation,
    pub authority_rev: u64,
}

impl Opening {
    /// What the teller keeps of it.
    pub fn mark(&self) -> Mark {
        Mark {
            generation: self.generation,
            authority_rev: self.authority_rev,
        }
    }
}

/// What a job is answered. `Head` is followed by the body as data frames
/// and then `end`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "answer", rename_all = "snake_case", deny_unknown_fields)]
pub enum Answer {
    Hello {
        v: String,
        /// The highest of each number before this call, or none yet.
        floor: Option<Mark>,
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
    /// A grant's attempt, to be kept until its code comes, and the
    /// challenge its person is sent to the provider with (`S256`).
    Begun {
        attempt: Envelope,
        challenge: String,
    },
    /// An account's tokens, sealed for keeping.
    Granted {
        envelope: Envelope,
        /// When the access token ends, in milliseconds of Unix time, where
        /// the provider says.
        expires_at: Option<u64>,
        /// What was granted, where that is said: else what was asked.
        scopes: Option<Vec<String>>,
    },
    /// What was disclosed, as its recipient alone reads it.
    Disclosed(Disclosed),
    /// The mask is ready, and takes what is to be masked.
    Masking,
    Verified {
        valid: bool,
    },
    /// The home's lasting key, and its signature over the key that was named
    /// and the time until which that answers (`device::whose::Statement`).
    Vouched {
        home_key: String,
        until: u64,
        sig: String,
    },
    /// The job is not done, by the rule `why` names.
    Refused {
        why: TellerRefusal,
        /// Whether any of a request may have gone out by then, for this job
        /// or for the one a refresh is answered as. What the other side did
        /// with it is not known, except of a `grant_refused`, which is its
        /// own answer. A connection that ends with no answer at all says
        /// the same of a job that sends.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        sent: bool,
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
            Self::Begun { .. } => f.write_str("a grant is begun"),
            Self::Granted { expires_at, .. } => {
                write!(f, "a grant that ends at {expires_at:?}")
            }
            Self::Disclosed(disclosed) => write!(f, "{disclosed:?}"),
            Self::Masking => f.write_str("a mask is ready"),
            Self::Verified { valid } => write!(f, "a signature that is valid: {valid}"),
            Self::Vouched {
                home_key, until, ..
            } => {
                write!(f, "{home_key} vouches until {until}")
            }
            Self::Refused { why, sent: false } => write!(f, "refused: {why:?}"),
            Self::Refused { why, sent: true } => write!(f, "refused once it was sent: {why:?}"),
        }
    }
}

/// What either end says of the bodies in flight.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "flow", rename_all = "snake_case", deny_unknown_fields)]
pub enum Flow {
    /// The sender's body is whole: no data follows.
    End,
    /// The body stopped short: a program's output does when the program is
    /// ended. What could have begun a secret at its end is masked.
    Cut,
    /// The sender took this many more bytes of the other end's body.
    Ack { bytes: u64 },
    /// The message with the token in it goes out here, among the bytes the
    /// home sent before this and those it sends after.
    Inject,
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
    /// The opening has another key that answers for the home already.
    AnotherKey,
    /// The secret was sealed for other facts than these.
    BindingMismatch,
    /// The new binding allows what the old one does not, or is another
    /// credential's.
    BindingWidened,
    /// The kind of credential does not do this job, or it goes in no place of
    /// a request, or in none its kind may, or opens no socket, or what was
    /// sealed is none of its kind.
    KindRefused,
    /// The credential is never disclosed: its binding or its kind says so.
    NotDisclosable,
    /// The credential has no such field, or none it may be asked for.
    FieldAbsent,
    /// The recipient is none a value is sealed to, or another athanor's, or
    /// has a key that no Locus of the home's vouches for as its own.
    RecipientRefused,
    /// The message does not have `{}` as the member the token is sealed to be,
    /// or has it anywhere else.
    TemplateRefused,
    /// The request goes outside the credential's destination, or a token
    /// endpoint is not asked over TLS.
    DestinationMismatch,
    /// The address is one that is never dialed.
    AddressRefused,
    /// The request says what only the client making it does: a header of
    /// that client's own, or whatever is in the credential's place.
    HeaderRefused,
    /// Past one of the job's limits, or more than one frame answers.
    TooLarge,
    Timeout,
    /// The other end's certificate is not its host's.
    TlsFailed,
    ConnectFailed,
    /// The response was encoded, so a credential in it could not be masked.
    Unmaskable,
    /// A socket's other end sent the credential back. Nothing can be masked
    /// out of a WebSocket, so it was closed.
    CredentialEchoed,
    /// The provider says no to the grant: its person has to allow it again.
    GrantRefused,
    /// The provider answered with no tokens and did not say no.
    GrantFailed,
    /// As many masks and sockets are open as may be.
    Busy,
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
    /// A payload longer than one of its kind may be.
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
    /// The most bytes a payload of this kind spans.
    const fn most(self) -> usize {
        match self {
            Self::Control => MAX_FRAME_BYTES,
            Self::Data => MAX_DATA_BYTES,
        }
    }

    /// The five bytes before a payload of `length` bytes.
    fn head(self, length: usize) -> Result<[u8; FRAME_HEAD_BYTES], WireRefusal> {
        let length = u32::try_from(length)
            .ok()
            .filter(|length| *length as usize <= self.most())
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
        if length > kind.most() {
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
    /// A `seal` or a `rewrap`.
    Seal,
    Send,
    /// An `exchange` that begins a grant.
    Begin,
    /// One that asks for an account's tokens.
    Tokens,
    Disclose,
    Mask,
    Verify,
    Vouch,
    Socket,
    /// A `send` or a `socket` whose head is out.
    Answering,
    /// A `socket` that was upgraded and has not taken its message.
    Open,
    /// A `mask` that is ready.
    Masking,
    /// The answer's last frame is out.
    Done,
}

/// The status of a head that begins a socket.
pub const UPGRADED: u16 = 101;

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
                Control::Flow(Flow::Cut) if self.asked == Asked::Masking && from == End::Home => {
                    self.end(from)
                }
                Control::Flow(Flow::Cut) => Err(WireRefusal::OutOfOrder),
                Control::Flow(Flow::Inject) => self.inject(from),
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
            Job::Seal { .. } | Job::Rewrap { .. } => Asked::Seal,
            Job::Send { .. } => Asked::Send,
            Job::Exchange {
                grant: Grant::Begin,
                ..
            } => Asked::Begin,
            Job::Exchange {
                grant: Grant::Code { .. } | Grant::Refresh { .. },
                ..
            } => Asked::Tokens,
            Job::Disclose { .. } => Asked::Disclose,
            Job::Mask { .. } => Asked::Mask,
            Job::Verify { .. } => Asked::Verify,
            Job::Vouch { .. } => Asked::Vouch,
            Job::Socket { .. } => Asked::Socket,
        };
        self.home.open = matches!(self.asked, Asked::Send | Asked::Verify);
        Ok(())
    }

    fn answer(&mut self, from: End, answer: &Answer) -> Result<(), WireRefusal> {
        if from == End::Home {
            return Err(WireRefusal::OutOfOrder);
        }
        self.asked = match (self.asked, answer) {
            // `Nothing` is refused no job, and `pass` lets none past `Done`.
            (Asked::Nothing, _) => return Err(WireRefusal::OutOfOrder),
            (_, Answer::Refused { .. })
            | (Asked::Hello, Answer::Hello { .. })
            | (Asked::Seal, Answer::Sealed { .. })
            | (Asked::Begin, Answer::Begun { .. })
            | (Asked::Tokens, Answer::Granted { .. })
            | (Asked::Disclose, Answer::Disclosed(_))
            | (Asked::Vouch, Answer::Vouched { .. }) => Asked::Done,
            // What is signed is whole before anything is said of it.
            (Asked::Verify, Answer::Verified { .. }) if !self.home.open => Asked::Done,
            (Asked::Send, Answer::Head { .. }) => {
                self.teller.open = true;
                Asked::Answering
            }
            (Asked::Socket, Answer::Head { status, .. }) => {
                self.teller.open = true;
                if *status == UPGRADED {
                    Asked::Open
                } else {
                    Asked::Answering
                }
            }
            (Asked::Mask, Answer::Masking) => {
                (self.home.open, self.teller.open) = (true, true);
                Asked::Masking
            }
            _ => return Err(WireRefusal::OutOfOrder),
        };
        Ok(())
    }

    /// The home's one word for a socket's message, behind which it may send
    /// what it likes.
    fn inject(&mut self, from: End) -> Result<(), WireRefusal> {
        if (from, self.asked) != (End::Home, Asked::Open) {
            return Err(WireRefusal::OutOfOrder);
        }
        self.home.open = true;
        self.asked = Asked::Answering;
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
        // A mask is of all the home sends: it ends after it, never before.
        if self.asked == Asked::Masking && from == End::Teller && self.home.open {
            return Err(WireRefusal::OutOfOrder);
        }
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
    use crate::locus::worker::Attempt;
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
            placement: Some(Placement::parse("authorization: Bearer {}").unwrap()),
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
                r#""home":"abcdefghijklmnop","kind":"api_key","#,
                r#""placement":"authorization: Bearer {}","revision":1}"#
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
        // Another place is no less than the one it has, and neither is none.
        for text in ["x-api-key: {}", "authorization: {}", "?key={}"] {
            let moved = Binding {
                placement: Some(Placement::parse(text).unwrap()),
                ..binding()
            };
            assert!(!moved.is_within(&binding()), "{text}");
        }
        let nowhere = Binding {
            placement: None,
            ..binding()
        };
        assert!(!nowhere.is_within(&binding()) && !binding().is_within(&nowhere));
        // An entry narrowed is its next revision, and never an earlier one.
        let next = Binding {
            revision: 2,
            ..binding()
        };
        assert!(next.is_within(&binding()) && !binding().is_within(&next));
    }

    #[test]
    fn a_template_has_one_place() {
        let template = Template::parse(r#"{"d":{"token":"{}"}}"#).unwrap();
        assert_eq!(template.halves(), (r#"{"d":{"token":""#, r#""}}"#));
        for text in ["", "token", "{}{}"] {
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
                let next = body.len().min(MAX_DATA_BYTES);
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
        for length in [0, 1, MAX_DATA_BYTES, 3 * MAX_IN_FLIGHT_BYTES + 7] {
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
        let full = Frame::Data(vec![0; MAX_DATA_BYTES]);
        let mut owed = Owed::default();
        let mut acked = None;
        while exchange.room(End::Home) >= MAX_DATA_BYTES {
            exchange.pass(End::Home, &full).unwrap();
            acked = owed.take(MAX_DATA_BYTES).or(acked);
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
                "bindings",
                "frames",
                "refused",
                "exchanges",
                "rules",
            ],
            // What only the teller opens.
            &["envelopes"],
        );
        assert_eq!(
            *vectors.section("limits"),
            serde_json::json!({
                "version": VERSION,
                "frame_bytes": MAX_FRAME_BYTES,
                "data_bytes": MAX_DATA_BYTES,
                "in_flight_bytes": MAX_IN_FLIGHT_BYTES,
                "ack_bytes": ACK_BYTES,
                "inject_within_ms": INJECT_WITHIN_MS,
                "message_bytes": MAX_MESSAGE_BYTES,
            })
        );
        let refusals = vectors.texts("refusals");
        let read = refusals.iter().map(|name| {
            let why: TellerRefusal = serde_json::from_value((*name).into()).unwrap();
            why
        });
        assert!(read.eq(REFUSALS), "every rule once, in its order");
        for case in vectors.cases("bindings") {
            let binding: Binding = serde_json::from_value(case["binding"].clone()).unwrap();
            let canonical = binding.canonical().unwrap();
            assert_eq!(canonical, text(&case["canonical"]), "{}", case["why"]);
            let digest = binding.digest().unwrap().hex();
            assert_eq!(digest, text(&case["digest_hex"]), "{}", case["why"]);
        }
        for case in vectors.cases("rules") {
            let job: Job = serde_json::from_value(case["job"].clone()).unwrap();
            assert!(Frame::from(job).write().is_ok(), "{}", case["why"]);
            assert!(refusals.contains(&text(&case["refused"])), "{case}");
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
            // How long a send's body is, as its job says it and as it comes.
            let (mut length, mut came, mut ended) = (None, 0, false);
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
                if from == End::Teller {
                    continue;
                }
                if let Frame::Data(bytes) = &frame {
                    came += bytes.len() as u64;
                } else if let Frame::Control(control) = &frame {
                    if let Control::Job(Job::Send { limits, .. }) = &**control {
                        length = Some(limits.request_bytes);
                    }
                    ended |= **control == Control::Flow(Flow::End);
                }
            }
            if let Some(length) = length {
                assert!(came <= length, "{}: {came} of {length}", case["why"]);
                assert!(
                    !ended || came == length,
                    "{}: {came} of {length}",
                    case["why"]
                );
            }
            assert_eq!(refused, case["refused"].as_str(), "{}", case["why"]);
            assert_eq!(exchange.done(), case["done"] == true, "{}", case["why"]);
        }
    }

    /// Every rule there is. One that is added has no place in `at` until it
    /// has one here, and in the vectors.
    const REFUSALS: [TellerRefusal; 25] = {
        use TellerRefusal as Why;
        [
            Why::Malformed,
            Why::UnknownVersion,
            Why::StaleGeneration,
            Why::OtherHome,
            Why::AnotherKey,
            Why::BindingMismatch,
            Why::BindingWidened,
            Why::KindRefused,
            Why::NotDisclosable,
            Why::FieldAbsent,
            Why::RecipientRefused,
            Why::TemplateRefused,
            Why::DestinationMismatch,
            Why::AddressRefused,
            Why::HeaderRefused,
            Why::TooLarge,
            Why::Timeout,
            Why::TlsFailed,
            Why::ConnectFailed,
            Why::Unmaskable,
            Why::CredentialEchoed,
            Why::GrantRefused,
            Why::GrantFailed,
            Why::Busy,
            Why::Internal,
        ]
    };

    /// Each rule's place among them, which is its place in the type.
    #[test]
    fn every_refusal_is_listed() {
        assert!((0..).zip(REFUSALS).all(|(at, why)| why as usize == at));
        assert_eq!(TellerRefusal::Internal as usize + 1, REFUSALS.len());
    }

    /// What a job carries that a log must not is not in its debug form.
    #[test]
    fn a_job_is_printed_without_its_keys_and_its_codes() {
        let code = GrantCode("4/0A-private".to_owned());
        let said = format!("{code:?} {:?}", Envelope("private".to_owned()));
        assert_eq!(said, "a code of 12 characters an envelope of 7 characters");
        let disclosed = Answer::Disclosed(Disclosed {
            enc: "private".to_owned(),
            ciphertext: "private".to_owned(),
        });
        let said = format!("{disclosed:?}");
        assert_eq!(said, "a disclosed value of 7 sealed characters");
    }

    #[test]
    fn a_frame_is_bounded_before_it_is_read() {
        let largest = Frame::Data(vec![1; MAX_DATA_BYTES]);
        assert_eq!(frames(&largest.write().unwrap()), [largest]);
        let larger = Frame::Data(vec![1; MAX_DATA_BYTES + 1]);
        assert_eq!(larger.write(), Err(WireRefusal::TooLarge));
        assert_eq!(Frame::Data(Vec::new()).write(), Err(WireRefusal::Malformed));
        for (kind, most) in [(b'c', MAX_FRAME_BYTES), (b'd', MAX_DATA_BYTES)] {
            let head = |length: usize| {
                let [a, b, c, d] = u32::try_from(length).unwrap().to_be_bytes();
                FrameKind::read([a, b, c, d, kind])
            };
            assert_eq!(head(most).unwrap().1, most);
            assert_eq!(head(most + 1), Err(WireRefusal::TooLarge));
        }
    }

    /// Locus is told of an athanor by the home that it is of, and no other
    /// name is one: two homes may each have an athanor of the same id.
    #[test]
    fn a_recipient_is_of_the_athanor_the_home_and_the_opening_it_names() {
        let (home, athanor) = (binding().home, binding().athanor);
        let other = HomeId::mint([9; 10]);
        let key = || Vouched {
            public_key: "k".to_owned(),
            signature: "s".to_owned(),
        };
        let now = Generation::new(7).unwrap();
        let runner = |athanor_id: String, generation: u64| Recipient::Runner {
            key: key(),
            call: Box::new(CallFields {
                attempt: Attempt {
                    athanor_id,
                    execution_id: "e".to_owned(),
                    attempt: "a".to_owned(),
                    fence: 1,
                    generation,
                    service: "s".to_owned(),
                },
                boot: "b".to_owned(),
                runner: "r".to_owned(),
                member: "m".to_owned(),
                ts: 1,
                nonce: "n".to_owned(),
            }),
        };
        let its = format!("{home}/{athanor}");
        for generation in [6, 7, 8] {
            let is_of = runner(its.clone(), generation).is_of(home, athanor, now);
            assert_eq!(is_of, generation == 7, "{generation}");
        }
        for not in [
            athanor.to_string(),
            format!("{other}/{athanor}"),
            format!("{home}/{}", AthanorId::mint(1, [9; 10])),
            format!("{home}/{athanor}/{athanor}"),
            format!("/{athanor}"),
            String::new(),
        ] {
            assert!(!runner(not.clone(), 7).is_of(home, athanor, now), "{not}");
        }
        let session = |generation: u64| Recipient::Session {
            key: key(),
            service: "loc_a".to_owned(),
            owner: SessionOwner {
                athanor,
                server: "mcp_1".to_owned(),
                generation,
                epoch: 1,
                boot: "b".to_owned(),
            },
            programs: BTreeMap::new(),
        };
        for generation in [6, 7, 8] {
            let is_of = session(generation).is_of(home, athanor, now);
            assert_eq!(is_of, generation == 7, "{generation}");
        }
        assert!(!session(7).is_of(home, AthanorId::mint(1, [9; 10]), now));
    }
}
