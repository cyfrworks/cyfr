// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-device-proof/v1`: what a home asks a device's key to sign, and
//! what comes back.
//!
//! A challenge names everything it is good for: its purpose, the home, the
//! athanor, the device and the key that must answer. So a proof made for
//! one is none for any other. The home keeps the challenge it issued and
//! holds the proof to that, never to what the proof says of itself. A
//! challenge is answered once: whoever keeps it takes it out as it is held.

use crate::identity::Verifier;
use crate::identity::grammar::{Home, Invalid};
use crate::json::{MAX_SAFE_INTEGER, Members, Value};
use crate::secret::eq_ct;

use super::Signer;
use super::came::Came;
use super::fields::{Fields, Id, bytes, encoded, home, id, invalid, number, text, time, written};

/// The protocol a challenge and its proof name.
pub const PROTOCOL: &str = "cyfr-device-proof/v1";

/// How long a challenge can be answered after it is issued.
pub const LIFETIME_MS: u64 = 60_000;

pub const NONCE_BYTES: usize = 32;

/// Every purpose, as the wire names them.
pub const PURPOSES: [&str; 4] = ["connect", "renew", "unlock", "lock"];

/// What every challenge names.
pub const BINDING: [&str; 6] = [
    "protocol",
    "purpose",
    "home",
    "athanor",
    "client_id",
    "device_key",
];

/// What one that is answered in its time names beside.
pub const FRESHNESS: [&str; 2] = ["nonce", "expires_at"];

/// Which home asks which device, and for whose athanor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Binding {
    pub home: Home,
    pub athanor: Id,
    /// What the home calls the device.
    pub client_id: Id,
    /// The key that must answer.
    pub device_key: [u8; 32],
}

/// What a device proves its key for while it is there. What lets it in names how
/// it came, as the home sees it, and a device that came another way signs none
/// of it (`Challenge::is_for`): somebody passed it on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Purpose {
    /// A new connection under its certificate.
    Connect(Came),
    /// A new certificate.
    Renew(Came),
    /// A session in the browser beside it, by the name it will have.
    Unlock { session: Id },
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Asked {
    Now {
        purpose: Purpose,
        nonce: [u8; NONCE_BYTES],
        expires_at: u64,
    },
    /// The end of the one session it names. It has no nonce and no expiry,
    /// since it can do nothing else: the device signs it as it unlocks and
    /// sends it whenever it locks.
    Lock { session: Id },
}

/// What a device is asked to sign.
#[derive(Clone, PartialEq, Eq)]
pub struct Challenge {
    binding: Binding,
    asked: Asked,
}

impl std::fmt::Debug for Challenge {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "a challenge to {} to {}",
            self.binding.client_id,
            self.purpose()
        )
    }
}

impl Challenge {
    /// One that is answered within `LIFETIME_MS` of `now`. `nonce` is drawn
    /// for it and for nothing else.
    pub fn issue(binding: Binding, purpose: Purpose, nonce: [u8; NONCE_BYTES], now: u64) -> Self {
        let expires_at = now.saturating_add(LIFETIME_MS).min(MAX_SAFE_INTEGER);
        Self {
            binding,
            asked: Asked::Now {
                purpose,
                nonce,
                expires_at,
            },
        }
    }

    /// The one a proof that locks `session` is held to. A home makes it as
    /// the proof comes, of the session it would end.
    pub fn lock(binding: Binding, session: Id) -> Self {
        Self {
            binding,
            asked: Asked::Lock { session },
        }
    }

    pub fn binding(&self) -> &Binding {
        &self.binding
    }

    /// The purpose, as the wire names it.
    pub const fn purpose(&self) -> &'static str {
        match &self.asked {
            Asked::Now { purpose, .. } => match purpose {
                Purpose::Connect(_) => "connect",
                Purpose::Renew(_) => "renew",
                Purpose::Unlock { .. } => "unlock",
            },
            Asked::Lock { .. } => "lock",
        }
    }

    /// The session it is to begin or to end.
    pub const fn session(&self) -> Option<&Id> {
        match &self.asked {
            Asked::Now {
                purpose: Purpose::Unlock { session },
                ..
            }
            | Asked::Lock { session } => Some(session),
            Asked::Now { .. } => None,
        }
    }

    /// How the device came that it lets in, as the home sees it.
    pub const fn came(&self) -> Option<&Came> {
        match &self.asked {
            Asked::Now {
                purpose: Purpose::Connect(came) | Purpose::Renew(came),
                ..
            } => Some(came),
            Asked::Now { .. } | Asked::Lock { .. } => None,
        }
    }

    /// Whether a device that went to `home` and came there so may sign it.
    pub fn is_for(&self, home: &Home, came: &Came) -> bool {
        self.binding.home == *home && self.came().is_none_or(|it| it == came)
    }

    const fn nonce(&self) -> Option<&[u8; NONCE_BYTES]> {
        match &self.asked {
            Asked::Now { nonce, .. } => Some(nonce),
            Asked::Lock { .. } => None,
        }
    }

    /// The instant it is no longer answered from.
    pub const fn expires_at(&self) -> Option<u64> {
        match &self.asked {
            Asked::Now { expires_at, .. } => Some(*expires_at),
            Asked::Lock { .. } => None,
        }
    }

    pub fn read(value: &Value) -> Result<Self, Invalid> {
        Self::of(Fields::of(value, "challenge")?, &[])
    }

    /// The challenge among `fields`, which hold `beside` and nothing else.
    fn of(fields: Fields<'_>, beside: &[&'static str]) -> Result<Self, Invalid> {
        fields.protocol(PROTOCOL)?;
        let purpose = fields
            .get("purpose")
            .ok_or(Invalid::MissingField("purpose"))?
            .as_text();
        type Names = &'static [&'static str];
        let (fresh, own, at_a_link): (Names, Names, Names) = match purpose {
            Some("connect" | "renew") => (&FRESHNESS, &["device_reads"], &["peer"]),
            Some("unlock") => (&FRESHNESS, &["session_id"], &[]),
            Some("lock") => (&[], &["session_id"], &[]),
            _ => return Err(invalid("purpose")),
        };
        fields.only(&[&BINDING, fresh, own, beside].concat(), at_a_link)?;
        let binding = Binding {
            home: fields.need("home", home)?,
            athanor: fields.need("athanor", id)?,
            client_id: fields.need("client_id", id)?,
            device_key: fields.need("device_key", bytes)?,
        };
        let session = || fields.need("session_id", id);
        if fresh.is_empty() {
            return Ok(Self::lock(binding, session()?));
        }
        let nonce = fields.need("nonce", bytes)?;
        let expires_at = fields.need("expires_at", time)?;
        let purpose = match purpose {
            Some("connect") => Purpose::Connect(Came::read(fields, &binding.home)?),
            Some("renew") => Purpose::Renew(Came::read(fields, &binding.home)?),
            _ => Purpose::Unlock {
                session: session()?,
            },
        };
        Ok(Self {
            binding,
            asked: Asked::Now {
                purpose,
                nonce,
                expires_at,
            },
        })
    }

    fn members(&self) -> Members {
        let mut members = Members::from([
            ("protocol".to_owned(), PROTOCOL.into()),
            ("purpose".to_owned(), self.purpose().into()),
            ("home".to_owned(), self.binding.home.as_str().into()),
            ("athanor".to_owned(), text(&self.binding.athanor)),
            ("client_id".to_owned(), text(&self.binding.client_id)),
            ("device_key".to_owned(), encoded(&self.binding.device_key)),
        ]);
        if let Some(nonce) = self.nonce() {
            members.insert("nonce".to_owned(), encoded(nonce));
        }
        if let Some(expires_at) = self.expires_at() {
            members.insert("expires_at".to_owned(), number(expires_at));
        }
        if let Some(session) = self.session() {
            members.insert("session_id".to_owned(), text(session));
        }
        if let Some(came) = self.came() {
            came.write(&mut members);
        }
        members
    }

    pub fn to_json(&self) -> Value {
        Value::Object(self.members())
    }

    /// The bytes the device's key signs: its canonical form.
    pub fn signing_bytes(&self) -> String {
        written(&self.to_json())
    }

    /// The proof by `device`, the key it names.
    pub fn prove(self, device: &dyn Signer) -> Proof {
        let signature = device.sign(self.signing_bytes().as_bytes());
        Proof {
            challenge: self,
            signature,
        }
    }

    /// The first field in which `other` is another challenge.
    fn differs(&self, other: &Self) -> Option<&'static str> {
        let nonces = match (self.nonce(), other.nonce()) {
            (Some(one), Some(two)) => eq_ct(one, two),
            (one, two) => one.is_none() && two.is_none(),
        };
        let (one, two) = (&self.binding, &other.binding);
        let (by, seen) = (self.came(), other.came());
        [
            ("purpose", self.purpose() == other.purpose()),
            ("home", one.home == two.home),
            ("athanor", one.athanor == two.athanor),
            ("client_id", one.client_id == two.client_id),
            ("device_key", one.device_key == two.device_key),
            ("nonce", nonces),
            ("expires_at", self.expires_at() == other.expires_at()),
            ("session_id", self.session() == other.session()),
            ("device_reads", by.map(Came::reads) == seen.map(Came::reads)),
            ("peer", by.map(Came::peer) == seen.map(Came::peer)),
        ]
        .into_iter()
        .find_map(|(field, same)| (!same).then_some(field))
    }
}

/// Why a proof is none of the challenge it is held to, by the first check
/// that fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unproven {
    /// The home keeps none here: it issued none, or it was answered.
    NoChallenge,
    /// It answers another, which differs first in this field.
    ChallengeMismatch(&'static str),
    BadSignature,
    Expired,
}

impl Unproven {
    pub const fn name(self) -> &'static str {
        match self {
            Self::NoChallenge => "no_challenge",
            Self::ChallengeMismatch(_) => "challenge_mismatch",
            Self::BadSignature => "bad_signature",
            Self::Expired => "expired",
        }
    }
}

/// A challenge as a device answered it: every field of it, and `sig`.
#[derive(Clone, PartialEq, Eq)]
pub struct Proof {
    challenge: Challenge,
    signature: [u8; 64],
}

impl std::fmt::Debug for Proof {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a proof of {:?}", self.challenge)
    }
}

impl Proof {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "proof")?;
        Ok(Self {
            challenge: Challenge::of(fields, &["sig"])?,
            signature: fields.need("sig", bytes)?,
        })
    }

    pub fn to_json(&self) -> Value {
        let mut members = self.challenge.members();
        members.insert("sig".to_owned(), encoded(&self.signature));
        Value::Object(members)
    }

    /// The challenge it says it answers, by which a home finds the session
    /// a lock would end. It is what the device says, until `verify`.
    pub fn challenge(&self) -> &Challenge {
        &self.challenge
    }

    /// Whether the key `held` names answered it by `now`. `held` is the
    /// challenge the home keeps for this connection or this exchange, or the
    /// one it makes of the session a lock would end, which asks no clock.
    /// The curve is `verifier`'s to check.
    pub fn verify(
        &self,
        held: Option<&Challenge>,
        now: u64,
        verifier: &dyn Verifier,
    ) -> Result<(), Unproven> {
        let held = held.ok_or(Unproven::NoChallenge)?;
        if let Some(field) = self.challenge.differs(held) {
            return Err(Unproven::ChallengeMismatch(field));
        }
        let (key, message) = (&held.binding.device_key, held.signing_bytes());
        if !verifier.ed25519(key, message.as_bytes(), &self.signature) {
            return Err(Unproven::BadSignature);
        }
        match held.expires_at() {
            Some(expires_at) if now >= expires_at => Err(Unproven::Expired),
            _ => Ok(()),
        }
    }
}
