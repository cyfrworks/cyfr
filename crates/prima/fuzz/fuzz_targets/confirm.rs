// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any document is a confirmation's record or its preview, or is refused.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::confirm::{Preview, Record, Reference};
use prima::json;

fuzz_target!(|bytes: &[u8]| {
    if let Ok(text) = std::str::from_utf8(bytes) {
        let _ = Reference::parse(text);
        let _ = Reference::of(text);
    }
    let Ok(document) = json::read(bytes) else {
        return;
    };
    let _ = Record::read(&document);
    let _ = Preview::read(&document);
});
