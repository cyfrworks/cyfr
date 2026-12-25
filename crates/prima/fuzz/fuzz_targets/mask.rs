// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! However a text is cut, what a stream lets out is what the whole text
//! masks to, and no credential is left in it as it was given.
//!
//! The input is lines: the first is where the text is cut, the last the
//! text, and those between are the credentials.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::mask::{Forms, MASK};

fn contains(text: &[u8], form: &[u8]) -> bool {
    text.windows(form.len()).any(|part| part == form)
}

fuzz_target!(|bytes: &[u8]| {
    let mut lines: Vec<&[u8]> = bytes.split(|byte| *byte == b'\n').collect();
    if lines.len() < 3 {
        return;
    }
    let (cuts, text) = (lines.remove(0), lines.pop().unwrap_or_default());
    let credentials: Vec<&str> = lines
        .iter()
        .filter_map(|line| std::str::from_utf8(line).ok())
        .collect();
    for forms in [
        Forms::of_credentials(&credentials),
        Forms::of_session_values(&credentials),
    ] {
        let whole = forms.whole(text);
        let mut stream = forms.stream();
        let (mut out, mut rest) = (Vec::new(), text);
        for cut in cuts {
            let (piece, after) = rest.split_at(usize::from(*cut).min(rest.len()));
            out.extend(stream.push(piece));
            assert!(whole.starts_with(&out));
            rest = after;
        }
        out.extend(stream.push(rest));
        out.extend(stream.finish());
        assert_eq!(out, whole);
    }
    // A credential that shares no byte with the mask is found in what was
    // masked only if it was let through.
    let whole = Forms::of_credentials(&credentials).whole(text);
    for credential in credentials {
        let apart = !credential.is_empty()
            && !credential
                .bytes()
                .any(|byte| MASK.as_bytes().contains(&byte));
        assert!(!apart || !contains(&whole, credential.as_bytes()));
    }
});
