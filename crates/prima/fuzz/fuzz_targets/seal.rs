// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is opened or is refused. What opens was sealed for the same
//! key, label and fields, and seals again to what opens the same.
//!
//! The input's first 32 bytes are the key, its next 12 a nonce, and the
//! rest is read both as a sealed text and as a plaintext: a text a writer
//! sealed is replayed beside its key.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::mac::Field;
use prima::seal::{IV_BYTES, open, seal, sealed_len};
use prima::{Secret, b64};

const LABEL: &str = "cyfr-fuzz/v1";

fuzz_target!(|bytes: &[u8]| {
    let Some((key, rest)) = bytes.split_first_chunk::<32>() else {
        return;
    };
    let Some((iv, rest)) = rest.split_first_chunk::<IV_BYTES>() else {
        return;
    };
    let (key, another) = (Secret::new(*key), Secret::new(key.map(|byte| !byte)));
    let fields = [Field::Text("attempt"), Field::Integer(1)];

    if let Ok(text) = std::str::from_utf8(rest) {
        if let Ok(opened) = open(&key, LABEL, &fields, text) {
            assert!(open(&another, LABEL, &fields, text).is_err());
            assert!(open(&key, "cyfr-fuzz/v2", &fields, text).is_err());
            // Sealed again under the nonce it came with, it is the same
            // bytes.
            let carried = b64::decode_url_carried(text).expect("what opens is base64");
            let its_iv = carried
                .first_chunk::<IV_BYTES>()
                .expect("and begins with its nonce");
            let again = seal(&key, LABEL, &fields, &opened, its_iv).expect("the fields are values");
            assert_eq!(b64::decode_url(&again), Some(carried));
        }
    }

    let sealed = seal(&key, LABEL, &fields, rest, iv).expect("the fields are values");
    assert_eq!(sealed.len(), sealed_len(rest.len()));
    let opened = open(&key, LABEL, &fields, &sealed).expect("what was sealed opens");
    assert_eq!(opened.as_slice(), rest);
    assert!(open(&key, "cyfr-fuzz/v2", &fields, &sealed).is_err());
    assert!(open(&another, LABEL, &fields, &sealed).is_err());
    // With one bit of its tag changed it is refused.
    let mut forged = b64::decode_url(&sealed).expect("a sealed text is base64");
    forged[IV_BYTES] ^= 1;
    assert!(open(&key, LABEL, &fields, &b64::encode_url(&forged)).is_err());
});
