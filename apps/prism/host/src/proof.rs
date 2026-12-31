// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-device-proof/v1` (`prima::device::proof`) from the device's side.
//!
//! A home holds a proof to the challenge it issued. A device holds the
//! challenge to what it knows: that it is of the home it is connected to,
//! and asks for this very key. Whether it is answered in its time is the
//! home's to say, by the home's clock.

use prima::device::Signer;
use prima::device::proof::{Challenge, Proof};
use prima::identity::grammar::Home;

use crate::keys::{PublicKey, Signature};

/// A challenge this device may prove its key by.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProofRequest(Challenge);

/// A signature the holder has made already. It may refuse to make one, which
/// a `Signer` has no way to say, so it is asked first.
struct Made([u8; 64]);

impl Signer for Made {
    fn sign(&self, _: &[u8]) -> [u8; 64] {
        self.0
    }
}

impl ProofRequest {
    /// `challenge`, where it is of `home`, which sent it, to the device of
    /// `key`.
    pub fn of(challenge: Challenge, home: &Home, key: &PublicKey) -> Option<Self> {
        let binding = challenge.binding();
        let is_its = binding.home == *home && binding.device_key == key.0;
        is_its.then_some(Self(challenge))
    }

    /// The bytes the device's key signs.
    pub fn message(&self) -> Vec<u8> {
        self.0.signing_bytes().into_bytes()
    }

    /// What goes back: the challenge, signed.
    pub fn answer(self, signature: &Signature) -> Proof {
        self.0.prove(&Made(signature.0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keys::{Holder as _, Unattended};
    use crate::testkit::FakeHolder;
    use prima::json::{Value, read};
    use prima::testkit::{text, vectors};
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
                let challenge = Challenge::read(&value(&challenge)).unwrap();
                let request = ProofRequest::of(challenge, &home, &holder.key()).unwrap();
                let signature = holder.sign_unattended(Unattended::Proof(&request)).unwrap();
                let same = request.answer(&signature).to_json() == value(proof);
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
        let of = |home: &Home, key: &PublicKey| {
            let challenge = Challenge::read(&value(connect)).unwrap();
            ProofRequest::of(challenge, home, key).map(|it| it.0.purpose())
        };
        assert_eq!(of(&home, &key), Some("connect"));
        let other = Home::parse("https://bob.example").unwrap();
        assert_eq!(of(&other, &key), None);
        assert_eq!(of(&home, &PublicKey([7; 32])), None);
    }
}
