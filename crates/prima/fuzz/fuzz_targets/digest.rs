// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is a digest or is refused, and a digest is written as it was
//! read.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::digest::{Digest, decode_hex, encode_hex};

fuzz_target!(|bytes: &[u8]| {
    assert_eq!(
        Digest::parse(&Digest::of(bytes).to_string()),
        Ok(Digest::of(bytes))
    );
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    if let Ok(digest) = Digest::parse(text) {
        assert_eq!(digest.to_string(), text);
    }
    if let Some(read) = decode_hex::<32>(text) {
        assert_eq!(encode_hex(&read), text);
    }
    if let Some(read) = decode_hex::<16>(text) {
        assert_eq!(encode_hex(&read), text);
    }
});
