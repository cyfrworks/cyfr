// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is base64 of one alphabet or is refused, and what the strict
//! readers take is the one spelling of its bytes.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::b64;

fuzz_target!(|bytes: &[u8]| {
    assert_eq!(b64::decode(&b64::encode(bytes)).as_deref(), Some(bytes));
    assert_eq!(
        b64::decode_url(&b64::encode_url(bytes)).as_deref(),
        Some(bytes)
    );
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    if let Some(read) = b64::decode(text) {
        assert_eq!(b64::encode(&read), text);
        // What the strict reader takes, the carried one takes as the same.
        assert_eq!(b64::decode_carried(text), Some(read));
    }
    if let Some(read) = b64::decode_url(text) {
        assert_eq!(b64::encode_url(&read), text);
        assert_eq!(b64::decode_url_carried(text), Some(read));
    }
    // The carried readers ignore bits past the last byte, and no more.
    if let Some(read) = b64::decode_carried(text) {
        assert_eq!(b64::encode(&read).len(), text.len());
    }
    if let Some(read) = b64::decode_url_carried(text) {
        assert_eq!(
            b64::encode_url(&read).len(),
            text.trim_end_matches('=').len()
        );
    }
});
