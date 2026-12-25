// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Any text is an id of one kind at most, and an id is written as it was
//! read.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::{
    Activation, AthanorId, CardId, EntryId, FrameId, HomeId, MessageId, OfferId, PersonId,
    RestoreId, RunId, ScopeId, SessionId, ShareId, SharedThreadId, StandingId, ThreadId, ThreadRef,
    TurnId,
};

macro_rules! kinds_of {
    ($text:expr, $($id:ty),+ $(,)?) => {{
        let mut kinds = 0;
        $(
            if let Ok(id) = <$id>::parse($text) {
                assert_eq!(id.to_string(), $text);
                kinds += 1;
            }
        )+
        kinds
    }};
}

fuzz_target!(|bytes: &[u8]| {
    let Ok(text) = std::str::from_utf8(bytes) else {
        return;
    };
    let kinds = kinds_of!(
        text,
        PersonId,
        AthanorId,
        SharedThreadId,
        ThreadId,
        MessageId,
        RunId,
        TurnId,
        EntryId,
        CardId,
        StandingId,
        FrameId,
        SessionId,
        Activation,
        RestoreId,
        OfferId,
        ShareId,
        HomeId,
    );
    assert!(kinds <= 1);
    if let Ok(scope) = ScopeId::parse(text) {
        assert_eq!(scope.to_string(), text);
    }
    if let Ok(thread) = ThreadRef::parse(text) {
        assert_eq!(thread.to_string(), text);
    }
});
