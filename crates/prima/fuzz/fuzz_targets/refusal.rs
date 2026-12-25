// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any bytes are a refusal as a wire carries one, or are refused, and any
//! text is a name of the catalog or is none.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::{GateRejection, OpName, Refusal, StreamName};

fuzz_target!(|bytes: &[u8]| {
    if let Ok(refusal) = serde_json::from_slice::<Refusal>(bytes) {
        let written = serde_json::to_string(&refusal).expect("a refusal is written");
        assert_eq!(
            serde_json::from_str::<Refusal>(&written).ok(),
            Some(refusal)
        );
    }
    if let Ok(rejection) = serde_json::from_slice::<GateRejection>(bytes) {
        let written = serde_json::to_string(&rejection).expect("a rejection is written");
        let read = serde_json::from_str::<GateRejection>(&written).expect("and read back");
        assert_eq!(read.refusal(), rejection.refusal());
        assert_eq!(read.card(), rejection.card());
    }
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    if let Some(name) = OpName::parse(text) {
        assert_eq!(name.as_str(), text);
    }
    if let Some(name) = StreamName::parse(text) {
        assert_eq!(name.as_str(), text);
    }
});
