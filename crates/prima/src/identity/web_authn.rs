// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A passkey's assertion (WebAuthn §7.2), held to the one challenge, origin
//! and relying party it was asked for.

use crate::digest::Digest;
use crate::identity::Verifier;
use crate::identity::grammar::{Fields, Home, encoded, some_bytes};
use crate::json::{self, Value, object};
use crate::secret::eq_ct;

/// The most bytes one part of an assertion spans.
const MAX_PART_BYTES: usize = 16_384;

/// The bytes authenticator data has before anything that may be left out:
/// the relying party's hash, the flags and the counter.
const FIXED_BYTES: usize = 37;
const USER_PRESENT: u8 = 0x01;
const USER_VERIFIED: u8 = 0x04;

/// What a passkey answered a challenge with.
#[derive(Clone, PartialEq, Eq)]
pub struct Assertion {
    pub authenticator_data: Vec<u8>,
    pub client_data: Vec<u8>,
    pub signature: Vec<u8>,
}

impl std::fmt::Debug for Assertion {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "an assertion of {} bytes", self.signature.len())
    }
}

/// Why an assertion is not one of its key over its challenge, by the first
/// check that fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unasserted {
    Malformed,
    WrongType,
    WrongChallenge,
    WrongOrigin,
    CrossOrigin,
    WrongRp,
    UserNotPresent,
    UserNotVerified,
    BadSignature,
}

impl Unasserted {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Malformed => "malformed",
            Self::WrongType => "wrong_type",
            Self::WrongChallenge => "wrong_challenge",
            Self::WrongOrigin => "wrong_origin",
            Self::CrossOrigin => "cross_origin",
            Self::WrongRp => "wrong_rp",
            Self::UserNotPresent => "user_not_present",
            Self::UserNotVerified => "user_not_verified",
            Self::BadSignature => "bad_signature",
        }
    }
}

pub(crate) const PARTS: [&str; 3] = ["authenticator_data", "client_data", "signature"];

pub(crate) fn part(value: &Value) -> Option<Vec<u8>> {
    some_bytes(value, MAX_PART_BYTES)
}

impl Assertion {
    /// The assertion an entry's `sig` holds.
    pub(crate) fn read(value: &Value) -> Option<Self> {
        let fields = Fields::of(value, "sig").ok()?;
        fields.only(&PARTS, &[]).ok()?;
        Some(Self {
            authenticator_data: part(fields.get("authenticator_data")?)?,
            client_data: part(fields.get("client_data")?)?,
            signature: part(fields.get("signature")?)?,
        })
    }

    pub(crate) fn to_json(&self) -> Value {
        object([
            ("authenticator_data", encoded(&self.authenticator_data)),
            ("client_data", encoded(&self.client_data)),
            ("signature", encoded(&self.signature)),
        ])
    }

    /// Whether it says that it was made over `challenge`. That a passkey made it
    /// at all is not said by that.
    pub(crate) fn is_over(&self, challenge: &Digest) -> bool {
        let client = json::read(&self.client_data).ok();
        let said = client
            .as_ref()
            .and_then(|it| it.get("challenge")?.as_text());
        said == Some(&crate::b64::encode_url(challenge.as_bytes()))
    }

    /// Whether `point`'s passkey made this at `origin`, over `challenge`,
    /// with its person present and verified.
    pub fn verify(
        &self,
        point: &[u8; 65],
        challenge: &Digest,
        origin: &Home,
        verifier: &dyn Verifier,
    ) -> Result<(), Unasserted> {
        let client = json::read(&self.client_data)
            .ok()
            .filter(|client| client.as_object().is_some())
            .ok_or(Unasserted::Malformed)?;
        let said = |name: &str| client.get(name).and_then(Value::as_text).unwrap_or("");
        let expected = crate::b64::encode_url(challenge.as_bytes());
        if said("type") != "webauthn.get" {
            return Err(Unasserted::WrongType);
        }
        if !eq_ct(said("challenge").as_bytes(), expected.as_bytes()) {
            return Err(Unasserted::WrongChallenge);
        }
        if said("origin") != origin.as_str() {
            return Err(Unasserted::WrongOrigin);
        }
        if client.get("crossOrigin").and_then(Value::as_bool) == Some(true) {
            return Err(Unasserted::CrossOrigin);
        }
        let data = &self.authenticator_data;
        let (Some((rp, rest)), true) = (data.split_first_chunk::<32>(), data.len() >= FIXED_BYTES)
        else {
            return Err(Unasserted::Malformed);
        };
        if !eq_ct(rp, Digest::of(origin.host().as_bytes()).as_bytes()) {
            return Err(Unasserted::WrongRp);
        }
        let flags = rest.first().copied().unwrap_or_default();
        if flags & USER_PRESENT == 0 {
            return Err(Unasserted::UserNotPresent);
        }
        if flags & USER_VERIFIED == 0 {
            return Err(Unasserted::UserNotVerified);
        }
        let client = Digest::of(&self.client_data);
        let message = [data.as_slice(), client.as_bytes()].concat();
        if verifier.es256(point, &message, &self.signature) {
            Ok(())
        } else {
            Err(Unasserted::BadSignature)
        }
    }
}
