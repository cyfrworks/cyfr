// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vectors of what one end of a sign-in alone reads, and of the
//! catalog's own form of a device's unlock: every section and every case, or
//! the reason a home reads none.

mod recovery;
mod unlock;

use prima::b64;
use prima::testkit::text;

type Json = serde_json::Value;

fn bytes<const N: usize>(json: &Json) -> [u8; N] {
    b64::decode_url(text(json)).unwrap().try_into().unwrap()
}
