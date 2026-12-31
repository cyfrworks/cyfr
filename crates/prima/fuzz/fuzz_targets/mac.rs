// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is a header of its envelope or is refused. A header verifies
//! under the key that signed it and under no other, and one that was
//! signed reads back to what was signed.
//!
//! The input's first 32 bytes are the key and the rest is the text, so a
//! header a writer signed is replayed beside its key.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::Secret;
use prima::mac::{Envelope, Field, FieldType, Unverified, WINDOW_MS, is_value, key_from_hex};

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
    let Some((key, rest)) = bytes.split_first_chunk::<32>() else {
        return;
    };
    let (key, another) = (Secret::new(*key), Secret::new(key.map(|byte| !byte)));
    let Ok(text) = std::str::from_utf8(rest) else {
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
        // One the key signed verifies at its own time, and neither under
        // another key nor past its window.
        if ENVELOPE.verify(&key, &header, ts, ts).is_ok() {
            assert_eq!(
                ENVELOPE.verify(&another, &header, ts, ts),
                Err(Unverified::BadMac)
            );
            if let Some(late) = ts.checked_add(WINDOW_MS + 1) {
                assert_eq!(
                    ENVELOPE.verify(&key, &header, ts, late),
                    Err(Unverified::OutsideWindow)
                );
            }
        }
    }
    // The text as a field of a header the key signs.
    let (who, body) = text.split_once(' ').unwrap_or((text, ""));
    let values = [Field::Integer(1_000), Field::Text(who), Field::Integer(2)];
    match ENVELOPE.sign(&key, &values, body.as_bytes()) {
        Ok(signed) => {
            assert!(is_value(who));
            let header = ENVELOPE.parse(&signed).expect("a signed header is read");
            assert_eq!(header.text(1), Ok(who));
            assert_eq!(ENVELOPE.verify(&key, &header, 1_000, 1_000), Ok(()));
            assert_eq!(
                ENVELOPE.verify(&another, &header, 1_000, 1_000),
                Err(Unverified::BadMac)
            );
            // With the last digit of its MAC changed it is refused.
            let mut forged = signed;
            let digit = if forged.pop() == Some('0') { '1' } else { '0' };
            forged.push(digit);
            let header = ENVELOPE
                .parse(&forged)
                .expect("the same header but for a digit");
            assert_eq!(
                ENVELOPE.verify(&key, &header, 1_000, 1_000),
                Err(Unverified::BadMac)
            );
        }
        Err(_) => assert!(!is_value(who)),
    }
});
