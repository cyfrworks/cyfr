// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `device_cert.json`'s certificates.

use crate::digest::Digest;
use crate::identity::Key;
use crate::json::Value;
use crate::testkit::{integer, text, vectors};

use super::{Curve, bytes, home, key, refusal, result, said, value};
use crate::device::Signer as _;
use crate::device::cert::{Certificate, Held, PROTOCOL, Terms};

/// The sections `proof.rs` reads.
pub(super) const OF_PROOFS: [&str; 7] = [
    "challenge_refusals",
    "challenges",
    "lifetime_ms",
    "proof_cases",
    "proof_protocol",
    "proofs",
    "purposes",
];
/// The sections read here. `keys` and `issued_at` are read there too.
pub(super) const OF_CERTIFICATES: [&str; 6] = [
    "certificate_protocol",
    "certificates",
    "issued_at",
    "keys",
    "refusals",
    "verify",
];

#[test]
fn a_certificate_is_the_one_its_home_signed() {
    let vectors = vectors("device_cert");
    vectors.assert_sections(&[&OF_CERTIFICATES[..], &OF_PROOFS].concat(), &[]);
    assert_eq!(vectors.section("certificate_protocol"), PROTOCOL);
    let keys = vectors.section("keys");
    assert_eq!(keys.as_object().unwrap().len(), 5);
    for named in keys.as_object().unwrap().values() {
        key(named);
    }

    let certificates = vectors.section("certificates").as_object().unwrap();
    assert_eq!(certificates.len(), 4);
    let mut signed = 0;
    for (name, case) in certificates {
        let json = value(&case["certificate"]);
        let read = Certificate::read(&json).unwrap();
        assert_eq!(read.to_json(), json, "{name}");
        let public = bytes(&keys["device_1"]["public"]);
        assert_eq!(read.terms().kid, Key::Device { public }.kid(), "{name}");
        assert_eq!(
            read.terms().not_before,
            integer(vectors.section("issued_at"))
        );
        // Of one that was altered no signer is named.
        let Some(signer) = case["signer"].as_str() else {
            continue;
        };
        signed += 1;
        let issued = read.terms().clone().issue(&key(&keys[signer])).unwrap();
        assert_eq!(issued.to_json(), json, "{name}");
    }
    assert_eq!(signed, 2);
}

#[test]
fn a_certificate_is_held_to_its_home_head_and_time() {
    let vectors = vectors("device_cert");
    let cases = vectors.cases("verify");
    assert_eq!(cases.len(), 13);
    for case in cases {
        let named = &vectors.section("certificates")[text(&case["certificate"])];
        let certificate = Certificate::read(&value(&named["certificate"])).unwrap();
        let key = bytes(&vectors.section("keys")[text(&case["key"])]["public"]);
        let opts = &case["opts"];
        assert_eq!(opts.as_object().unwrap().len(), 4);
        let held = Held {
            home: &home(&opts["home"]),
            head: Digest::parse(text(&opts["head"])).unwrap(),
            now: integer(&opts["now"]),
            tolerance_ms: integer(&opts["skew"]),
        };
        let checked = certificate
            .verify(&key, &held, &Curve)
            .map(|terms| assert_eq!(terms, certificate.terms()))
            .map_err(|why| (why.name().to_owned(), None));
        assert_eq!(checked, result(case), "{}", case["name"]);
    }
}

#[test]
fn a_malformed_certificate_is_refused_though_it_is_signed() {
    let vectors = vectors("device_cert");
    let cases = vectors.cases("refusals");
    assert_eq!(cases.len(), 13);
    let installation = key(&vectors.section("keys")["installation"]);
    let mut signed = 0;
    for case in cases {
        let json = value(&case["certificate"]);
        let why = Certificate::read(&json).unwrap_err();
        assert_eq!(said(&why), refusal(case), "{}", case["name"]);
        // It is its shape that is refused: the home's own key signed it.
        let mut members = json.as_object().unwrap().clone();
        let Some(sig) = members.remove("sig") else {
            continue;
        };
        let message = crate::jcs::canonical(&Value::Object(members)).unwrap();
        let signature = installation.sign(message.as_bytes());
        if sig.as_text() == Some(&crate::b64::encode_url(&signature)) {
            signed += 1;
        }
    }
    // All but the one with no signature and the one with half of one.
    assert_eq!(signed, 11);
}

#[test]
fn no_certificate_is_issued_that_none_reads() {
    let vectors = vectors("device_cert");
    let issued = &vectors.section("certificates")["issued"]["certificate"];
    let terms = Certificate::read(&value(issued)).unwrap().terms().clone();
    let installation = key(&vectors.section("keys")["installation"]);
    let most = crate::json::MAX_SAFE_INTEGER;
    let issue = |not_before, expires_at| {
        let terms = Terms {
            not_before,
            expires_at,
            ..terms.clone()
        };
        let issued = terms.issue(&installation).map_err(|why| said(&why).1)?;
        assert_eq!(Certificate::read(&issued.to_json()), Ok(issued));
        Ok(())
    };
    let refused = |field: &str| Err(Some(field.to_owned()));
    assert_eq!(issue(0, 1), Ok(()));
    assert_eq!(issue(most - 1, most), Ok(()));
    assert_eq!(issue(1, 1), refused("expires_at"));
    assert_eq!(issue(1, most + 1), refused("expires_at"));
    assert_eq!(issue(u64::MAX, u64::MAX), refused("not_before"));
}
