// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-device-proof/v1` as a device answers it: the challenge a home
//! gives over the device channel, and the proof that goes back.
//!
//! A home holds a proof to the challenge it issued. A device holds the
//! challenge to what it knows: that it is of the home it is connected to,
//! and asks for this very key.

use prima::b64;
use prima::identity::grammar::Home;
use prima::jcs;
use prima::json::Value;

use crate::keys::{PublicKey, Signature};
use crate::outside::Millis;
use crate::wire::{Fields, Unfit};

const PROTOCOL: &str = "cyfr-device-proof/v1";

/// The most characters a name a home gives has.
const MAX_ID_CHARS: usize = 128;

const BINDING: [&str; 6] = [
    "protocol",
    "purpose",
    "home",
    "athanor",
    "client_id",
    "device_key",
];
const FRESHNESS: [&str; 2] = ["nonce", "expires_at"];

/// What a proof is good for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Purpose {
    /// A new connection under the device's certificate.
    Connect,
    /// A new certificate.
    Renew,
    /// A session.
    Unlock,
    /// The end of one session, which is signed as it is unlocked and sent
    /// whenever it is locked.
    Lock,
}

/// Why a device does not answer a challenge.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unanswerable {
    /// It is no challenge of this protocol.
    Unfit(Unfit),
    /// It is for another home than the one that sent it.
    OtherHome,
    /// It asks another key.
    OtherKey,
    Expired,
}

impl From<Unfit> for Unanswerable {
    fn from(unfit: Unfit) -> Self {
        Self::Unfit(unfit)
    }
}

/// A challenge this device may prove its key by.
#[derive(Clone, PartialEq)]
pub struct Proof {
    challenge: Value,
    purpose: Purpose,
}

impl std::fmt::Debug for Proof {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a proof to {:?}", self.purpose)
    }
}

/// What a home names a thing by: 1 to 128 of `A-Za-z0-9_-`, a letter or a
/// digit first.
fn is_id(value: &Value) -> Option<()> {
    let text = value.as_text()?;
    let held = text.starts_with(|c: char| c.is_ascii_alphanumeric())
        && text.len() <= MAX_ID_CHARS
        && text
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    held.then_some(())
}

impl Proof {
    /// The challenge `value` is, sent by `home` to the device of `key`.
    pub fn read(
        value: &Value,
        home: &Home,
        key: &PublicKey,
        now: Millis,
    ) -> Result<Self, Unanswerable> {
        const WHOLE: &str = "challenge";
        let fields = Fields::of(value, WHOLE)?;
        fields.need("protocol", |it| {
            (it.as_text() == Some(PROTOCOL)).then_some(())
        })?;
        let purpose = fields.need("purpose", |it| {
            Some(match it.as_text()? {
                "connect" => Purpose::Connect,
                "renew" => Purpose::Renew,
                "unlock" => Purpose::Unlock,
                "lock" => Purpose::Lock,
                _ => return None,
            })
        })?;
        let (fresh, own): (&[&'static str], &[&'static str]) = match purpose {
            Purpose::Connect | Purpose::Renew => (&FRESHNESS, &[]),
            Purpose::Unlock => (&FRESHNESS, &["session_id"]),
            Purpose::Lock => (&[], &["session_id"]),
        };
        fields.only(WHOLE, &[&BINDING, fresh, own].concat(), &[])?;
        let asks = fields.need("home", |it| Home::parse(it.as_text()?))?;
        fields.need("athanor", is_id)?;
        fields.need("client_id", is_id)?;
        fields.may("session_id", is_id)?;
        let asked = fields.need("device_key", bytes::<32>)?;
        fields.may("nonce", bytes::<32>)?;
        let expires_at = fields.may("expires_at", Value::as_integer)?;
        if asks != *home {
            return Err(Unanswerable::OtherHome);
        }
        if asked != key.0 {
            return Err(Unanswerable::OtherKey);
        }
        if expires_at.is_some_and(|at| now >= at) {
            return Err(Unanswerable::Expired);
        }
        Ok(Self {
            challenge: value.clone(),
            purpose,
        })
    }

    pub fn purpose(&self) -> Purpose {
        self.purpose
    }

    /// What the device's key signs: the challenge's canonical form.
    pub fn message(&self) -> Vec<u8> {
        jcs::canonical(&self.challenge)
            .expect("a challenge that was read holds no number without a form")
            .into_bytes()
    }

    /// What goes back: the challenge, signed.
    pub fn signed(&self, signature: &Signature) -> Value {
        let mut members = self.challenge.as_object().cloned().unwrap_or_default();
        members.insert(
            "sig".to_owned(),
            b64::encode_url(&signature.0).as_str().into(),
        );
        Value::Object(members)
    }
}

/// `N` bytes in unpadded base64url.
fn bytes<const N: usize>(value: &Value) -> Option<[u8; N]> {
    b64::decode_url(value.as_text()?)?.try_into().ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keys::{Holder as _, Unattended};
    use crate::testkit::FakeHolder;
    use prima::json::read;
    use prima::testkit::{integer, text, vectors};
    use serde_json::Value as Json;

    fn value(json: &Json) -> Value {
        read(json.to_string().as_bytes()).unwrap()
    }

    /// Every proof the vectors pin that is signed by its own key, made here
    /// from its challenge and that key's seed.
    #[test]
    fn the_vectors_proofs() {
        for (file, expected) in [("device_cert", 2), ("device_unlock", 2)] {
            let vectors = vectors(file);
            let keys = vectors.section("keys");
            let seed = prima::b64::decode_url(text(&keys["device_1"]["seed"])).unwrap();
            let holder = FakeHolder::of_seed(seed.try_into().unwrap());
            let mut made = 0;
            for (name, proof) in vectors.section("proofs").as_object().unwrap() {
                let mut challenge = proof.clone();
                challenge.as_object_mut().unwrap().remove("sig").unwrap();
                let home = Home::parse(text(&challenge["home"])).unwrap();
                let now = challenge["expires_at"].as_u64().map_or(0, |at| at - 1);
                let read = Proof::read(&value(&challenge), &home, &holder.key(), now).unwrap();
                let signature = holder.sign_unattended(Unattended::Proof(&read)).unwrap();
                let same = read.signed(&signature) == value(proof);
                assert_eq!(same, !name.starts_with("by_another"), "{name}");
                made += usize::from(same);
            }
            assert_eq!(made, expected, "{file}");
        }
    }

    #[test]
    fn a_challenge_is_held_to_what_the_device_knows() {
        let vectors = vectors("device_cert");
        let connect = &vectors.section("challenges")["connect"];
        let key = PublicKey(
            prima::b64::decode_url(text(&connect["device_key"]))
                .unwrap()
                .try_into()
                .unwrap(),
        );
        let home = Home::parse("https://alice.example").unwrap();
        let until = integer(&connect["expires_at"]);
        let read = |json: &Json, home: &Home, key: &PublicKey, now| {
            Proof::read(&value(json), home, key, now).map(|it| it.purpose())
        };
        assert_eq!(read(connect, &home, &key, until - 1), Ok(Purpose::Connect));
        assert_eq!(
            read(connect, &home, &key, until),
            Err(Unanswerable::Expired)
        );
        let other = Home::parse("https://bob.example").unwrap();
        assert_eq!(read(connect, &other, &key, 0), Err(Unanswerable::OtherHome));
        let another = PublicKey([7; 32]);
        assert_eq!(
            read(connect, &home, &another, 0),
            Err(Unanswerable::OtherKey)
        );
        for case in vectors.cases("challenge_refusals") {
            let refused = read(&case["challenge"], &home, &key, 0);
            assert!(
                matches!(refused, Err(Unanswerable::Unfit(_))),
                "{}",
                case["name"]
            );
        }
    }
}
