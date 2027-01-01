// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `device_cert.json`'s challenges and proofs, and `device_unlock.json`'s.

use std::collections::BTreeMap;

use crate::json::Members;
use crate::testkit::{Vectors, integer, text, vectors};

use super::{Json, bytes, key, proven, refusal, result, said, value};
use crate::device::proof::{
    BINDING, Challenge, FRESHNESS, LIFETIME_MS, NONCE_BYTES, PROTOCOL, PURPOSES, Proof, Purpose,
};

/// A proof reads to itself and is what `device_1` signs, and its challenge
/// is the one a home issues at `issued_at`.
fn is_worked(name: &str, json: &Json, keys: &Json, signer: &str, issued_at: u64) {
    let proof = Proof::read(&value(json)).unwrap();
    assert_eq!(proof.to_json(), value(json), "{name}");
    let challenge = proof.challenge().clone();
    let again = challenge.clone().prove(&key(&keys[signer]));
    assert_eq!(again, proof, "{name}");

    let binding = challenge.binding().clone();
    let session = challenge.session().cloned();
    let purpose = match (challenge.purpose(), session) {
        ("connect", None) => Purpose::Connect(*challenge.came().unwrap()),
        ("renew", None) => Purpose::Renew(*challenge.came().unwrap()),
        ("unlock", Some(session)) => Purpose::Unlock { session },
        ("lock", Some(session)) => {
            assert_eq!(challenge.expires_at(), None);
            assert_eq!(Challenge::lock(binding, session), challenge);
            return;
        }
        other => panic!("{other:?}"),
    };
    assert_eq!(challenge.expires_at(), Some(issued_at + LIFETIME_MS));
    let nonce = bytes(&json["nonce"]);
    assert_eq!(
        Challenge::issue(binding, purpose, nonce, issued_at),
        challenge,
        "{name}"
    );
}

fn challenges(vectors: &Vectors) -> BTreeMap<&'static str, Challenge> {
    let named = vectors.section("challenges").as_object().unwrap();
    named
        .iter()
        .map(|(name, json)| {
            let challenge = Challenge::read(&value(json)).unwrap();
            assert_eq!(challenge.to_json(), value(json), "{name}");
            (name.as_str(), challenge)
        })
        .collect()
}

#[test]
fn a_connections_proof_is_held_to_its_challenge() {
    let vectors = vectors("device_cert");
    assert_eq!(vectors.section("proof_protocol"), PROTOCOL);
    assert_eq!(vectors.section("lifetime_ms"), LIFETIME_MS);
    assert_eq!(vectors.texts("purposes"), PURPOSES[..2]);

    let challenges = challenges(&vectors);
    assert_eq!(challenges.len(), 11);
    let issued_at = integer(vectors.section("issued_at"));
    let proofs = vectors.section("proofs").as_object().unwrap();
    assert_eq!(proofs.len(), 5);
    for (name, json) in proofs {
        let signer = if name == "by_another_key" {
            "device_2"
        } else {
            "device_1"
        };
        is_worked(name, json, vectors.section("keys"), signer, issued_at);
        let read = Proof::read(&value(json)).unwrap();
        let of = if name == "by_another_key" {
            "connect"
        } else {
            name
        };
        assert_eq!(*read.challenge(), challenges[of]);
    }

    let cases = vectors.cases("proof_cases");
    assert_eq!(cases.len(), 16);
    for case in cases {
        let held = &challenges[text(&case["held"])];
        let came = proven(
            &proofs[text(&case["proof"])],
            Some(held),
            integer(&case["now"]),
        );
        assert_eq!(came, result(case), "{}", case["name"]);
    }
    // Once it is answered the home keeps none.
    let after = proven(&proofs["connect"], None, issued_at);
    assert_eq!(after, Err(("no_challenge".to_owned(), None)));
}

#[test]
fn a_malformed_challenge_is_refused() {
    let vectors = vectors("device_cert");
    let cases = vectors.cases("challenge_refusals");
    assert_eq!(cases.len(), 7);
    for case in cases {
        let why = Challenge::read(&value(&case["challenge"])).unwrap_err();
        assert_eq!(said(&why), refusal(case), "{}", case["name"]);
    }
}

#[test]
fn each_purpose_names_exactly_its_fields() {
    let vectors = vectors("device_unlock");
    assert_eq!(vectors.section("protocol"), PROTOCOL);
    let common = vectors.section("common_fields");
    assert_eq!(common.as_object().unwrap().len(), 7);
    assert_eq!(common["binding"], Json::from(BINDING.to_vec()));
    assert_eq!(common["freshness"], Json::from(FRESHNESS.to_vec()));
    assert_eq!(common["nonce_bytes"], NONCE_BYTES);
    assert_eq!(common["lifetime_ms"], LIFETIME_MS);
    assert_eq!(common["signature_bytes"], 64);
    assert_eq!(common["key_bytes"], 32);

    let own = vectors.section("purpose_fields").as_object().unwrap();
    assert_eq!(own.len(), 2);
    let proofs = vectors.section("proofs");
    for (purpose, held) in own {
        assert!(PURPOSES[2..].contains(&purpose.as_str()), "{purpose}");
        let list = |json: &Json| -> Vec<String> {
            let names = json.as_array().unwrap().iter();
            names.map(|name| text(name).to_owned()).collect()
        };
        let mut fields = [list(&common["binding"]), list(&held["fields"])].concat();
        if held["fresh"].as_bool().unwrap() {
            fields.extend(list(&common["freshness"]));
        }
        // It reads with all of them, and with none left out.
        let whole = value(&proofs[purpose]).as_object().unwrap().clone();
        assert_eq!(whole.len(), fields.len() + 1, "{purpose}");
        for field in &fields {
            let mut without: Members = whole.clone();
            assert!(without.remove(field).is_some(), "{purpose} {field}");
            let why = Proof::read(&crate::json::Value::Object(without)).unwrap_err();
            let missing = ("missing_field".to_owned(), Some(field.clone()));
            assert_eq!(said(&why), missing, "{purpose}");
        }
    }
}

/// Changes one field after another, from the last to the first: each time
/// the field that is named is the one changed last.
#[test]
fn a_mismatch_names_the_first_field_that_differs() {
    let vectors = vectors("device_unlock");
    let named = &vectors.section("common_fields")["compared"];
    let order: Vec<&str> = named.as_array().unwrap().iter().map(text).collect();
    let proof = &vectors.section("proofs")["unlock"];
    let mut held = proof.clone();
    held.as_object_mut().unwrap().remove("sig");
    let mut changed = 0;
    for field in order.iter().rev() {
        let other = match *field {
            "session_id" => Json::from("ses_002"),
            "expires_at" => Json::from(1_790_000_060_001_u64),
            "nonce" | "device_key" => vectors.section("keys")["device_2"]["public"].clone(),
            "client_id" => Json::from("pcl_2"),
            "athanor" => Json::from("ath_2"),
            "home" => Json::from("https://hub.example"),
            "purpose" => {
                held.as_object_mut().unwrap().remove("session_id");
                held["device_reads"] = Json::from(1);
                Json::from("renew")
            }
            other => panic!("{other}"),
        };
        held[*field] = other;
        changed += 1;
        let challenge = Challenge::read(&value(&held)).unwrap();
        let mismatch = ("challenge_mismatch".to_owned(), Some((*field).to_owned()));
        assert_eq!(proven(proof, Some(&challenge), 0), Err(mismatch));
    }
    assert_eq!(changed, 8);
}

#[test]
fn an_unlock_and_a_lock_are_held_to_their_session() {
    let vectors = vectors("device_unlock");
    let keys = vectors.section("keys");
    assert_eq!(keys.as_object().unwrap().len(), 2);
    for named in keys.as_object().unwrap().values() {
        key(named);
    }
    let proofs = vectors.section("proofs").as_object().unwrap();
    assert_eq!(proofs.len(), 2);
    for (name, json) in proofs {
        is_worked(name, json, keys, "device_1", 1_790_000_000_000);
    }

    let cases = vectors.cases("verify");
    assert_eq!(cases.len(), 32);
    let mut locks = 0;
    for case in cases {
        let held = (!case["held"].is_null()).then(|| {
            let held = Challenge::read(&value(&case["held"])).unwrap();
            assert_eq!(held.to_json(), value(&case["held"]));
            held
        });
        // Where a lock is held no clock is named, and none is asked.
        let clocks = match case.get("now") {
            Some(now) => vec![integer(now)],
            None => {
                locks += 1;
                assert_eq!(held.as_ref().unwrap().purpose(), "lock");
                vec![0, u64::MAX]
            }
        };
        for now in clocks {
            let came = proven(&case["proof"], held.as_ref(), now);
            assert_eq!(came, result(case), "{}", case["name"]);
        }
    }
    assert_eq!(locks, 12);
}
