// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is what a model reagent answered, or is refused, and any
//! document is a message or a description's options, or is none.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::{json, model};

fuzz_target!(|bytes: &[u8]| {
    if let Ok(text) = std::str::from_utf8(bytes) {
        let _ = model::read_chat(text);
        let _ = model::read_description(text);
        let _ = model::read_models(text);
    }
    let Ok(document) = json::read(bytes) else {
        return;
    };
    let _ = model::message(&document);
    let _ = model::declared(&document);
});
