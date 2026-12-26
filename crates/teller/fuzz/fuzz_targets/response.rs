// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whatever an upstream answers, the home is told none of the credential:
//! not in the head, nor in a header's name, nor in the body, however the
//! answer was cut.
//!
//! The first 16 bytes are the credential, in hexadecimal, the next says how
//! long a piece the upstream writes at once, and the rest is its answer, in
//! which each 0xff is the credential.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|bytes: &[u8]| {
    let Some((credential, rest)) = bytes.split_first_chunk::<16>() else {
        return;
    };
    let Some((piece, answer)) = rest.split_first() else {
        return;
    };
    let credential: String = credential
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let answer: Vec<u8> = answer
        .split(|byte| *byte == 0xff)
        .collect::<Vec<_>>()
        .join(credential.as_bytes());
    let told = teller::testkit::answer(&credential, &answer, usize::from(*piece) + 1);
    let told = told.to_ascii_lowercase();
    assert!(
        !told
            .windows(credential.len())
            .any(|part| part == credential.as_bytes()),
        "the credential was told"
    );
});
