// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-teller/v1`: what `cyfrd` asks of `cyfr-teller` and is answered,
//! one job for each connection.
//!
//! A frame is a 4-byte big-endian length, one kind byte and its payload.
//! The length counts the payload alone, at most `MAX_FRAME_BYTES`. A
//! control frame is one JSON document, and a data frame raw bytes.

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
        let text = serde_json::to_string(self).map_err(|_| Unbindable)?;
        let value = json::read(text.as_bytes()).map_err(|_| Unbindable)?;
        jcs::canonical(&value).map_err(|_| Unbindable)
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
    /// body follows as data frames.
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
/// and then `End`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
    End,
    Refused {
        why: TellerRefusal,
    },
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

/// The kind byte of a frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameKind {
    Control,
    Data,
}

/// A frame's length and kind that no frame has.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameRefusal {
    TooLarge,
    UnknownKind,
}

/// The bytes before every frame's payload.
pub const FRAME_HEAD_BYTES: usize = 5;

impl FrameKind {
    /// The five bytes before a payload of `length` bytes.
    pub fn head(self, length: usize) -> Result<[u8; FRAME_HEAD_BYTES], FrameRefusal> {
        let length = u32::try_from(length)
            .ok()
            .filter(|length| *length as usize <= MAX_FRAME_BYTES)
            .ok_or(FrameRefusal::TooLarge)?;
        let [a, b, c, d] = length.to_be_bytes();
        let kind = match self {
            Self::Control => b'c',
            Self::Data => b'd',
        };
        Ok([a, b, c, d, kind])
    }

    /// The kind and payload length five bytes name, held to the bound
    /// before anything is allocated for it.
    pub fn read(head: [u8; FRAME_HEAD_BYTES]) -> Result<(Self, usize), FrameRefusal> {
        let [a, b, c, d, kind] = head;
        let kind = match kind {
            b'c' => Self::Control,
            b'd' => Self::Data,
            _ => return Err(FrameRefusal::UnknownKind),
        };
        let length = u32::from_be_bytes([a, b, c, d]) as usize;
        if length > MAX_FRAME_BYTES {
            Err(FrameRefusal::TooLarge)
        } else {
            Ok((kind, length))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dest::{HostPattern, Scheme};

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
        let json = serde_json::to_string(&hello).unwrap();
        assert_eq!(
            json,
            r#"{"job":"hello","v":"cyfr-teller/v1","home":"abcdefghijklmnop"}"#
        );
        assert_eq!(serde_json::from_str::<Job>(&json).unwrap(), hello);
        assert!(serde_json::from_str::<Job>(&json.replace("}", r#","x":1}"#)).is_err());

        let send = Job::Send {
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
        };
        let json = serde_json::to_string(&send).unwrap();
        assert_eq!(serde_json::from_str::<Job>(&json).unwrap(), send);

        let refused = Answer::Refused {
            why: TellerRefusal::BindingMismatch,
        };
        let json = serde_json::to_string(&refused).unwrap();
        assert_eq!(json, r#"{"answer":"refused","why":"binding_mismatch"}"#);
    }

    #[test]
    fn a_frame_is_bounded_before_it_is_read() {
        let head = FrameKind::Data.head(MAX_FRAME_BYTES).unwrap();
        assert_eq!(
            FrameKind::read(head),
            Ok((FrameKind::Data, MAX_FRAME_BYTES))
        );
        assert_eq!(
            FrameKind::Data.head(MAX_FRAME_BYTES + 1),
            Err(FrameRefusal::TooLarge)
        );
        assert_eq!(
            FrameKind::read([0, 1, 0, 1, b'c']),
            Err(FrameRefusal::TooLarge)
        );
        assert_eq!(
            FrameKind::read([0, 0, 0, 1, b'x']),
            Err(FrameRefusal::UnknownKind)
        );
    }
}
