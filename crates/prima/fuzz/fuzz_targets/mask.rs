// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! However a text is cut, a stream lets out the same bytes, and so does one
//! that is kept back behind its end. Neither they nor the whole text masked
//! form by form leave a credential as it was given.
//!
//! The input is lines: the first is where the text is cut, the last the
//! text, and those between are the credentials.
#![no_main]

use libfuzzer_sys::fuzz_target;
use prima::mask::{Forms, MASK};

fn contains(text: &[u8], form: &[u8]) -> bool {
    text.windows(form.len()).any(|part| part == form)
}

fn streamed(forms: &Forms, cuts: &[u8], text: &[u8], in_one: Option<&[u8]>) -> Vec<u8> {
    let mut stream = forms.stream();
    let (mut out, mut rest) = (Vec::new(), text);
    for cut in cuts {
        let (piece, after) = rest.split_at(usize::from(*cut).min(rest.len()));
        out.extend(stream.push(piece));
        // What is out stays out.
        assert!(in_one.is_none_or(|in_one| in_one.starts_with(&out)));
        rest = after;
    }
    out.extend(stream.push(rest));
    out.extend(stream.finish());
    out
}

fn lagged(forms: &Forms, cuts: &[u8], text: &[u8]) -> Vec<u8> {
    let mut lagging = forms.lagging();
    let (mut out, mut rest) = (Vec::new(), text);
    for cut in cuts {
        let (piece, after) = rest.split_at(usize::from(*cut).min(rest.len()));
        out.extend(lagging.push(piece));
        rest = after;
    }
    out.extend(lagging.push(rest));
    out.extend(lagging.finish());
    out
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
    for (forms, least) in [
        (Forms::of_credentials(&credentials), 1),
        (
            Forms::of_session_values(&credentials),
            prima::mask::MIN_SESSION_VALUE_BYTES,
        ),
    ] {
        let in_one = streamed(&forms, &[], text, None);
        assert_eq!(streamed(&forms, cuts, text, Some(&in_one)), in_one);
        let kept_back = lagged(&forms, &[], text);
        assert_eq!(lagged(&forms, cuts, text), kept_back);
        // A credential that shares no byte with the mask is found in what
        // was masked only if it was let through, by either rule.
        let whole = forms.whole(text);
        for credential in &credentials {
            let is_apart = !credential
                .bytes()
                .any(|byte| MASK.as_bytes().contains(&byte));
            if is_apart && credential.len() >= least {
                assert!(!contains(&whole, credential.as_bytes()));
                assert!(!contains(&in_one, credential.as_bytes()));
                assert!(!contains(&kept_back, credential.as_bytes()));
            }
        }
    }
});
