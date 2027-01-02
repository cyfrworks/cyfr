// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vectors of a person's devices and the directory their home
//! names, each read whole: every section and every case, or the reason none
//! is read here.

mod cert;
mod hello;
mod login;
mod proof;
mod unlock;
mod whose;
mod wire;

use ed25519_dalek::SigningKey;

use super::Signer;
use super::proof::{Challenge, Proof, Unproven};
use crate::b64;
use crate::identity::grammar::{Home, Invalid};
use crate::identity::tests::Curves;
use crate::json::{self, Value};
use crate::testkit::text;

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

impl Signer for SigningKey {
    fn sign(&self, message: &[u8]) -> [u8; 64] {
        ed25519_dalek::Signer::sign(self, message).to_bytes()
    }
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
    proof.verify(held, now, &Curves).map_err(|why| {
        let field = match why {
            Unproven::ChallengeMismatch(field) => Some(field.to_owned()),
            Unproven::NoChallenge | Unproven::BadSignature | Unproven::Expired => None,
        };
        (why.name().to_owned(), field)
    })
}
