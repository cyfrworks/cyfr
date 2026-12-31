// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whatever a platform sends over a socket, what comes through is the
//! beginning of it, and the token is whole in nothing that it says, however
//! it was cut into frames and reads.
//!
//! The first 16 bytes are the token, in hexadecimal, the next says how long
//! a piece is read at once, and the rest is what the platform sends, in
//! which each 0xff is the token and each 0xfe the token in hexadecimal.
#![no_main]

use libfuzzer_sys::fuzz_target;

/// What the messages and the control frames in `wire` say, each on its own,
/// the last as far as it goes. Read here by nothing the teller reads with.
fn said(mut wire: &[u8]) -> Vec<Vec<u8>> {
    let mut said = Vec::new();
    let mut message = Vec::new();
    while let [first, second, rest @ ..] = wire {
        let bytes = match second {
            126 => 2,
            127 => 8,
            _ => 0,
        };
        let Some((length, rest)) = rest.split_at_checked(bytes) else {
            break;
        };
        let length = if bytes == 0 {
            u64::from(*second)
        } else {
            length
                .iter()
                .fold(0, |sum, byte| sum << 8 | u64::from(*byte))
        };
        let length = usize::try_from(length).unwrap_or(usize::MAX);
        let (payload, rest) = rest.split_at(length.min(rest.len()));
        if first & 0x08 != 0 {
            said.push(payload.to_vec());
        } else {
            message.extend(payload);
            if first & 0x80 != 0 {
                said.push(std::mem::take(&mut message));
            }
        }
        wire = rest;
    }
    said.push(message);
    said
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fuzz_target!(|bytes: &[u8]| {
    let Some((token, rest)) = bytes.split_first_chunk::<16>() else {
        return;
    };
    let Some((piece, wire)) = rest.split_first() else {
        return;
    };
    let token = hex(token);
    let encoded = hex(token.as_bytes());
    let mut sent = Vec::new();
    for byte in wire {
        match byte {
            0xff => sent.extend(token.as_bytes()),
            0xfe => sent.extend(encoded.as_bytes()),
            byte => sent.push(*byte),
        }
    }
    let passed = teller::testkit::passed(&token, &sent, usize::from(*piece) + 1);
    assert!(sent.starts_with(&passed), "a byte was changed");
    for text in said(&passed) {
        for form in [&token, &encoded] {
            let is_there = |part: &[u8]| part == form.as_bytes();
            assert!(
                !text.windows(form.len()).any(is_there),
                "the token came through"
            );
        }
    }
});
