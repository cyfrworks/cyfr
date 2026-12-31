// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any bytes are frames of the teller's wire or are refused: a frame that
//! is read is written back to its bytes, and no order of frames takes an
//! exchange anywhere but to a refusal or its end.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::placement::Placement;
use prima::teller::{End, Exchange, FRAME_HEAD_BYTES, Frame, FrameKind, Template};

fuzz_target!(|bytes: &[u8]| {
    if let Ok(text) = std::str::from_utf8(bytes) {
        let _ = Template::parse(text);
        if let Ok(placement) = Placement::parse(text) {
            assert_eq!(placement.as_str(), text);
        }
    }
    let (mut home, mut teller) = (Exchange::new(), Exchange::new());
    let mut rest = bytes;
    // A byte says which end sends the frame after it.
    while let Some((from, after)) = rest.split_first() {
        let Some((head, after)) = after.split_first_chunk::<FRAME_HEAD_BYTES>() else {
            return;
        };
        let Ok((kind, length)) = FrameKind::read(*head) else {
            return;
        };
        let Some((payload, after)) = after.split_at_checked(length) else {
            return;
        };
        let Ok(frame) = Frame::read(kind, payload.to_vec()) else {
            return;
        };
        let written = frame.write().expect("a frame that was read is written");
        assert_eq!(written, [head.as_slice(), payload].concat());
        let from = if from & 1 == 0 {
            End::Home
        } else {
            End::Teller
        };
        // Both ends keep the same account of it.
        assert_eq!(home.pass(from, &frame), teller.pass(from, &frame));
        assert_eq!(home.done(), teller.done());
        assert_eq!(home.room(from), teller.room(from));
        rest = after;
    }
});
