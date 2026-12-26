// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whatever a platform sends over a socket, what comes through is the
//! beginning of it, and none of the token's forms is whole in it.
//!
//! The first 16 bytes are the token, in hexadecimal, the next says how long
//! a piece is read at once, and the rest is what the platform sends, in
//! which each 0xff is the token.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|bytes: &[u8]| {
    let Some((token, rest)) = bytes.split_first_chunk::<16>() else {
        return;
    };
    let Some((piece, wire)) = rest.split_first() else {
        return;
    };
    let token: String = token.iter().map(|byte| format!("{byte:02x}")).collect();
    let wire: Vec<u8> = wire
        .split(|byte| *byte == 0xff)
        .collect::<Vec<_>>()
        .join(token.as_bytes());
    let passed = teller::testkit::passed(&token, &wire, usize::from(*piece) + 1);
    assert!(wire.starts_with(&passed), "a byte was changed");
});
