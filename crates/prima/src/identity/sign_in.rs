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
    /// Where the account's pages send the answer, on the same home.
    pub return_to: Address,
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
}

impl std::fmt::Debug for Purpose {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::SignIn => f.write_str("a sign-in"),
            Self::Confirm { subject, .. } => write!(f, "a confirmation of {subject}"),
        }
    }
}

impl Purpose {
    pub const fn name(&self) -> &'static str {
        match self {
            Self::SignIn => "sign_in",
            Self::Confirm { .. } => "confirm",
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
            Some("sign_in") => (&[], &[]),
            Some("confirm") => (&["subject"], &["record", "title"]),
            // A signature for a registry is no home's to ask for.
            _ => return Err(Invalid::field("purpose")),
        };
        let common = [
            "protocol",
            "purpose",
            "audience",
            "challenge",
            "expires_at",
            "return",
        ];
        fields.only(&[&common, own].concat(), optional)?;
        let audience = fields.need("audience", Home::read)?;
        let challenge = fields.need("challenge", bytes)?;
        let expires_at = fields.need("expires_at", time)?;
        let return_to = fields.need("return", |value| {
            Address::read(value).filter(|address| address.home() == audience)
        })?;
        let purpose = if own.is_empty() {
            Purpose::SignIn
        } else {
            let subject = fields.need("subject", |value| Digest::parse(value.as_text()?).ok())?;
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
            return_to,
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
            ("return".to_owned(), self.return_to.as_str().into()),
        ]);
        if let Purpose::Confirm {
            subject,
            record,
            title,
        } = &self.purpose
        {
            members.insert("subject".to_owned(), subject.to_string().as_str().into());
            if let Some(record) = record {
                members.insert("record".to_owned(), record.to_json());
            }
            if let Some(title) = title {
                members.insert("title".to_owned(), title.as_str().into());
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
    UnknownKey,
    /// The request is not one that is answered so.
    WrongPurpose,
    /// It names a key as its signer, which only a registry's request asks
    /// for.
    WrongSigner,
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
            Self::UnknownKey => "unknown_key",
            Self::WrongPurpose => "wrong_purpose",
            Self::WrongSigner => "wrong_signer",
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
    pub signer: Option<Digest>,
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
        fields.only(&[own.as_slice(), &PARTS].concat(), &["signer"])?;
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
            signer: fields.may("signer", |value| Digest::parse(value.as_text()?).ok())?,
        })
    }

    pub fn to_json(&self) -> Value {
        let mut members = Members::from([
            ("challenge".to_owned(), encoded(&self.challenge)),
            (
                "identifier".to_owned(),
                self.identifier.to_string().as_str().into(),
            ),
            ("credential_id".to_owned(), encoded(&self.credential_id)),
            (
                "authenticator_data".to_owned(),
                encoded(&self.assertion.authenticator_data),
            ),
            (
                "client_data".to_owned(),
                encoded(&self.assertion.client_data),
            ),
            ("signature".to_owned(), encoded(&self.assertion.signature)),
        ]);
        if let Some(signer) = &self.signer {
            members.insert("signer".to_owned(), signer.to_string().as_str().into());
        }
        Value::Object(members)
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
        if self.signer.is_some() {
            return Err(Unanswered::WrongSigner);
        }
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

    /// The device of `account` that signed `request`, which this home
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
        let Some(key @ Key::Device { public }) = account.key(&self.kid) else {
            return Err(Unanswered::UnknownKey);
        };
        if verifier.ed25519(public, request.digest().as_bytes(), &self.signature) {
            Ok(key)
        } else {
            Err(Unanswered::BadSignature)
        }
    }
}

/// A passkey a browser made that no log lists yet. It signs nothing: a
/// device of the account adds it once its person has compared the code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewPasskey {
    pub challenge: [u8; CHALLENGE_BYTES],
    pub identifier: Identifier,
    pub key: Key,
}

impl NewPasskey {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "answer")?;
        fields.only(&["challenge", "identifier", "key"], &[])?;
        Ok(Self {
            challenge: fields.need("challenge", bytes)?,
            identifier: fields.need("identifier", Identifier::read)?,
            key: fields.need("key", |value| {
                Key::read(value).filter(|key| matches!(key, Key::Passkey { .. }))
            })?,
        })
    }

    pub fn to_json(&self) -> Value {
        object([
            ("challenge", encoded(&self.challenge)),
            ("identifier", self.identifier.to_string().as_str().into()),
            ("key", self.key.to_json()),
        ])
    }

    /// What its person compares: the first 16 digits of the key's name.
    pub fn code(&self) -> String {
        self.key.kid().hex()[..16].to_owned()
    }

    /// Whether it was offered in answer to `request`, a sign-in this home
    /// minted and holds.
    pub fn verify(&self, request: &Request, home: &Home, now: u64) -> Result<(), Unanswered> {
        request.is_open(&self.challenge, home, now)?;
        match request.purpose {
            Purpose::SignIn => Ok(()),
            Purpose::Confirm { .. } => Err(Unanswered::WrongPurpose),
        }
    }
}

/// What the account's pages send back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PageAnswer {
    Passkey(PasskeyAnswer),
    New(NewPasskey),
}

impl PageAnswer {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        if value.get("key").is_some() {
            NewPasskey::read(value).map(Self::New)
        } else {
            PasskeyAnswer::read(value).map(Self::Passkey)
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
