// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-sign-in/v1`: what a home asks an account to sign, and what comes
//! back.
//!
//! The request reaches the account's pages in a URL's fragment and the
//! answer comes back the same way, so both are read as bytes a stranger
//! wrote. A home holds the request it minted and checks the answer against
//! that, never against what the answer says of itself.

use crate::b64;
use crate::confirm::Record;
use crate::digest::Digest;
use crate::identity::grammar::{
    Address, Fields, Home, Invalid, bytes, encoded, number, text, time, written,
};
use crate::identity::web_authn::{Assertion, PARTS, Unasserted, part};
use crate::identity::{Identifier, Key, MAX_CREDENTIAL_ID_BYTES, State, Verifier};
use crate::jcs;
use crate::json::{self, Members, Value, object};
use crate::secret::eq_ct;

/// The protocol a request names.
pub const PROTOCOL: &str = "cyfr-sign-in/v1";

/// How long a request can be answered after it is minted.
pub const LIFETIME_MS: u64 = 300_000;

pub const CHALLENGE_BYTES: usize = 32;

/// The most characters a fragment spans.
pub const MAX_FRAGMENT_BYTES: usize = 32_768;

const MAX_TITLE_BYTES: usize = 255;

/// What an account is asked to sign.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    /// The home that asks, and the only one the answer is good at.
    pub audience: Home,
    pub challenge: [u8; CHALLENGE_BYTES],
    pub expires_at: u64,
    /// Where the account's pages send the answer, on the same home. None where a
    /// device is let in: its answer goes to the app on that computer, by the
    /// link that only the app opens, and the home hears it over the device's own
    /// channel.
    pub return_to: Option<Address>,
    pub purpose: Purpose,
}

/// What the signature is for.
#[derive(Clone, PartialEq, Eq)]
pub enum Purpose {
    SignIn,
    /// One change, by its record's digest.
    Confirm {
        subject: Digest,
        /// The record itself, for the pages to show.
        record: Option<Box<Record>>,
        /// What the pages call it. A record always has one.
        title: Option<String>,
    },
    /// That the device of this key is let in, which the home has not let in yet,
    /// or no more. A passkey alone signs it, and the device is its person's from
    /// then on: no log of an account says anything of a device, and none lets
    /// itself in, nor another. Nothing else is said of the device or the home, so
    /// no home has words of its own on the account's pages.
    LetIn {
        kid: Digest,
        /// Drawn by the device's own app, which knows by it that the answer is to
        /// what it asked for.
        attempt: [u8; CHALLENGE_BYTES],
        /// Whether its person removed it there, or it ended there: they let it
        /// back in, and the pages ask them that.
        removed: bool,
    },
}

impl std::fmt::Debug for Purpose {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::SignIn => f.write_str("a sign-in"),
            Self::Confirm { subject, .. } => write!(f, "a confirmation of {subject}"),
            Self::LetIn { kid, .. } => write!(f, "that the device {kid} is let in"),
        }
    }
}

impl Purpose {
    pub const fn name(&self) -> &'static str {
        match self {
            Self::SignIn => "sign_in",
            Self::Confirm { .. } => "confirm",
            Self::LetIn { .. } => "let_in",
        }
    }
}

impl Request {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "request")?;
        fields.protocol(PROTOCOL)?;
        let purpose = fields
            .get("purpose")
            .ok_or(Invalid::MissingField("purpose"))?
            .as_text();
        let (own, optional): (&[&'static str], &[&'static str]) = match purpose {
            Some("sign_in") => (&["return"], &[]),
            Some("confirm") => (&["return", "subject"], &["record", "title"]),
            Some("let_in") => (&["kid", "attempt"], &["removed"]),
            // A signature for a registry is no home's to ask for: the
            // account's own pages alone do.
            _ => return Err(Invalid::field("purpose")),
        };
        let common = ["protocol", "purpose", "audience", "challenge", "expires_at"];
        fields.only(&[&common, own].concat(), optional)?;
        let audience = fields.need("audience", Home::read)?;
        let challenge = fields.need("challenge", bytes)?;
        let expires_at = fields.need("expires_at", time)?;
        let digest = |value: &Value| Digest::parse(value.as_text()?).ok();
        if purpose == Some("let_in") {
            return Ok(Self {
                audience,
                challenge,
                expires_at,
                return_to: None,
                purpose: Purpose::LetIn {
                    kid: fields.need("kid", digest)?,
                    attempt: fields.need("attempt", bytes)?,
                    // Said where it is so, and nowhere else.
                    removed: fields
                        .may("removed", |value| value.as_bool().filter(|is| *is))?
                        .is_some(),
                },
            });
        }
        let return_to = fields.need("return", |value| {
            Address::read(value).filter(|address| address.home() == audience)
        })?;
        let purpose = if purpose == Some("sign_in") {
            Purpose::SignIn
        } else {
            let subject = fields.need("subject", digest)?;
            let record = fields.may("record", |value| {
                let record = Record::read(value).ok()?;
                (record.digest() == subject).then(|| Box::new(record))
            })?;
            let title = fields.may("title", |value| text(value, MAX_TITLE_BYTES))?;
            if record.is_some() && title.is_none() {
                return Err(Invalid::MissingField("title"));
            }
            Purpose::Confirm {
                subject,
                record,
                title,
            }
        };
        Ok(Self {
            audience,
            challenge,
            expires_at,
            return_to: Some(return_to),
            purpose,
        })
    }

    pub fn to_json(&self) -> Value {
        let mut members = Members::from([
            ("protocol".to_owned(), PROTOCOL.into()),
            ("purpose".to_owned(), self.purpose.name().into()),
            ("audience".to_owned(), self.audience.as_str().into()),
            ("challenge".to_owned(), encoded(&self.challenge)),
            ("expires_at".to_owned(), number(self.expires_at)),
        ]);
        let mut says = |name: &str, text: &str| {
            members.insert(name.to_owned(), text.into());
        };
        if let Some(return_to) = &self.return_to {
            says("return", return_to.as_str());
        }
        match &self.purpose {
            Purpose::SignIn => {}
            Purpose::Confirm {
                subject,
                record,
                title,
            } => {
                says("subject", &subject.to_string());
                if let Some(title) = title {
                    says("title", title);
                }
                if let Some(record) = record {
                    members.insert("record".to_owned(), record.to_json());
                }
            }
            Purpose::LetIn {
                kid,
                attempt,
                removed,
            } => {
                says("kid", &kid.to_string());
                members.insert("attempt".to_owned(), encoded(attempt));
                if *removed {
                    members.insert("removed".to_owned(), Value::Bool(true));
                }
            }
        }
        Value::Object(members)
    }

    /// What a key of the account signs.
    pub fn digest(&self) -> Digest {
        Digest::of(written(&self.to_json()).as_bytes())
    }

    /// Whether `challenge` answers this at `home` and `now`.
    fn is_open(
        &self,
        challenge: &[u8; CHALLENGE_BYTES],
        home: &Home,
        now: u64,
    ) -> Result<(), Unanswered> {
        if !eq_ct(challenge, &self.challenge) {
            return Err(Unanswered::UnknownChallenge);
        }
        if now >= self.expires_at {
            return Err(Unanswered::Expired);
        }
        if self.audience != *home {
            return Err(Unanswered::WrongAudience);
        }
        Ok(())
    }
}

/// Why an answer is none to the request it is held to, by the first check
/// that fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unanswered {
    /// It answers another request.
    UnknownChallenge,
    Expired,
    /// The request was minted for another home.
    WrongAudience,
    /// The answer is another account's.
    WrongIdentifier,
    /// A device signed what a passkey alone may.
    PasskeyAlone,
    UnknownKey,
    BadSignature,
    Unasserted(Unasserted),
}

impl Unanswered {
    pub const fn name(self) -> &'static str {
        match self {
            Self::UnknownChallenge => "unknown_challenge",
            Self::Expired => "expired",
            Self::WrongAudience => "wrong_audience",
            Self::WrongIdentifier => "wrong_identifier",
            Self::PasskeyAlone => "passkey_alone",
            Self::UnknownKey => "unknown_key",
            Self::BadSignature => "bad_signature",
            Self::Unasserted(why) => why.name(),
        }
    }
}

/// A passkey's answer, from the account's own pages.
#[derive(Clone, PartialEq, Eq)]
pub struct PasskeyAnswer {
    pub challenge: [u8; CHALLENGE_BYTES],
    pub identifier: Identifier,
    pub credential_id: Vec<u8>,
    pub assertion: Assertion,
}

impl std::fmt::Debug for PasskeyAnswer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "an answer of {} by {:?}",
            self.identifier, self.assertion
        )
    }
}

impl PasskeyAnswer {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "answer")?;
        let own = ["challenge", "identifier", "credential_id"];
        fields.only(&[own.as_slice(), &PARTS].concat(), &[])?;
        Ok(Self {
            challenge: fields.need("challenge", bytes)?,
            identifier: fields.need("identifier", Identifier::read)?,
            credential_id: fields.need("credential_id", |value| {
                super::some_bytes(value, MAX_CREDENTIAL_ID_BYTES)
            })?,
            assertion: Assertion {
                authenticator_data: fields.need("authenticator_data", part)?,
                client_data: fields.need("client_data", part)?,
                signature: fields.need("signature", part)?,
            },
        })
    }

    pub fn to_json(&self) -> Value {
        object([
            ("challenge", encoded(&self.challenge)),
            ("identifier", self.identifier.to_string().as_str().into()),
            ("credential_id", encoded(&self.credential_id)),
            (
                "authenticator_data",
                encoded(&self.assertion.authenticator_data),
            ),
            ("client_data", encoded(&self.assertion.client_data)),
            ("signature", encoded(&self.assertion.signature)),
        ])
    }

    /// Whether it says that it is an answer to `request`, in what was signed as
    /// beside it. Whether a passkey did sign it, and whose, `verify` finds.
    pub fn is_to(&self, request: &Request) -> bool {
        self.challenge == request.challenge && self.assertion.is_over(&request.digest())
    }

    /// The passkey of `account` that signed `request`, which this home
    /// minted and holds.
    pub fn verify<'a>(
        &self,
        request: &Request,
        account: &'a State,
        home: &Home,
        now: u64,
        verifier: &dyn Verifier,
    ) -> Result<&'a Key, Unanswered> {
        request.is_open(&self.challenge, home, now)?;
        if self.identifier != account.identifier {
            return Err(Unanswered::WrongIdentifier);
        }
        let (key, point) = account
            .passkey(&self.credential_id)
            .ok_or(Unanswered::UnknownKey)?;
        self.assertion
            .verify(
                point,
                &request.digest(),
                &account.directory.home(),
                verifier,
            )
            .map_err(Unanswered::Unasserted)?;
        Ok(key)
    }
}

/// A device's own answer.
#[derive(Clone, PartialEq, Eq)]
pub struct DeviceAnswer {
    pub challenge: [u8; CHALLENGE_BYTES],
    pub kid: Digest,
    pub signature: [u8; 64],
}

impl std::fmt::Debug for DeviceAnswer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "an answer of device {}", self.kid)
    }
}

impl DeviceAnswer {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "answer")?;
        fields.only(&["challenge", "kid", "sig"], &[])?;
        Ok(Self {
            challenge: fields.need("challenge", bytes)?,
            kid: fields.need("kid", |value| Digest::parse(value.as_text()?).ok())?,
            signature: fields.need("sig", bytes)?,
        })
    }

    pub fn to_json(&self) -> Value {
        object([
            ("challenge", encoded(&self.challenge)),
            ("kid", self.kid.to_string().as_str().into()),
            ("sig", encoded(&self.signature)),
        ])
    }

    /// Whether the device whose public key is `key` signed `request`, which this
    /// home minted and holds. The home has the key of the device itself: of its
    /// hello, and of its row once it is let in.
    pub fn verify(
        &self,
        request: &Request,
        key: &[u8; 32],
        home: &Home,
        now: u64,
        verifier: &dyn Verifier,
    ) -> Result<(), Unanswered> {
        let signed = request.digest();
        self.verify_over(signed.as_bytes(), request, (key, home), now, verifier)
    }

    /// The same of one that signed `signed` for it.
    pub(crate) fn verify_over(
        &self,
        signed: &[u8],
        request: &Request,
        (key, home): (&[u8; 32], &Home),
        now: u64,
        verifier: &dyn Verifier,
    ) -> Result<(), Unanswered> {
        request.is_open(&self.challenge, home, now)?;
        // No device lets itself in, nor another.
        if matches!(request.purpose, Purpose::LetIn { .. }) {
            return Err(Unanswered::PasskeyAlone);
        }
        if self.kid != Digest::of(key) {
            return Err(Unanswered::UnknownKey);
        }
        if verifier.ed25519(key, signed, &self.signature) {
            Ok(())
        } else {
            Err(Unanswered::BadSignature)
        }
    }
}

/// The fragment that carries a request or an answer, as `to_json` has it.
pub fn fragment(document: &Value) -> String {
    b64::encode_url(written(document).as_bytes())
}

/// Text that is no fragment.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FragmentRefusal {
    /// Past `MAX_FRAGMENT_BYTES`. It is not decoded.
    TooLarge,
    /// No object in its canonical form.
    Invalid,
}

impl FragmentRefusal {
    pub const fn name(self) -> &'static str {
        match self {
            Self::TooLarge => "too_large",
            Self::Invalid => "invalid_fragment",
        }
    }
}

/// The document a fragment carries.
pub fn parse_fragment(text: &str) -> Result<Value, FragmentRefusal> {
    if text.len() > MAX_FRAGMENT_BYTES {
        return Err(FragmentRefusal::TooLarge);
    }
    let read = || {
        let bytes = b64::decode_url(text)?;
        let value = json::read(&bytes).ok()?;
        let canonical = jcs::canonical(&value).ok()?;
        (value.as_object().is_some() && canonical.as_bytes() == bytes).then_some(value)
    };
    read().ok_or(FragmentRefusal::Invalid)
}
