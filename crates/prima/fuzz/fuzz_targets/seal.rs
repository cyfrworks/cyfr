// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is opened or is refused, and nothing opens but what was sealed
//! for the same key, label and fields.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::Secret;
use prima::mac::Field;
use prima::seal::{IV_BYTES, open, seal, sealed_len};

fuzz_target!(|bytes: &[u8]| {
    let key = Secret::new([7; 32]);
    let fields = [Field::Text("attempt"), Field::Integer(1)];
    if let Ok(text) = std::str::from_utf8(bytes) {
        // Nothing the fuzzer wrote carries this key's tag.
        assert!(open(&key, "cyfr-fuzz/v1", &fields, text).is_err());
    }
    let sealed =
        seal(&key, "cyfr-fuzz/v1", &fields, bytes, &[9; IV_BYTES]).expect("the fields are values");
    assert_eq!(sealed.len(), sealed_len(bytes.len()));
    let opened = open(&key, "cyfr-fuzz/v1", &fields, &sealed).expect("what was sealed opens");
    assert_eq!(opened.as_slice(), bytes);
    assert!(open(&key, "cyfr-fuzz/v2", &fields, &sealed).is_err());
    assert!(open(&Secret::new([8; 32]), "cyfr-fuzz/v1", &fields, &sealed).is_err());
});
