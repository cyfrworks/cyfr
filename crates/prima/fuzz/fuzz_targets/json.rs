// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any bytes are a document or are refused, and a document is written
//! back to bytes that read as itself.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::{jcs, json};

fuzz_target!(|bytes: &[u8]| {
    let _ = json::read_carried(bytes, json::MAX_VALUES);
    let Ok(value) = json::read(bytes) else {
        return;
    };
    let written = json::write(&value);
    assert_eq!(json::read(written.as_bytes()).as_ref(), Ok(&value));
    if let Ok(canonical) = jcs::canonical(&value) {
        let read = json::read(canonical.as_bytes()).expect("canonical bytes are a document");
        assert_eq!(jcs::canonical(&read), Ok(canonical));
    }
});
