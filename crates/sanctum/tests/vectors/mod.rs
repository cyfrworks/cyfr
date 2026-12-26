// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The carried vectors of a person's devices and of signing in, each read
//! whole: every section and every case, or the reason a home reads none.

mod app_sign_in;
mod cert;
mod login;
mod proof;
mod recovery;
mod unlock;
mod wire;

use ed25519_dalek::SigningKey;
use prima::b64;
use prima::identity::grammar::{Home, Invalid};
use prima::json::{self, Value};
use prima::testkit::text;

use super::proof::{Challenge, Proof, Unproven};

type Json = serde_json::Value;

fn value(json: &Json) -> Value {
    json::read(json.to_string().as_bytes()).unwrap()
}

fn home(json: &Json) -> Home {
    Home::parse(text(json)).unwrap()
}

fn bytes<const N: usize>(json: &Json) -> [u8; N] {
    b64::decode_url(text(json)).unwrap().try_into().unwrap()
}

/// The key a vector names, whose seed makes its public half.
fn key(json: &Json) -> SigningKey {
    let key = SigningKey::from_bytes(&bytes(&json["seed"]));
    assert_eq!(key.verifying_key().to_bytes(), bytes(&json["public"]));
    key
}

/// The name of a refusal, and the field it names, as a case holds them.
type Said = (String, Option<String>);

fn said(why: &Invalid) -> Said {
    let field = match why {
        Invalid::UnknownField(name) => Some(name.clone()),
        Invalid::MissingField(name) => Some((*name).to_owned()),
        Invalid::InvalidField(name) => Some(name.clone().into_owned()),
        Invalid::WrongProtocol | Invalid::TooLarge | Invalid::UnknownKind(_) => None,
    };
    (why.name().to_owned(), field)
}

/// What a case is refused with.
fn refusal(case: &Json) -> Said {
    let field = case.get("field").map(|field| text(field).to_owned());
    (text(&case["error"]).to_owned(), field)
}

/// What a case comes to: its `result` is `ok`, or it is refused.
fn result(case: &Json) -> Result<(), Said> {
    match case.get("result") {
        Some(result) => {
            assert_eq!(result, "ok");
            assert!(case.get("error").is_none());
            Ok(())
        }
        None => Err(refusal(case)),
    }
}

/// What `proof` comes to where `held` is kept.
fn proven(proof: &Json, held: Option<&Challenge>, now: u64) -> Result<(), Said> {
    let proof = Proof::read(&value(proof)).map_err(|why| said(&why))?;
    proof.verify(held, now).map_err(|why| {
        let field = match why {
            Unproven::ChallengeMismatch(field) => Some(field.to_owned()),
            Unproven::NoChallenge | Unproven::BadSignature | Unproven::Expired => None,
        };
        (why.name().to_owned(), field)
    })
}
