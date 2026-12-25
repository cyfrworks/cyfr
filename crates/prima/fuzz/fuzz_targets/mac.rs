// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is a header of its envelope or is refused, a header that is
//! read verifies under no key but its own, and one that was signed reads
//! back to what was signed.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::Secret;
use prima::mac::{Envelope, Field, FieldType, is_value, key_from_hex};

const ENVELOPE: Envelope = Envelope {
    label: "cyfr-fuzz/v1",
    kind: "ask",
    fields: &[
        ("ts", FieldType::Integer),
        ("who", FieldType::Text),
        ("seq", FieldType::Integer),
    ],
};

fuzz_target!(|bytes: &[u8]| {
    let key = Secret::new([7; 32]);
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    let _ = key_from_hex(&Secret::new(text.to_owned()));
    if let Ok(header) = ENVELOPE.parse(text) {
        let ts = header
            .integer(0)
            .expect("the envelope's first field is an integer");
        let _ = header.text(1).expect("its second is a text");
        let _ = header.integer(2).expect("its third is an integer");
        assert!(header.text(0).is_err() && header.integer(3).is_err());
        let _ = header.body();
        // Nothing the fuzzer wrote carries this key's MAC.
        assert!(ENVELOPE.verify(&key, &header, ts, ts).is_err());
    }
    // The text as a field of a header this key signs.
    let (who, body) = text.split_once(' ').unwrap_or((text, ""));
    let values = [Field::Integer(1_000), Field::Text(who), Field::Integer(2)];
    match ENVELOPE.sign(&key, &values, body.as_bytes()) {
        Ok(signed) => {
            assert!(is_value(who));
            let header = ENVELOPE.parse(&signed).expect("a signed header is read");
            assert_eq!(header.text(1), Ok(who));
            assert_eq!(ENVELOPE.verify(&key, &header, 1_000, 1_000), Ok(()));
            assert!(
                ENVELOPE
                    .verify(&Secret::new([8; 32]), &header, 1_000, 1_000)
                    .is_err()
            );
        }
        Err(_) => assert!(!is_value(who)),
    }
});
