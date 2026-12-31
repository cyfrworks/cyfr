// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any bytes are a destination or are refused, and one that is read is
//! within itself and is written to what reads as itself.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::dest::{Destination, HostPattern, PathPrefix};

fuzz_target!(|bytes: &[u8]| {
    if let Ok(destination) = serde_json::from_slice::<Destination>(bytes) {
        assert!(destination.is_within(&destination));
        let written = serde_json::to_string(&destination).expect("a destination is written");
        assert_eq!(
            serde_json::from_str::<Destination>(&written).ok(),
            Some(destination)
        );
    }
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    if let Ok(host) = HostPattern::parse(text) {
        assert_eq!(host.to_string(), text);
    }
    if let Ok(path) = PathPrefix::parse(text) {
        assert_eq!(PathPrefix::parse(&path.to_string()), Ok(path));
    }
});
