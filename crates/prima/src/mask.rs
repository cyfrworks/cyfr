// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret taken out of what is shown: the forms it is looked for in, and
//! a matcher that masks each of them whole wherever the text was cut.
//!
//! There are two rules for what is looked for, and a caller names which:
//!
//! - `Forms::of_credentials`, for what an upstream or a run answers: each
//!   credential as it is and in every encoding it is likely to come back
//!   in.
//! - `Forms::of_session_values`, for what a program writes, as the backends
//!   wire masks it (`locus_backends.json`): each value and its last word,
//!   as they are.
//!
//! The matcher is the same for both. At each byte it takes the longest form
//! that begins there, so a form that holds another is masked whole, and it
//! lets out no byte that could still begin one: what comes out of a stream
//! is what comes out of the whole text.
//!
//! Masking keeps an accident from being shown. It is no boundary: code that
//! means to pass a secret on encodes it some other way.

use zeroize::{Zeroize as _, Zeroizing};

use crate::b64;
use crate::json::{Hex, write_text};
use crate::secret::Secret;

/// What stands where a form was.
pub const MASK: &str = "[REDACTED]";

/// A credential shorter than this is looked for as it is and in no
/// encoding: its encodings are too short to tell from anything else.
pub const MIN_ENCODED_BYTES: usize = 4;

/// A session's value shorter than this is not looked for at all.
pub const MIN_SESSION_VALUE_BYTES: usize = 8;

const LOWER: &[u8; 16] = b"0123456789abcdef";
const UPPER: &[u8; 16] = b"0123456789ABCDEF";

/// How one writer of percent encoding spells a text: what it leaves as it
/// is beside letters and digits, and whether a space is a `+`.
struct Percent {
    kept: &'static [u8],
    plus: bool,
}

/// RFC 3986's unreserved set, a script's `encodeURIComponent`, and a form
/// as a browser and as the carried masker write one.
const PERCENT: [Percent; 4] = [
    Percent {
        kept: b"-._~",
        plus: false,
    },
    Percent {
        kept: b"-_.!~*'()",
        plus: false,
    },
    Percent {
        kept: b"*-._",
        plus: true,
    },
    Percent {
        kept: b"-._~",
        plus: true,
    },
];

/// The most bytes one byte of a credential takes in any form: `\u0000`.
const LONGEST_ENCODING: usize = 6;

/// A form written byte by byte into one buffer that never moves: a form is
/// as secret as what it spells.
fn written(text: &[u8], mut write: impl FnMut(u8, &mut Vec<u8>)) -> Vec<u8> {
    let mut out = Vec::with_capacity(text.len() * LONGEST_ENCODING);
    text.iter().for_each(|byte| write(*byte, &mut out));
    out
}

fn hex(byte: u8, digits: &[u8; 16]) -> [u8; 2] {
    [
        digits[usize::from(byte >> 4)],
        digits[usize::from(byte & 15)],
    ]
}

/// `credential` between the quotes of a JSON string, as a writer that
/// escapes no more than it must spells it.
fn json_content(credential: &str, hex: Hex) -> Vec<u8> {
    let mut quoted = String::with_capacity(credential.len() * LONGEST_ENCODING + 2);
    write_text(credential, hex, &mut quoted);
    let mut quoted = quoted.into_bytes();
    let content = quoted[1..quoted.len() - 1].to_vec();
    quoted.zeroize();
    content
}

/// Every form of one credential.
fn encodings(credential: &str, forms: &mut Vec<Vec<u8>>) {
    let raw = credential.as_bytes();
    forms.push(raw.to_vec());
    if raw.len() < MIN_ENCODED_BYTES {
        return;
    }
    let padded = Zeroizing::new(b64::encode(raw).into_bytes());
    let unpadded = padded.len() - padded.iter().rev().take_while(|b| **b == b'=').count();
    let url = |byte, out: &mut Vec<u8>| {
        out.push(match byte {
            b'+' => b'-',
            b'/' => b'_',
            byte => byte,
        });
    };
    for text in [&padded[..], &padded[..unpadded]] {
        forms.extend([text.to_vec(), written(text, url)]);
    }
    for digits in [LOWER, UPPER] {
        forms.push(written(raw, |byte, out| out.extend(hex(byte, digits))));
        forms.extend(PERCENT.iter().map(|percent| {
            written(raw, |byte, out| {
                if byte.is_ascii_alphanumeric() || percent.kept.contains(&byte) {
                    out.push(byte);
                } else if byte == b' ' && percent.plus {
                    out.push(b'+');
                } else {
                    out.push(b'%');
                    out.extend(hex(byte, digits));
                }
            })
        }));
    }
    forms.extend([Hex::Lower, Hex::Upper].map(|hex| json_content(credential, hex)));
}

/// What is looked for, the longest first.
pub struct Forms(Secret<Vec<Vec<u8>>>);

impl Forms {
    /// Each credential as it is and, for one of `MIN_ENCODED_BYTES` or
    /// more: in base64 of either alphabet with its padding and without, in
    /// hexadecimal of either case, as the content of a JSON string, and
    /// percent encoded as a URL and as a form.
    pub fn of_credentials(credentials: &[&str]) -> Self {
        let mut forms = Vec::new();
        for credential in credentials {
            encodings(credential, &mut forms);
        }
        Self::settled(forms)
    }

    /// Each value of at least `MIN_SESSION_VALUE_BYTES` and its last word
    /// after a space of as many, so a value given with its scheme
    /// (`Bearer <token>`) is masked bare too.
    pub fn of_session_values(values: &[&str]) -> Self {
        let mut forms = Vec::new();
        for value in values {
            let last = value.rsplit(' ').next().unwrap_or(value);
            forms.extend([*value, last].map(|form| form.as_bytes().to_vec()));
        }
        forms.retain_mut(|form| {
            let is_long = form.len() >= MIN_SESSION_VALUE_BYTES;
            if !is_long {
                form.zeroize();
            }
            is_long
        });
        Self::settled(forms)
    }

    /// The forms in the one order they are tried in, each once and none
    /// empty: an empty form would be found between any two bytes.
    fn settled(mut forms: Vec<Vec<u8>>) -> Self {
        forms.retain(|form| !form.is_empty());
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

    /// `bytes` with every form masked.
    pub fn whole(&self, bytes: &[u8]) -> Vec<u8> {
        let mut stream = self.stream();
        let mut out = stream.push(bytes);
        out.extend(stream.finish());
        out
    }

    /// Masks a text as it comes.
    pub fn stream(&self) -> Stream<'_> {
        Stream {
            forms: self,
            held: Zeroizing::new(Vec::new()),
        }
    }

    /// Whether a header's name holds a form, whatever case either is in. A
    /// name cannot be masked: its header is dropped.
    pub fn is_in_name(&self, name: &str) -> bool {
        self.forms().iter().any(|form| {
            name.as_bytes()
                .windows(form.len())
                .any(|part| part.eq_ignore_ascii_case(form))
        })
    }
}

/// One text, masked piece by piece. What it lets out does not depend on
/// where the pieces were cut: bytes that could still begin a form are held
/// until the next piece, or the end, says what they are.
pub struct Stream<'a> {
    forms: &'a Forms,
    held: Zeroizing<Vec<u8>>,
}

impl Stream<'_> {
    /// The next piece, masked. It may let out nothing.
    pub fn push(&mut self, piece: &[u8]) -> Vec<u8> {
        self.scan(piece, false)
    }

    /// What is held once the text is over: it began a form and is none, so
    /// it is let out as it is.
    pub fn finish(mut self) -> Vec<u8> {
        self.scan(&[], true)
    }

    /// What is held once the text stopped short, as a program's output does
    /// when its process ends: whether a form followed is never known, so
    /// what began one is masked.
    pub fn cut(self) -> Vec<u8> {
        if self.held.is_empty() {
            Vec::new()
        } else {
            MASK.as_bytes().to_vec()
        }
    }

    fn scan(&mut self, piece: &[u8], is_over: bool) -> Vec<u8> {
        let bytes = Zeroizing::new([self.held.as_slice(), piece].concat());
        let forms = self.forms.forms();
        let mut out = Vec::with_capacity(bytes.len());
        let mut at = 0;
        while at < bytes.len() {
            let rest = &bytes[at..];
            let begins = |form: &&Vec<u8>| form.first() == rest.first();
            let could_be = |form: &Vec<u8>| form.len() > rest.len() && form.starts_with(rest);
            if !is_over && forms.iter().filter(begins).any(could_be) {
                break;
            }
            match forms
                .iter()
                .filter(begins)
                .find(|form| rest.starts_with(form))
            {
                Some(form) => {
                    out.extend(MASK.as_bytes());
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
    use crate::json::{self, Value};
    use crate::testkit::{text, vectors};

    const KEY: &str = "sk-a/b+c?d~e*f(g) \"h\"";

    fn masked(forms: &Forms, input: &str) -> String {
        String::from_utf8(forms.whole(input.as_bytes())).unwrap()
    }

    fn texts(value: &serde_json::Value) -> Vec<&str> {
        value.as_array().unwrap().iter().map(text).collect()
    }

    /// Every text of a document masked, a member's name among them.
    fn masked_tree(value: &Value, forms: &Forms) -> Value {
        match value {
            Value::Text(text) => Value::Text(masked(forms, text)),
            Value::List(items) => {
                Value::List(items.iter().map(|item| masked_tree(item, forms)).collect())
            }
            Value::Object(members) => Value::Object(
                members
                    .iter()
                    .map(|(name, value)| (masked(forms, name), masked_tree(value, forms)))
                    .collect(),
            ),
            Value::Null | Value::Bool(_) | Value::Integer(_) | Value::Float(_) => value.clone(),
        }
    }

    fn document(value: &serde_json::Value) -> Value {
        json::read(value.to_string().as_bytes()).unwrap()
    }

    #[test]
    fn locus_backends_masking() {
        let vectors = vectors("locus_backends");
        let case = vectors.section("masking");
        let forms = Forms::of_session_values(&texts(&case["secrets"]));
        assert_eq!(
            masked_tree(&document(&case["input"]), &forms),
            document(&case["output"])
        );
    }

    #[test]
    fn locus_backends_masking_order() {
        for case in vectors("locus_backends").cases("masking_order") {
            let forms = Forms::of_session_values(&texts(&case["secrets"]));
            assert_eq!(
                masked(&forms, text(&case["input"])),
                text(&case["output"]),
                "{}",
                case["name"]
            );
        }
    }

    #[test]
    fn locus_backends_masking_stream() {
        let vectors = vectors("locus_backends");
        let case = vectors.section("masking_stream");
        let forms = Forms::of_session_values(&texts(&case["secrets"]));
        let mut stream = forms.stream();
        let released: Vec<String> = texts(&case["chunks"])
            .into_iter()
            .map(|chunk| String::from_utf8(stream.push(chunk.as_bytes())).unwrap())
            .collect();
        assert_eq!(released, texts(&case["released"]));
        assert_eq!(stream.cut(), text(&case["end"]).as_bytes());
    }

    #[test]
    fn every_form_of_a_credential_is_masked_whole() {
        // Each form as another program wrote it: Node's Buffer, JSON,
        // encodeURIComponent and URLSearchParams, Python's quote and
        // quote_plus, and curl's own encoding.
        for form in [
            KEY,
            "c2stYS9iK2M/ZH5lKmYoZykgImgi",
            "c2stYS9iK2M_ZH5lKmYoZykgImgi",
            "736b2d612f622b633f647e652a6628672920226822",
            "736B2D612F622B633F647E652A6628672920226822",
            "sk-a/b+c?d~e*f(g) \\\"h\\\"",
            "sk-a%2Fb%2Bc%3Fd~e*f(g)%20%22h%22",
            "sk-a%2Fb%2Bc%3Fd%7Ee*f%28g%29+%22h%22",
            "sk-a%2Fb%2Bc%3Fd~e%2Af%28g%29%20%22h%22",
            "sk-a%2Fb%2Bc%3Fd~e%2Af%28g%29+%22h%22",
            "sk-a%2fb%2bc%3fd~e%2af%28g%29%20%22h%22",
        ] {
            let forms = Forms::of_credentials(&[KEY]);
            let shown = masked(&forms, &format!("a {form} b {form}"));
            assert_eq!(shown, "a [REDACTED] b [REDACTED]", "{form}");
        }
        // One whose base64 is padded, with its padding and without.
        let forms = Forms::of_credentials(&["sk-9"]);
        for form in ["c2stOQ==", "c2stOQ"] {
            assert_eq!(masked(&forms, &format!("a {form}.")), "a [REDACTED].");
        }
        let short_of_it = &KEY[..KEY.len() - 1];
        assert_eq!(
            masked(&Forms::of_credentials(&[KEY]), short_of_it),
            short_of_it
        );
    }

    #[test]
    fn a_control_character_is_found_as_json_spells_it() {
        let forms = Forms::of_credentials(&["a\u{1f}b\nc"]);
        for form in ["a\\u001fb\\nc", "a\\u001Fb\\nc"] {
            assert_eq!(masked(&forms, &format!("\"{form}\"")), "\"[REDACTED]\"");
        }
    }

    #[test]
    fn a_short_credential_is_masked_as_it_is_alone() {
        let forms = Forms::of_credentials(&["abc"]);
        assert_eq!(masked(&forms, "abc YWJj 616263"), "[REDACTED] YWJj 616263");
    }

    #[test]
    fn each_of_several_credentials_is_masked_and_one_of_nothing_masks_nothing() {
        let forms = Forms::of_credentials(&["first-key", "", "second-key"]);
        assert_eq!(
            masked(&forms, "first-key, c2Vjb25kLWtleQ== and more"),
            "[REDACTED], [REDACTED] and more"
        );
        assert_eq!(masked(&Forms::of_credentials(&[]), "as it is"), "as it is");
        assert_eq!(
            masked(&Forms::of_credentials(&[""]), "as it is"),
            "as it is"
        );
        assert!(Forms::of_credentials(&[""]).stream().cut().is_empty());
    }

    #[test]
    fn a_session_value_is_masked_bare_and_a_short_one_not_at_all() {
        let forms = Forms::of_session_values(&["Bearer tok_12345", "short1", "Basic x"]);
        assert_eq!(
            masked(&forms, "Bearer tok_12345, tok_12345, short1, Basic x, x"),
            "[REDACTED], [REDACTED], short1, Basic x, x"
        );
    }

    #[test]
    fn a_name_is_looked_through_without_case() {
        let forms = Forms::of_credentials(&["Tok-9xZ"]);
        assert!(forms.is_in_name("x-tok-9xz-seen"));
        assert!(!forms.is_in_name("x-tok-9x"));
        assert!(!Forms::of_credentials(&[]).is_in_name("x-tok"));
    }

    /// Whatever the pieces, the same bytes are let out, and none of them
    /// before it is known not to begin a form.
    #[test]
    fn where_a_text_is_cut_changes_nothing() {
        for credential in [KEY, "aab", "aaaa", "abababac"] {
            let forms = Forms::of_credentials(&[credential]);
            let encoded = b64::encode(credential.as_bytes());
            let body = format!(
                "x{credential}{credential}y aaab abab{credential}= {encoded}={} {}",
                &encoded[..3],
                &credential[..2]
            );
            let whole = forms.whole(body.as_bytes());
            assert!(!String::from_utf8_lossy(&whole).contains(credential));
            for size in 1..=body.len() {
                let mut stream = forms.stream();
                let mut out = Vec::new();
                for piece in body.as_bytes().chunks(size) {
                    out.extend(stream.push(piece));
                }
                out.extend(stream.finish());
                assert_eq!(out, whole, "{credential} in pieces of {size}");
            }
            for cut in 0..=body.len() {
                let (head, tail) = body.as_bytes().split_at(cut);
                let mut stream = forms.stream();
                let mut out = stream.push(head);
                assert!(whole.starts_with(&out), "{credential} cut at {cut}");
                out.extend(stream.push(tail));
                out.extend(stream.finish());
                assert_eq!(out, whole, "{credential} cut at {cut}");
            }
        }
    }

    #[test]
    fn what_began_a_form_is_let_out_at_the_end_and_masked_where_it_stopped_short() {
        let forms = Forms::of_credentials(&["sk-canary-0123456789"]);
        let held = || {
            let mut stream = forms.stream();
            assert_eq!(stream.push(b"and sk-c"), b"and ");
            stream
        };
        assert_eq!(held().finish(), b"sk-c");
        assert_eq!(held().cut(), MASK.as_bytes());
        let mut nothing_held = forms.stream();
        assert_eq!(nothing_held.push(b"and so on"), b"and so on");
        assert!(nothing_held.cut().is_empty());
    }
}
