// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-device-hello/v1`: what a device signs that says hello.
//!
//! A home asks it to sign in there (`identity::sign_in::Request`), as it asks a
//! person in a browser. A device signs that request with how it came
//! (`Came`), so that its answer is good on the connection it was given on and on
//! no other. It signs none whose audience is another address than the one it
//! went to.
//!
//! That proves which key is at the other end, and nothing of whose it is: a
//! passkey says that (`sign_in::Purpose::LetIn`).

use crate::identity::Verifier;
use crate::identity::sign_in::{DeviceAnswer, Request, Unanswered};
use crate::json::{Members, Value};

use super::came::Came;
use super::fields::{text, written};

/// The protocol a device signs for.
pub const PROTOCOL: &str = "cyfr-device-hello/v1";

/// The bytes a device's key signs that is asked for `request` and came as it
/// says: their canonical form.
pub fn signing_bytes(request: &Request, came: &Came) -> String {
    let mut members = Members::from([
        ("protocol".to_owned(), PROTOCOL.into()),
        ("request".to_owned(), text(request.digest())),
    ]);
    came.write(&mut members);
    written(&Value::Object(members))
}

/// Whether the device whose hello said `key` signed `request`, which this home
/// minted for the connection and holds, and came as the home sees it.
pub fn verify(
    answer: &DeviceAnswer,
    (request, came): (&Request, &Came),
    key: &[u8; 32],
    now: u64,
    verifier: &dyn Verifier,
) -> Result<(), Unanswered> {
    let signed = signing_bytes(request, came);
    let home = &request.audience;
    answer.verify_over(signed.as_bytes(), request, (key, home), now, verifier)
}
