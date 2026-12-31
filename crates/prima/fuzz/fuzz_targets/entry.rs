// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is an entry's name or is refused, a name is written as it was
//! read, and two versions are in one order whichever is asked first.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::EntryRef;
use prima::entry::compare_versions;

fuzz_target!(|bytes: &[u8]| {
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    if let Ok(entry) = EntryRef::parse(text) {
        assert_eq!(entry.to_string(), text);
    }
    let (a, b) = text.split_once('\n').unwrap_or((text, "1.0.0"));
    assert_eq!(compare_versions(a, b), compare_versions(b, a).reverse());
});
