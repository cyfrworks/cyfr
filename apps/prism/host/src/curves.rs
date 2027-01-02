// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The two curves an account's keys are on, by which its log is walked.

use p256::ecdsa::signature::Verifier as _;
use prima::identity::Verifier;

pub(crate) struct Curves;

impl Verifier for Curves {
    fn ed25519(&self, key: &[u8; 32], message: &[u8], signature: &[u8; 64]) -> bool {
        let signature = ed25519_dalek::Signature::from_bytes(signature);
        ed25519_dalek::VerifyingKey::from_bytes(key)
            .is_ok_and(|key| key.verify_strict(message, &signature).is_ok())
    }

    fn es256(&self, key: &[u8; 65], message: &[u8], signature: &[u8]) -> bool {
        let signature = p256::ecdsa::Signature::from_der(signature);
        let key = p256::ecdsa::VerifyingKey::from_sec1_bytes(key);
        matches!(
            (key, signature),
            (Ok(key), Ok(signature)) if key.verify(message, &signature).is_ok()
        )
    }

    fn is_point(&self, point: &[u8; 65]) -> bool {
        p256::PublicKey::from_sec1_bytes(point).is_ok()
    }
}

#[cfg(test)]
mod tests {
    use prima::b64;
    use prima::identity::grammar::Home;
    use prima::identity::web_authn::{Registration, Unregistered};
    use prima::testkit::{own_vectors, text};

    use super::*;

    type Json = serde_json::Value;

    fn bytes(json: &Json) -> Vec<u8> {
        b64::decode_url(text(json)).unwrap()
    }

    /// What a passkey that was just made comes to by these curves: `sign_up.json`.
    #[test]
    fn a_passkey_just_made_is_of_these_curves_or_none() {
        let vectors = own_vectors("sign_up");
        let asked = vectors.section("registration");
        let challenge = bytes(&asked["challenge"]).try_into().unwrap();
        let origin = Home::parse(text(vectors.section("directory"))).unwrap();
        let comes_to = |case: &Json| {
            let made = Registration {
                credential_id: bytes(&case["credential_id"]),
                attestation: bytes(&case["attestation"]),
                client_data: bytes(&case["client_data"]),
            };
            let made = made.verify(&challenge, &origin, &Curves);
            made.map_err(Unregistered::name)
        };
        for case in vectors.cases("registrations") {
            let point = comes_to(case).unwrap().key.point;
            assert_eq!(point.to_vec(), bytes(&case["result"]["pub"]));
        }
        let refused = vectors.cases("refused");
        assert!(refused.iter().any(|case| case["error"] == "off_curve"));
        for case in refused {
            let why = comes_to(case).unwrap_err();
            assert_eq!(why, text(&case["error"]), "{}", case["name"]);
        }
    }
}
