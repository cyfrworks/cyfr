// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The credential taken out of what an upstream answers, in every form it
//! is likely to come back in: as it is, in base64 of either alphabet with
//! its padding or without, in hexadecimal of either case, and percent
//! encoded. A credential has no character JSON escapes, so inside a JSON
//! string it is as it is.

use prima::{Secret, b64};
use zeroize::{Zeroize as _, Zeroizing};

/// What stands where the credential was.
pub(crate) const MASK: &[u8] = b"[REDACTED]";

/// A credential shorter than this is masked as it is and in no other form:
/// its encodings are too short to tell from anything else.
const MIN_ENCODED_BYTES: usize = 4;

/// The forms to look for, the longest first.
pub(crate) struct Mask(Secret<Vec<Vec<u8>>>);

/// What `write` says of each byte of `text`, in one buffer that never moves:
/// a form is as secret as the credential is.
fn form(text: &str, mut write: impl FnMut(u8, &mut Vec<u8>)) -> Vec<u8> {
    let mut out = Vec::with_capacity(text.len() * LONGEST_ENCODING);
    text.bytes().for_each(|b| write(b, &mut out));
    out
}

/// The characters a percent encoding takes for one byte.
const LONGEST_ENCODING: usize = 3;

const LOWER: &[u8; 16] = b"0123456789abcdef";
const UPPER: &[u8; 16] = b"0123456789ABCDEF";

fn hex(b: u8, digits: &[u8; 16]) -> [u8; 2] {
    [digits[usize::from(b >> 4)], digits[usize::from(b & 15)]]
}

/// What percent encoding leaves as it is beside letters and digits: by RFC
/// 3986, by a script's `encodeURIComponent` and in a form.
const KEPT: [&[u8]; 3] = [b"-._~", b"-_.!~*'()", b"*-._"];

impl Mask {
    pub(crate) fn of(credential: &str) -> Self {
        let mut forms = vec![credential.as_bytes().to_vec()];
        if credential.len() >= MIN_ENCODED_BYTES {
            let padded = Zeroizing::new(b64::encode(credential.as_bytes()));
            let url = |b, out: &mut Vec<u8>| {
                out.push(match b {
                    b'+' => b'-',
                    b'/' => b'_',
                    b => b,
                });
            };
            for text in [padded.as_str(), padded.trim_end_matches('=')] {
                forms.extend([text.as_bytes().to_vec(), form(text, url)]);
            }
            for digits in [LOWER, UPPER] {
                forms.push(form(credential, |b, out| out.extend(hex(b, digits))));
                forms.extend(KEPT.map(|kept| {
                    form(credential, |b, out| {
                        if b.is_ascii_alphanumeric() || kept.contains(&b) {
                            out.push(b);
                        } else {
                            out.push(b'%');
                            out.extend(hex(b, digits));
                        }
                    })
                }));
            }
        }
        forms.sort_unstable_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
        forms.dedup_by(|later, kept| {
            let is_same = later == kept;
            if is_same {
                later.zeroize();
            }
            is_same
        });
        Self(Secret::new(forms))
    }

    fn forms(&self) -> &[Vec<u8>] {
        self.0.expose_secret()
    }

    /// `bytes` with the credential masked.
    pub(crate) fn whole(&self, bytes: &[u8]) -> Vec<u8> {
        let mut stream = Stream::new(self);
        let mut out = stream.push(bytes);
        out.extend(stream.end());
        out
    }

    /// Whether a header's name holds the credential. A name comes in
    /// lowercase, whatever case it was sent in.
    pub(crate) fn is_in_name(&self, name: &str) -> bool {
        self.forms().iter().any(|form| {
            name.as_bytes()
                .windows(form.len())
                .any(|part| part.eq_ignore_ascii_case(form))
        })
    }
}

/// Masks a body as it comes. What is let out does not depend on where the
/// body was cut into pieces: what could still become the credential is held
/// until the next piece, or the end, says what it is.
pub(crate) struct Stream<'a> {
    mask: &'a Mask,
    held: Zeroizing<Vec<u8>>,
}

impl<'a> Stream<'a> {
    pub(crate) fn new(mask: &'a Mask) -> Self {
        Self {
            mask,
            held: Zeroizing::new(Vec::new()),
        }
    }

    pub(crate) fn push(&mut self, piece: &[u8]) -> Vec<u8> {
        self.scan(piece, false)
    }

    pub(crate) fn end(mut self) -> Vec<u8> {
        self.scan(&[], true)
    }

    fn scan(&mut self, piece: &[u8], last: bool) -> Vec<u8> {
        let bytes = Zeroizing::new([self.held.as_slice(), piece].concat());
        let forms = self.mask.forms();
        let mut out = Vec::with_capacity(bytes.len());
        let mut at = 0;
        while at < bytes.len() {
            let rest = &bytes[at..];
            let begins = |form: &&Vec<u8>| form.first() == rest.first();
            let could_be = |form: &Vec<u8>| form.len() > rest.len() && form.starts_with(rest);
            if !last && forms.iter().filter(begins).any(could_be) {
                break;
            }
            match forms
                .iter()
                .filter(begins)
                .find(|form| rest.starts_with(form))
            {
                Some(form) => {
                    out.extend(MASK);
                    at += form.len();
                }
                None => {
                    out.push(rest[0]);
                    at += 1;
                }
            }
        }
        self.held = Zeroizing::new(bytes[at..].to_vec());
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: &str = "sk-a/b+c?d~e*f(g)";

    fn text(mask: &Mask, input: &str) -> String {
        String::from_utf8(mask.whole(input.as_bytes())).unwrap()
    }

    #[test]
    fn every_form_is_masked_whole() {
        // Each form as another program wrote it (Node's Buffer,
        // encodeURIComponent and URLSearchParams, and curl's %-encoding).
        for form in [
            KEY,
            "c2stYS9iK2M/ZH5lKmYoZyk=",
            "c2stYS9iK2M/ZH5lKmYoZyk",
            "c2stYS9iK2M_ZH5lKmYoZyk=",
            "c2stYS9iK2M_ZH5lKmYoZyk",
            "736b2d612f622b633f647e652a66286729",
            "736B2D612F622B633F647E652A66286729",
            "sk-a%2Fb%2Bc%3Fd~e*f(g)",
            "sk-a%2Fb%2Bc%3Fd%7Ee*f%28g%29",
            "sk-a%2fb%2bc%3fd~e%2af%28g%29",
        ] {
            let masked = text(&Mask::of(KEY), &format!("a {form} b {form}"));
            assert_eq!(masked, "a [REDACTED] b [REDACTED]", "{form}");
        }
        assert_eq!(text(&Mask::of(KEY), "sk-a/b+c?d~e*f(g"), "sk-a/b+c?d~e*f(g");
    }

    #[test]
    fn a_short_credential_is_masked_as_it_is_alone() {
        let mask = Mask::of("abc");
        assert_eq!(text(&mask, "abc YWJj 616263"), "[REDACTED] YWJj 616263");
    }

    #[test]
    fn a_name_is_looked_through_without_case() {
        let mask = Mask::of("Tok-9xZ");
        assert!(mask.is_in_name("x-tok-9xz-seen"));
        assert!(!mask.is_in_name("x-tok-9x"));
    }

    /// Whatever the pieces, the same bytes are let out, and none of them
    /// before it is known not to begin the credential.
    #[test]
    fn where_a_body_is_cut_changes_nothing() {
        for credential in [KEY, "aab", "aaaa", "abababac"] {
            let mask = Mask::of(credential);
            let encoded = b64::encode(credential.as_bytes());
            let body = format!(
                "x{credential}{credential}y aaab abab{credential}= {encoded}={} {}",
                &encoded[..3],
                &credential[..2]
            );
            let whole = mask.whole(body.as_bytes());
            assert!(!String::from_utf8_lossy(&whole).contains(credential));
            for size in 1..=body.len() {
                let mut stream = Stream::new(&mask);
                let mut out = Vec::new();
                for piece in body.as_bytes().chunks(size) {
                    out.extend(stream.push(piece));
                }
                out.extend(stream.end());
                assert_eq!(out, whole, "{credential} in pieces of {size}");
            }
            for cut in 0..=body.len() {
                let (head, tail) = body.as_bytes().split_at(cut);
                let mut stream = Stream::new(&mask);
                let mut out = stream.push(head);
                assert!(whole.starts_with(&out), "{credential} cut at {cut}");
                out.extend(stream.push(tail));
                out.extend(stream.end());
                assert_eq!(out, whole, "{credential} cut at {cut}");
            }
        }
    }

    #[test]
    fn what_could_begin_the_credential_waits_for_the_next_piece() {
        let mask = Mask::of("sk-canary-0123456789");
        let mut stream = Stream::new(&mask);
        assert_eq!(stream.push(b"token: sk-ca"), b"token: ");
        assert_eq!(stream.push(b"nary-01234"), b"");
        assert_eq!(stream.push(b"56789 done\r\n"), b"[REDACTED] done\r\n");
        assert_eq!(stream.push(b"and sk-c"), b"and ");
        assert_eq!(stream.end(), b"sk-c");
    }
}
