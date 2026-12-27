// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The carried vectors of what one end of a sign-in alone reads, and of the
//! catalog's own form of a device's unlock: every section and every case, or
//! the reason a home reads none.

mod app_sign_in;
mod recovery;
mod unlock;

use prima::b64;
use prima::identity::grammar::Invalid;
use prima::testkit::text;

type Json = serde_json::Value;

fn bytes<const N: usize>(json: &Json) -> [u8; N] {
    b64::decode_url(text(json)).unwrap().try_into().unwrap()
}

/// The name of a refusal, and the field it names, as a case holds them.
fn said(why: &Invalid) -> (String, Option<String>) {
    let field = match why {
        Invalid::UnknownField(name) => Some(name.clone()),
        Invalid::MissingField(name) => Some((*name).to_owned()),
        Invalid::InvalidField(name) => Some(name.clone().into_owned()),
        Invalid::WrongProtocol | Invalid::TooLarge | Invalid::UnknownKind(_) => None,
    };
    (why.name().to_owned(), field)
}
