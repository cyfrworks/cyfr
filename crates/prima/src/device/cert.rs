// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-device-cert/v2`: a home's own word that a device is let in there,
//! for one athanor and a short time.
//!
//! The home signs it with its installation key and is the only one that
//! ever reads it back, under the public half it holds.

use crate::digest::Digest;
use crate::identity::grammar::{Home, Invalid};
use crate::identity::{Identifier, Verifier};
use crate::json::{MAX_SAFE_INTEGER, Members, Value};

use super::Signer;
use super::fields::{
    Fields, Id, bytes, digest, encoded, home, id, identifier, invalid, number, text, time, written,
};

/// The protocol a certificate names.
pub const PROTOCOL: &str = "cyfr-device-cert/v2";

const FIELDS: [&str; 10] = [
    "protocol",
    "kid",
    "client_id",
    "identifier",
    "head",
    "athanor",
    "audience",
    "not_before",
    "expires_at",
    "sig",
];

/// What a certificate says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Terms {
    /// The device's key, as its account's log names it.
    pub kid: Digest,
    /// What the home calls the device.
    pub client_id: Id,
    /// The account the key is of.
    pub identifier: Identifier,
    /// The last entry of the account's log as the home had read it.
    pub head: Digest,
    pub athanor: Id,
    /// The home that issues it, and the only one it is good at.
    pub audience: Home,
    pub not_before: u64,
    /// After `not_before`. From this instant on it is good nowhere.
    pub expires_at: u64,
}

impl Terms {
    fn members(&self) -> Members {
        Members::from([
            ("protocol".to_owned(), PROTOCOL.into()),
            ("kid".to_owned(), text(self.kid)),
            ("client_id".to_owned(), text(&self.client_id)),
            ("identifier".to_owned(), text(self.identifier)),
            ("head".to_owned(), text(self.head)),
            ("athanor".to_owned(), text(&self.athanor)),
            ("audience".to_owned(), self.audience.as_str().into()),
            ("not_before".to_owned(), number(self.not_before)),
            ("expires_at".to_owned(), number(self.expires_at)),
        ])
    }

    /// The bytes the home signs: the certificate's canonical form without
    /// `sig`.
    pub fn signing_bytes(&self) -> String {
        written(&Value::Object(self.members()))
    }

    /// The certificate that says so, signed by the home's installation key.
    /// Times no certificate has are refused.
    pub fn issue(self, installation: &dyn Signer) -> Result<Certificate, Invalid> {
        if self.not_before > MAX_SAFE_INTEGER {
            return Err(invalid("not_before"));
        }
        if !(self.not_before + 1..=MAX_SAFE_INTEGER).contains(&self.expires_at) {
            return Err(invalid("expires_at"));
        }
        let signature = installation.sign(self.signing_bytes().as_bytes());
        Ok(Certificate {
            terms: self,
            signature,
        })
    }
}

/// A signed certificate. That it is signed by the home that reads it is
/// what `verify` says.
#[derive(Clone, PartialEq, Eq)]
pub struct Certificate {
    terms: Terms,
    signature: [u8; 64],
}

impl std::fmt::Debug for Certificate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a certificate of {}", self.terms.client_id)
    }
}

/// What a certificate is held to where it is presented.
#[derive(Debug, Clone, Copy)]
pub struct Held<'a> {
    /// The address of the home it is presented at.
    pub home: &'a Home,
    /// The head the home's own record of the device names.
    pub head: Digest,
    pub now: u64,
    /// How far the clock may be behind `not_before`. It never lengthens a
    /// certificate's life.
    pub tolerance_ms: u64,
}

/// Why a certificate is not good here, by the first check that fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unaccepted {
    BadSignature,
    /// It was issued for another home.
    WrongAudience,
    /// It was issued under another state of the account.
    StaleHead,
    NotYetValid,
    Expired,
}

impl Unaccepted {
    pub const fn name(self) -> &'static str {
        match self {
            Self::BadSignature => "bad_signature",
            Self::WrongAudience => "wrong_audience",
            Self::StaleHead => "stale_head",
            Self::NotYetValid => "not_yet_valid",
            Self::Expired => "expired",
        }
    }
}

impl Certificate {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "certificate")?;
        fields.protocol(PROTOCOL)?;
        fields.only(&FIELDS, &[])?;
        let kid = fields.need("kid", digest)?;
        let client_id = fields.need("client_id", id)?;
        let identifier = fields.need("identifier", identifier)?;
        let head = fields.need("head", digest)?;
        let athanor = fields.need("athanor", id)?;
        let audience = fields.need("audience", home)?;
        let not_before = fields.need("not_before", time)?;
        let expires_at = fields.need("expires_at", |value| {
            time(value).filter(|expires_at| *expires_at > not_before)
        })?;
        Ok(Self {
            terms: Terms {
                kid,
                client_id,
                identifier,
                head,
                athanor,
                audience,
                not_before,
                expires_at,
            },
            signature: fields.need("sig", bytes)?,
        })
    }

    pub fn to_json(&self) -> Value {
        let mut members = self.terms.members();
        members.insert("sig".to_owned(), encoded(&self.signature));
        Value::Object(members)
    }

    /// What it says, which nobody has to believe before `verify`.
    pub fn terms(&self) -> &Terms {
        &self.terms
    }

    /// Whether `installation`, the home's own public key, signed it, and it
    /// is good for what it is held to. The terms are the home's word from
    /// then on. The curve is `verifier`'s to check.
    pub fn verify(
        &self,
        installation: &[u8; 32],
        held: &Held<'_>,
        verifier: &dyn Verifier,
    ) -> Result<&Terms, Unaccepted> {
        let terms = &self.terms;
        let message = terms.signing_bytes();
        if !verifier.ed25519(installation, message.as_bytes(), &self.signature) {
            return Err(Unaccepted::BadSignature);
        }
        if terms.audience != *held.home {
            return Err(Unaccepted::WrongAudience);
        }
        if terms.head != held.head {
            return Err(Unaccepted::StaleHead);
        }
        if terms.not_before > held.now.saturating_add(held.tolerance_ms) {
            return Err(Unaccepted::NotYetValid);
        }
        if held.now >= terms.expires_at {
            return Err(Unaccepted::Expired);
        }
        Ok(terms)
    }
}
