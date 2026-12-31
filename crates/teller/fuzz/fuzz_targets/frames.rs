// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any bytes on a connection are a home's frames in their order, or end it.
//! The first byte says how long a piece is written at once.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|bytes: &[u8]| {
    if let Some((piece, bytes)) = bytes.split_first() {
        teller::testkit::read_frames(bytes, usize::from(*piece) + 1);
    }
});
