// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret taken out of what is shown: the forms it is looked for in, and
//! the three ways a text is searched for them.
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
//! How a text is searched depends on whether all of it is there, and on
//! whether whoever reads what comes out was given what is looked for:
//!
//! - `Forms::whole` has the whole text. It takes the forms one at a time,
//!   the longest first by its bytes and those of one length in the order
//!   they were given, and masks a form everywhere it is found before it
//!   looks for the next. This is the carried maskers' rule for a text
//!   (`locusbackends.Mask`), to the byte.
//! - `Forms::stream` has the text piece by piece and goes through it once.
//!   It masks every byte that a form covers, with one mask for forms that
//!   overlap and one for each of two that only touch. It lets out no byte
//!   that a form could still cover, so what it lets out does not depend on
//!   where the pieces were cut. This is the carried maskers' rule for an
//!   output that is still being written (`locusbackends.Masker`). How much
//!   it lets out of a piece says whether the text ends in the beginning of a
//!   form. So it is for a text whose writer has the forms: a writer that has
//!   none reads one out of it, a byte at a time.
//! - `Forms::lagging` has the text piece by piece too, and masks every byte
//!   that a form covers. Forms that overlap or touch are one mask. It lets
//!   out each byte only once a set number came behind it, whatever they
//!   are, and the rest at the end. That number is set by how long the
//!   longest form is: the credential's own length, times up to six by which
//!   of its characters an encoding spells longer. Where no form holds a
//!   line feed, none runs over a line's end, and a line is let out as it
//!   ends. So how much comes out of a piece tells whoever chose the text
//!   which power of two the longest form is within and whether a form holds
//!   a line feed, and nothing of what a form begins with. It is for what
//!   somebody says who was not given the forms: what an upstream answers to
//!   a request a credential was attached to, what a platform says on a
//!   socket a token was sent on, and what a tool server answers in a
//!   session it named.
//!
//! By each a form that is in the text is not in what comes out, and a form
//! that holds another is masked whole. They part where two forms overlap
//! without one holding the other. Of `cdefgh1234` and `abcdefgh12`, given in
//! that order, `abcdefgh1234` holds both: `whole` masks the one given first
//! and leaves `ab[REDACTED]`, and the other two leave `[REDACTED]`. What
//! `whole` leaves beside the mask is a piece of a form, and of a
//! credential's own forms, as its text and its hexadecimal are, such a
//! piece spells most of it.
//!
//! Masking keeps an accident from being shown. It is no boundary: code that
//! means to pass a secret on encodes it some other way.

use std::collections::BTreeMap;
use std::ops::Range;

use zeroize::{Zeroize as _, Zeroizing};

use crate::b64;
use crate::secret::Secret;

/// What stands where a form was.
pub const MASK: &str = "[REDACTED]";

/// A credential of fewer characters than this is looked for as it is and
/// in no encoding: its encodings are too short to tell from anything else.
///
/// A character is one Unicode scalar value, as a schema counts a text's
/// length (`op::check_text`): a letter and the mark that combines with it
/// are two. The carried masker counted the two as one, so a credential of
/// combining marks is looked for in its encodings here from fewer letters
/// than there. More is masked for it, and never less.
pub const MIN_ENCODED_CHARS: usize = 4;

/// A session's value shorter than this is not looked for at all.
pub const MIN_SESSION_VALUE_BYTES: usize = 8;

/// The fewest bytes `Forms::lagging` keeps a text back by, however short
/// what is looked for. It holds every form of a credential of up to 85
/// bytes, and of one of up to 256 that no encoding spells longer than
/// hexadecimal does: of those, how much is kept back does not say how long
/// one is either.
pub const MIN_LAG_BYTES: usize = 512;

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

/// How one writer of JSON spells a text between its quotes. Each escapes a
/// quote, a backslash and a control character, and beyond those:
struct Json {
    /// Every character past ASCII, as its UTF-16 in `\u` escapes.
    ascii_only: bool,
    /// U+007F, the one character of ASCII that is not printed, as
    /// `\u007f`.
    delete: bool,
    /// `/` as `\/`.
    solidus: bool,
    /// `<`, `>`, `&`, U+2028 and U+2029, which a page would read.
    html: bool,
    /// The case of an escape's digits.
    digits: &'static [u8; 16],
}

/// A writer that escapes no more than it must, in either case of digits
/// (a script's `JSON.stringify` and `serde_json`, and the carried writers);
/// one that writes printable ASCII alone, in either (Python's `json`,
/// .NET's `System.Text.Json`); Go's `encoding/json`; and PHP's
/// `json_encode`, which leaves U+007F as it is.
const JSON: [Json; 6] = [
    Json {
        ascii_only: false,
        delete: false,
        solidus: false,
        html: false,
        digits: LOWER,
    },
    Json {
        ascii_only: false,
        delete: false,
        solidus: false,
        html: false,
        digits: UPPER,
    },
    Json {
        ascii_only: true,
        delete: true,
        solidus: false,
        html: false,
        digits: LOWER,
    },
    Json {
        ascii_only: true,
        delete: true,
        solidus: false,
        html: false,
        digits: UPPER,
    },
    Json {
        ascii_only: false,
        delete: false,
        solidus: false,
        html: true,
        digits: LOWER,
    },
    Json {
        ascii_only: true,
        delete: false,
        solidus: true,
        html: false,
        digits: LOWER,
    },
];

/// The most bytes one byte of a credential takes in any form: `\u0000`.
pub(crate) const LONGEST_ENCODING: usize = 6;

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

/// `credential` between the quotes of a JSON string, as `writer` spells
/// it, in one buffer that never moves.
fn json_content(credential: &str, writer: &Json) -> Vec<u8> {
    let mut out = Vec::with_capacity(credential.len() * LONGEST_ENCODING);
    let escaped = |unit: u16, out: &mut Vec<u8>| {
        let [high, low] = unit.to_be_bytes();
        out.extend(b"\\u");
        out.extend(hex(high, writer.digits));
        out.extend(hex(low, writer.digits));
    };
    for character in credential.chars() {
        match character {
            '"' => out.extend(b"\\\""),
            '\\' => out.extend(b"\\\\"),
            '\u{8}' => out.extend(b"\\b"),
            '\t' => out.extend(b"\\t"),
            '\n' => out.extend(b"\\n"),
            '\u{c}' => out.extend(b"\\f"),
            '\r' => out.extend(b"\\r"),
            '/' if writer.solidus => out.extend(b"\\/"),
            '<' | '>' | '&' | '\u{2028}' | '\u{2029}' if writer.html => {
                character
                    .encode_utf16(&mut [0; 2])
                    .iter()
                    .for_each(|unit| escaped(*unit, &mut out));
            }
            '\0'..='\u{1f}' => escaped(character as u16, &mut out),
            '\u{7f}' if writer.delete => escaped(0x7f, &mut out),
            character if writer.ascii_only && !character.is_ascii() => {
                character
                    .encode_utf16(&mut [0; 2])
                    .iter()
                    .for_each(|unit| escaped(*unit, &mut out));
            }
            character => out.extend(character.encode_utf8(&mut [0; 4]).as_bytes()),
        }
    }
    out
}

/// Every form of one credential, in the order they are tried in where two
/// are as long.
fn encodings(credential: &str, forms: &mut Vec<Vec<u8>>) {
    let raw = credential.as_bytes();
    forms.push(raw.to_vec());
    if credential.chars().count() < MIN_ENCODED_CHARS {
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
    forms.extend(JSON.iter().map(|writer| json_content(credential, writer)));
}

/// Where `form` is in `text`, from the left and no place over another.
fn places(text: &[u8], form: &[u8]) -> Vec<usize> {
    let mut places = Vec::new();
    let mut from = 0;
    while let Some(at) = text[from..]
        .windows(form.len())
        .position(|part| part == form)
    {
        places.push(from + at);
        from += at + form.len();
    }
    places
}

/// What is looked for, the longest first and those of one length in the
/// order they were given.
pub struct Forms(Secret<Vec<Vec<u8>>>);

impl Forms {
    /// Each credential as it is and, for one of `MIN_ENCODED_CHARS`
    /// characters or more: in base64 of either alphabet with its padding
    /// and without, in hexadecimal of either case, as the content of a JSON
    /// string, and percent encoded as a URL and as a form.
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

    /// The forms in the one order they are tried in, each once, as it was
    /// first given, and none empty: an empty form would be found between
    /// any two bytes.
    fn settled(forms: Vec<Vec<u8>>) -> Self {
        let mut kept: Vec<Vec<u8>> = Vec::with_capacity(forms.len());
        for mut form in forms {
            if form.is_empty() || kept.contains(&form) {
                form.zeroize();
            } else {
                kept.push(form);
            }
        }
        // The order given is kept among those of one length.
        kept.sort_by_key(|form| std::cmp::Reverse(form.len()));
        Self(Secret::new(kept))
    }

    fn forms(&self) -> &[Vec<u8>] {
        self.0.expose_secret()
    }

    fn begin_with(&self, byte: u8) -> bool {
        self.forms().iter().any(|form| form.first() == Some(&byte))
    }

    /// `bytes` with every form masked, one form after another: each is
    /// masked everywhere it is found before the next is looked for.
    pub fn whole(&self, bytes: &[u8]) -> Vec<u8> {
        self.whole_before(bytes, bytes.len())
    }

    /// The whole-mask rule with an unfinished value at the end held back.
    /// Find that end in the raw bytes, before replacing any complete value.
    pub fn whole_before_unfinished(&self, bytes: &[u8]) -> Vec<u8> {
        let held = self
            .forms()
            .iter()
            .map(|form| {
                let mut begun = Begun::default();
                let start = bytes.len().saturating_sub(form.len() - 1);
                for byte in &bytes[start..] {
                    begun.take(form, *byte);
                }
                begun.bytes
            })
            .max()
            .unwrap_or_default();
        self.whole_before(bytes, bytes.len() - held)
    }

    fn whole_before(&self, bytes: &[u8], mut end: usize) -> Vec<u8> {
        let mut text = Zeroizing::new(bytes.to_vec());
        for form in self.forms() {
            let places = places(&text, form);
            if places.is_empty() {
                continue;
            }
            // Of the size it ends at: a text that is not masked yet is in
            // no buffer that was let go of unzeroed.
            let size = text.len() - places.len() * form.len() + places.len() * MASK.len();
            let visible = if end == text.len() {
                size
            } else {
                let mut visible = end;
                for &at in &places {
                    if at >= end {
                        break;
                    }
                    if at + form.len() > end {
                        // Leave a replacement across the cut out whole.
                        visible -= end - at;
                        break;
                    }
                    visible = visible - form.len() + MASK.len();
                }
                visible
            };
            let mut masked = Zeroizing::new(Vec::with_capacity(size));
            let mut from = 0;
            for at in places {
                masked.extend(&text[from..at]);
                masked.extend(MASK.as_bytes());
                from = at + form.len();
            }
            masked.extend(&text[from..]);
            text = masked;
            end = visible;
        }
        text[end..].zeroize();
        text.truncate(end);
        std::mem::take(&mut *text)
    }

    /// Masks a text as it comes, in one pass.
    pub fn stream(&self) -> Stream<'_> {
        Stream {
            forms: self,
            begun: self.forms().iter().map(|_| Begun::default()).collect(),
            came: 0,
            settled: 0,
            held: &[],
            whole: BTreeMap::new(),
            found: false,
        }
    }

    /// Masks a text as it comes, in one pass, for whoever chose what it says
    /// and was not given what is looked for.
    pub fn lagging(&self) -> Lagging<'_> {
        let lag = self.lag();
        Lagging {
            forms: self,
            begun: self.forms().iter().map(|_| Begun::default()).collect(),
            is_begun: false,
            lag,
            is_in_lines: !self.forms().iter().any(|form| form.contains(&b'\n')),
            came: 0,
            settled: 0,
            kept: Zeroizing::new(vec![0; (lag + 1).next_power_of_two()]),
            whole: BTreeMap::new(),
            covered: 0,
            ends_in_mask: false,
            found: false,
        }
    }

    /// How many bytes come behind one before `lagging` lets it out: the
    /// least power of two that the longest form is within, and
    /// `MIN_LAG_BYTES` at the least. Nothing is looked for in a text that is
    /// kept back by nothing.
    fn lag(&self) -> usize {
        let longest = self.forms().first();
        longest.map_or(0, |form| form.len().next_power_of_two().max(MIN_LAG_BYTES))
    }

    /// Whether a header's name holds a form, whatever case either is in. A
    /// name cannot be masked: its header is dropped.
    pub fn is_in_name(&self, name: &str) -> bool {
        self.spelled_in(name).next().is_some()
    }

    /// Every place in `text` where a form is, whatever case either is in.
    pub fn spelled_in<'t>(&'t self, text: &'t str) -> impl Iterator<Item = Range<usize>> + 't {
        self.forms().iter().flat_map(move |form| {
            let parts = text.as_bytes().windows(form.len()).enumerate();
            let spelled = parts.filter(|(_, part)| part.eq_ignore_ascii_case(form));
            spelled.map(|(at, part)| at..at + part.len())
        })
    }
}

/// How much of one form the text ends in, and what of the form that takes to
/// follow (Knuth, Morris and Pratt).
#[derive(Default)]
struct Begun {
    /// How many of the form's first bytes the text ends in, at the most.
    bytes: usize,
    /// For each beginning of the form the text ever ended in, by its length
    /// less one: the longest shorter beginning that it ends in itself.
    shorter: Vec<usize>,
}

impl Begun {
    /// Takes the text's next byte, and answers whether it ends in the whole
    /// `form` now.
    fn take(&mut self, form: &[u8], byte: u8) -> bool {
        while self.bytes > 0 && form[self.bytes] != byte {
            self.bytes = self.shorter[self.bytes - 1];
        }
        if form[self.bytes] != byte {
            return false;
        }
        if self.shorter.len() == self.bytes {
            self.look_ahead(form);
        }
        self.bytes += 1;
        let is_whole = self.bytes == form.len();
        if is_whole {
            self.bytes = self.shorter[self.bytes - 1];
        }
        is_whole
    }

    /// Learns the next of `shorter`: the one before it, a byte longer.
    fn look_ahead(&mut self, form: &[u8]) {
        let at = self.shorter.len();
        let mut bytes = self.shorter.last().copied().unwrap_or(0);
        while bytes > 0 && form[bytes] != form[at] {
            bytes = self.shorter[bytes - 1];
        }
        let is_longer = at > 0 && form[bytes] == form[at];
        self.shorter.push(bytes + usize::from(is_longer));
    }
}

/// One text, masked piece by piece: every byte that a form covers, with one
/// mask for all that forms cover which overlap. What it lets out does not
/// depend on where the pieces were cut: bytes that a form could still cover
/// are held until the next piece, or the end, says what they are.
///
/// Each byte is looked at once for each form, however long a form is and
/// however often the text begins one: what is held is the beginning of a
/// form, and is not gone through again.
pub struct Stream<'a> {
    forms: &'a Forms,
    /// Of each form, in their order.
    begun: Vec<Begun>,
    /// How many bytes came, and how many of them were let out or masked.
    came: usize,
    settled: usize,
    /// The longest beginning of a form that the text ends in. All that is not
    /// settled is in it, and its own first bytes may be masked already.
    held: &'a [u8],
    /// Where in it a form came whole, and the longest that did there.
    whole: BTreeMap<usize, usize>,
    found: bool,
}

impl<'a> Stream<'a> {
    /// The next piece, masked. It may let out nothing.
    pub fn push(&mut self, piece: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.held.len() + piece.len());
        for byte in piece {
            self.came += 1;
            // Most bytes are nobody's: none is held, and this begins none.
            if self.held.is_empty() && !self.forms.begin_with(*byte) {
                self.settled += 1;
                out.push(*byte);
                continue;
            }
            for (form, begun) in self.forms.forms().iter().zip(&mut self.begun) {
                if begun.take(form, *byte) {
                    let longest = self.whole.entry(self.came - form.len()).or_default();
                    *longest = form.len().max(*longest);
                }
            }
            self.settle(Some(byte), &mut out);
        }
        out
    }

    /// What is held once the text is over: it began a form and is none, so
    /// it is let out as it is.
    pub fn finish(mut self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.held.len());
        self.settle(None, &mut out);
        out
    }

    /// What is held once the text stopped short, as a program's output does
    /// when its process ends: whether a form followed is never known, so
    /// what began one is masked, in one mask for all that the end would have
    /// let out. Where that is nothing, since the mask that is out covers all
    /// that came, there is no second one.
    pub fn cut(mut self) -> Vec<u8> {
        // No longer than this, so what began a form is in no buffer that
        // was let go of unzeroed.
        let most = self.held.len() + self.whole.len() * MASK.len();
        let mut rest = Zeroizing::new(Vec::with_capacity(most));
        self.settle(None, &mut rest);
        if rest.is_empty() {
            Vec::new()
        } else {
            MASK.as_bytes().to_vec()
        }
    }

    /// Whether anything was masked. While nothing was, what was let out is
    /// the text itself, as far as it goes.
    pub fn has_found(&self) -> bool {
        self.found
    }

    /// The longest beginning of a form that the text ends in.
    fn beginning(&self) -> &'a [u8] {
        let begun = self.forms.forms().iter().zip(&self.begun);
        let longest = begun.max_by_key(|(_, begun)| begun.bytes);
        longest.map_or(&[], |(form, begun)| &form[..begun.bytes])
    }

    /// Lets out or masks what is held, and the byte that came behind it, as
    /// far as no form can begin there any more. Behind the last byte there
    /// is none, and that is all of it. A form that begins within what is
    /// masked is of the same mask.
    fn settle(&mut self, last: Option<&u8>, out: &mut Vec<u8>) {
        let held = self.held;
        let from = self.came - usize::from(last.is_some()) - held.len();
        let text = |begins: usize, ends: usize| {
            let text = held.iter().chain(last);
            text.skip(begins - from).take(ends - begins)
        };
        self.held = last.map_or(&[], |_| self.beginning());
        let open = self.came - self.held.len();
        while let Some(first) = self.whole.first_entry().filter(|it| *it.key() < open) {
            let (at, form) = first.remove_entry();
            if at >= self.settled {
                out.extend(text(self.settled, at));
                out.extend(MASK.as_bytes());
                self.found = true;
            }
            self.settled = self.settled.max(at + form);
        }
        if self.settled < open {
            out.extend(text(self.settled, open));
            self.settled = open;
        }
    }
}

/// One text, masked piece by piece: every byte that a form covers, with one
/// mask for all that forms cover which overlap or touch. Each byte is let
/// out once `lag` more came behind it, by when every form that begins at it
/// has come whole, and what is left is let out at the end.
///
/// A line feed lets out all that came up to it at once, where no form holds
/// one: a form that begins before it does not go on behind it. So whoever
/// reads a text line by line, as the events of a stream are read, has each
/// line as it ends, and waits for the end of the text only for its last
/// line.
///
/// So what a piece lets out is as long whatever a line of the text ends in,
/// and where the text has no form whole it is the text itself, as far as it
/// goes. Only a form that is there whole changes that, by the mask in its
/// place.
pub struct Lagging<'a> {
    forms: &'a Forms,
    /// Of each form, in their order, and whether the text ends in the
    /// beginning of any.
    begun: Vec<Begun>,
    is_begun: bool,
    lag: usize,
    /// Whether the text is one of lines that no form runs over.
    is_in_lines: bool,
    /// How many bytes came, and how many of them were let out or masked.
    came: usize,
    settled: usize,
    /// The bytes between the two, each at its place in the text as it falls
    /// within this room: a power of two, and more than is ever kept back.
    kept: Zeroizing<Vec<u8>>,
    /// Where among them a form came whole, and the longest that did there.
    whole: BTreeMap<usize, usize>,
    /// Up to where the forms cover the text that began at a byte which is
    /// settled, and whether the last thing let out was their mask.
    covered: usize,
    ends_in_mask: bool,
    found: bool,
}

impl Lagging<'_> {
    /// The next piece: what of the text so far is `lag` bytes before its
    /// end or in a line that ended, masked. It may let out nothing.
    pub fn push(&mut self, piece: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(piece.len());
        for byte in piece {
            self.take(*byte);
            let ends_a_line = self.is_in_lines && *byte == b'\n';
            let kept_back = if ends_a_line { 0 } else { self.lag };
            self.settle(self.came.saturating_sub(kept_back), &mut out);
        }
        out
    }

    /// What was kept back, masked, now that the text is over: what began a
    /// form there is none. What comes after it is another text.
    pub fn finish(&mut self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.came - self.settled);
        self.settle(self.came, &mut out);
        self.begun.iter_mut().for_each(|begun| begun.bytes = 0);
        self.is_begun = false;
        self.ends_in_mask = false;
        out
    }

    /// Whether anything was masked. While nothing was, what was let out is
    /// the text itself, as far as it goes.
    pub fn has_found(&self) -> bool {
        self.found
    }

    /// Where in its room the byte at `place` of the text is kept.
    fn room_of(&self, place: usize) -> usize {
        place & (self.kept.len() - 1)
    }

    /// Keeps the text's next byte, and notes each form it ends.
    fn take(&mut self, byte: u8) {
        let room = self.room_of(self.came);
        self.kept[room] = byte;
        self.came += 1;
        // Most bytes are nobody's: the text ends in the beginning of no
        // form, and this begins none.
        if !self.is_begun && !self.forms.begin_with(byte) {
            return;
        }
        self.is_begun = false;
        for (form, begun) in self.forms.forms().iter().zip(&mut self.begun) {
            if begun.take(form, byte) {
                let longest = self.whole.entry(self.came - form.len()).or_default();
                *longest = form.len().max(*longest);
            }
            self.is_begun |= begun.bytes > 0;
        }
    }

    /// Lets out or masks every byte before `clear`: no form that begins at
    /// one of those is still to come whole. A form that begins within what
    /// is masked, or where that ends, is of the same mask.
    fn settle(&mut self, clear: usize, out: &mut Vec<u8>) {
        while self.settled < clear {
            if let Some(form) = self.whole.remove(&self.settled) {
                self.covered = self.covered.max(self.settled + form);
                if !self.ends_in_mask {
                    out.extend(MASK.as_bytes());
                }
                (self.ends_in_mask, self.found) = (true, true);
            }
            if self.settled >= self.covered {
                out.push(self.kept[self.room_of(self.settled)]);
                self.ends_in_mask = false;
            }
            self.settled += 1;
        }
    }
}

/// Whether what is called `name`, a detail of a card, a part of an address, is a
/// secret by that: the name is made of the words such names are made of.
pub fn names_a_secret(name: &str) -> bool {
    const WHOLE: [&str; 4] = ["browserurl", "code", "invitationurl", "key"];
    const AS_WRITTEN: [&str; 2] = ["_session", "_t"];
    const WORDS: [&str; 19] = [
        "apikey",
        "auth",
        "authorization",
        "bearer",
        "cookie",
        "credential",
        "credentials",
        "jwt",
        "keyring",
        "keystore",
        "passphrase",
        "passwd",
        "password",
        "proof",
        "pwd",
        "secret",
        "signature",
        "ticket",
        "token",
    ];
    // Words run together, of a name with its separators dropped.
    const WITHIN: [&str; 23] = [
        "accesstoken",
        "apikey",
        "basicauth",
        "clientsecret",
        "codeverifier",
        "confirmationid",
        "cosignkey",
        "derivedkey",
        "devicecode",
        "encryptionkey",
        "hmackey",
        "keymaterial",
        "masterkey",
        "privatekey",
        "recoverycode",
        "refreshtoken",
        "registrytoken",
        "secretkey",
        "sessionid",
        "sessiontoken",
        "signingkey",
        "terminalargs",
        "terminalinput",
    ];
    let whole = name.to_ascii_lowercase();
    let joined: String = whole.chars().filter(|c| !matches!(c, '-' | '_')).collect();
    AS_WRITTEN.contains(&whole.as_str())
        || WHOLE.contains(&joined.as_str())
        || WITHIN.iter().any(|words| joined.contains(words))
        || words_of(name).iter().any(|word| WORDS.contains(&&**word))
}

/// The words `name` is made of, in lower case: `accessAuth` is two as
/// `access_auth` is.
pub(crate) fn words_of(name: &str) -> Vec<String> {
    let mut words = vec![String::new()];
    let mut lower = false;
    for c in name.chars() {
        if !c.is_ascii_alphanumeric() || (c.is_ascii_uppercase() && lower) {
            words.push(String::new());
        }
        lower = c.is_ascii_lowercase() || c.is_ascii_digit();
        if let Some(word) = words.last_mut().filter(|_| c.is_ascii_alphanumeric()) {
            word.push(c.to_ascii_lowercase());
        }
    }
    words.retain(|word| !word.is_empty());
    words
}

#[cfg(test)]
mod tests {
    use proptest::collection::vec;
    use proptest::prelude::*;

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

    /// What a stream lets out of a text cut into `pieces`.
    fn streamed<'p>(forms: &Forms, pieces: impl Iterator<Item = &'p [u8]>) -> Vec<u8> {
        let mut stream = forms.stream();
        let mut out: Vec<u8> = pieces.flat_map(|piece| stream.push(piece)).collect();
        out.extend(stream.finish());
        out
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
            let body = body.as_bytes();
            let in_one = streamed(&forms, [body].into_iter());
            assert!(!String::from_utf8_lossy(&in_one).contains(credential));
            for size in 1..=body.len() {
                let out = streamed(&forms, body.chunks(size));
                assert_eq!(out, in_one, "{credential} in pieces of {size}");
            }
            for cut in 0..=body.len() {
                let (head, tail) = body.split_at(cut);
                let mut stream = forms.stream();
                let mut out = stream.push(head);
                assert!(in_one.starts_with(&out), "{credential} cut at {cut}");
                out.extend(stream.push(tail));
                out.extend(stream.finish());
                assert_eq!(out, in_one, "{credential} cut at {cut}");
            }
        }
    }

    /// What the rule says is let out of `text`, worked out from its first
    /// byte: every byte is masked that a form covers, forms that overlap are
    /// one mask, and while the text goes on nothing is let out from where a
    /// form could still begin.
    fn by_the_rule(forms: &[Vec<u8>], text: &[u8], is_over: bool) -> Vec<u8> {
        let could_begin = |at: &usize| {
            let rest = &text[*at..];
            let mut forms = forms.iter();
            forms.any(|form| form.len() > rest.len() && form.starts_with(rest))
        };
        let open = (0..text.len()).find(|at| !is_over && could_begin(at));
        let (mut out, mut until) = (Vec::new(), 0);
        for at in 0..open.unwrap_or(text.len()) {
            let begins = forms.iter().filter(|form| text[at..].starts_with(form));
            if let Some(form) = begins.map(Vec::len).max() {
                if at >= until {
                    out.extend(MASK.as_bytes());
                }
                until = until.max(at + form);
            }
            if at >= until {
                out.push(text[at]);
            }
        }
        out
    }

    /// What the rule says a text ends in that stopped short at the end of
    /// `text`: one mask for all that would have been let out of it were it
    /// over, and nothing where that is nothing, as where the mask that is
    /// out covers all that came.
    fn cut_by_the_rule(forms: &[Vec<u8>], text: &[u8]) -> &'static [u8] {
        let so_far = by_the_rule(forms, text, false);
        if by_the_rule(forms, text, true).len() > so_far.len() {
            MASK.as_bytes()
        } else {
            b""
        }
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(4_000))]

        /// Of forms that begin, hold and overlap one another and
        /// themselves, whatever the pieces: each lets out what the rule says
        /// of the text so far, and no less, and a text that stopped short
        /// there ends as the rule says.
        #[test]
        fn each_piece_lets_out_what_the_rule_says_of_the_text_so_far(
            credentials in vec("[ab]{1,3}|[ab]{4,12}", 0..5),
            pieces in vec("[ab6172 ]{0,2}|[ab]{0,9}", 0..12),
        ) {
            let credentials: Vec<_> = credentials.iter().map(String::as_str).collect();
            let forms = Forms::of_credentials(&credentials);
            let rule = |text: &str, is_over| by_the_rule(forms.forms(), text.as_bytes(), is_over);
            let (mut stream, mut text, mut out) = (forms.stream(), String::new(), Vec::new());
            for piece in &pieces {
                text.push_str(piece);
                out.extend(stream.push(piece.as_bytes()));
                prop_assert_eq!(&out, &rule(&text, false), "after {:?}", text);
                prop_assert_eq!(stream.has_found(), !text.as_bytes().starts_with(&out));
                let mut short = forms.stream();
                short.push(text.as_bytes());
                let end = cut_by_the_rule(forms.forms(), text.as_bytes());
                prop_assert_eq!(short.cut(), end, "stopped short after {:?}", text);
            }
            let whole = rule(&text, true);
            prop_assert!(whole.starts_with(&out));
            out.extend(stream.finish());
            prop_assert_eq!(out, whole);
        }
    }

    /// A value of up to three words, of letters and of what an encoding
    /// spells longer: one in four has a line feed.
    fn value() -> impl Strategy<Value = String> {
        let words = prop_oneof![
            3 => vec("[a-z_<&\"\\\\é\u{1}-]{4,120}", 1..=3),
            1 => vec("[a-z_<&\"\\\\é\u{1}\n-]{4,120}", 1..=3),
        ];
        words.prop_map(|words| words.join(" "))
    }

    /// What is looked for of a value as it is kept: the value, and the last
    /// word of one that has several.
    fn as_kept(value: &str) -> Forms {
        let last = value.rsplit(' ').next().unwrap_or_default();
        if last.len() < value.len() && last.len() >= MIN_SESSION_VALUE_BYTES {
            Forms::of_credentials(&[value, last])
        } else {
            Forms::of_credentials(&[value])
        }
    }

    /// What a text that is kept back lets out of each of `pieces`, and at
    /// its end.
    fn lagged<'p>(forms: &Forms, pieces: impl Iterator<Item = &'p [u8]>) -> Vec<Vec<u8>> {
        let mut lagging = forms.lagging();
        let mut out: Vec<Vec<u8>> = pieces.map(|piece| lagging.push(piece)).collect();
        out.push(lagging.finish());
        out
    }

    /// What the rule says of the first `clear` bytes of `text`: every byte is
    /// masked that a form covers which begins among them, and forms that
    /// overlap or touch are one mask.
    fn covered(forms: &[Vec<u8>], text: &[u8], clear: usize) -> Vec<u8> {
        let (mut out, mut until, mut ends_in_mask) = (Vec::new(), 0, false);
        for at in 0..clear {
            let begins = forms.iter().filter(|form| text[at..].starts_with(form));
            if let Some(form) = begins.map(Vec::len).max() {
                until = until.max(at + form);
                if !ends_in_mask {
                    out.extend(MASK.as_bytes());
                }
                ends_in_mask = true;
            }
            if at >= until {
                out.push(text[at]);
                ends_in_mask = false;
            }
        }
        out
    }

    /// What the rule says is let out of `text` while it is kept back by
    /// `lag`: all of it that more than `lag` bytes came behind, or a line
    /// feed that no form holds.
    fn by_the_rule_behind(forms: &[Vec<u8>], text: &[u8], lag: usize) -> Vec<u8> {
        let is_in_lines = !forms.iter().any(|form| form.contains(&b'\n'));
        let ended = text.iter().rposition(|byte| *byte == b'\n');
        let in_a_line = ended.filter(|_| is_in_lines).map_or(0, |at| at + 1);
        covered(forms, text, in_a_line.max(text.len().saturating_sub(lag)))
    }

    /// Whoever has an upstream answer what they choose guesses at a
    /// credential's next byte, and learns nothing by how much of the answer
    /// comes through before its end: a right guess and a wrong one let out
    /// pieces as long, and so does any other credential.
    #[test]
    fn how_much_a_piece_lets_out_says_nothing_of_a_credential() {
        let key = "sk-canary-0123456789";
        let before = "x".repeat(2 * MIN_LAG_BYTES);
        let guessed = |known: usize, guess: u8| {
            [before.as_bytes(), &key.as_bytes()[..known], &[guess]].concat()
        };
        // Every beginning of the key but the whole of it, with the byte that
        // follows and with one that does not.
        let answers: Vec<Vec<u8>> = (1..key.len() - 1)
            .flat_map(|known| [guessed(known, key.as_bytes()[known]), guessed(known, b'?')])
            .collect();
        for credential in [key, "tok_ZYXWV-98765", "a pässword that is longer"] {
            let forms = Forms::of_credentials(&[credential]);
            for answer in &answers {
                // In pieces of that length, and its end by itself.
                let out = lagged(&forms, answer.chunks(MIN_LAG_BYTES));
                let lengths: Vec<usize> = out.iter().map(Vec::len).collect();
                let end = answer.len() - 2 * MIN_LAG_BYTES;
                assert_eq!(
                    lengths,
                    [0, MIN_LAG_BYTES, end, MIN_LAG_BYTES],
                    "{credential}"
                );
                assert_eq!(out.concat(), *answer, "{credential}");
            }
        }
        // A stream lets out less of the answer whose guess is right.
        let forms = Forms::of_credentials(&[key]);
        let out_of = |answer: &str| forms.stream().push(answer.as_bytes()).len();
        assert_eq!((out_of("and sk-c"), out_of("and sk-?")), (4, 8));
    }

    /// A line is let out as it ends, with all before it and whatever it
    /// says, and what is behind it waits as ever.
    #[test]
    fn a_line_is_let_out_as_it_ends_where_no_form_holds_a_line_feed() {
        let key = "sk-canary-0123456789";
        let forms = Forms::of_credentials(&[key]);
        let mut lagging = forms.lagging();
        for (line, out) in [
            ("data: sk-canary-01\n", "data: sk-canary-01\n"),
            ("data: sk-canary-0?\r\n", "data: sk-canary-0?\r\n"),
            ("\n", "\n"),
            ("sk-canary-0123456789\n", "[REDACTED]\n"),
            ("and sk-c", ""),
            ("anary-0123456789, so\nsk-c", "and [REDACTED], so\n"),
        ] {
            let let_out = String::from_utf8(lagging.push(line.as_bytes())).unwrap();
            assert_eq!(let_out, out, "{line:?}");
        }
        assert_eq!(lagging.finish(), b"sk-c");

        // A credential of two lines is masked over its line feed, and
        // nothing of a text is let out for a line's end.
        let forms = Forms::of_credentials(&["first line\nsecond"]);
        let mut lagging = forms.lagging();
        assert!(lagging.push(b"x\nfirst line\n").is_empty());
        assert!(lagging.push(b"second\n").is_empty());
        assert_eq!(lagging.finish(), b"x\n[REDACTED]\n");
    }

    #[test]
    fn a_text_is_kept_back_by_a_power_of_two_that_its_longest_form_is_within() {
        // Hexadecimal is the longest form of these: two bytes for each.
        for (bytes, lag) in [(1, MIN_LAG_BYTES), (256, 512), (257, 1024), (4096, 8192)] {
            let forms = Forms::of_credentials(&[&"k".repeat(bytes)]);
            assert_eq!(forms.lag(), lag, "{bytes}");
            let text = vec![b'x'; lag + 3];
            let out = lagged(&forms, [&text[..]].into_iter());
            assert_eq!(out, [&text[..3], &text[3..]]);
        }
        // A control character is six bytes as JSON spells it.
        assert_eq!(Forms::of_credentials(&[&"\u{1}".repeat(100)]).lag(), 1024);
        // Nothing is looked for, and nothing kept back.
        let nothing = Forms::of_credentials(&[""]);
        let out = lagged(&nothing, [&b"as it is"[..]].into_iter());
        assert_eq!(out, [&b"as it is"[..], &b""[..]]);
    }

    /// A form that is whole is masked once the longest one that could begin
    /// where it does would be whole too, wherever the text is cut. Two that
    /// stand side by side, or of which one runs into the other, are one
    /// mask.
    #[test]
    fn a_text_that_is_kept_back_is_masked_alike_wherever_it_is_cut() {
        for credential in [KEY, "aab", "aaaa", "abababac", "ab\nab"] {
            let forms = Forms::of_credentials(&[credential]);
            let encoded = b64::encode(credential.as_bytes());
            let filler = "y aaab\nabab".repeat(MIN_LAG_BYTES / 8);
            let body = format!(
                "x{credential}{credential}{filler}{credential}= {encoded}={} {}",
                &encoded[..3],
                &credential[..2]
            );
            let body = body.as_bytes();
            let in_one = covered(forms.forms(), body, body.len());
            assert!(!String::from_utf8_lossy(&in_one).contains(credential));
            assert!(in_one.starts_with(b"x[REDACTED]y"), "{credential}");
            for size in [1, 2, 7, MIN_LAG_BYTES - 1, MIN_LAG_BYTES, body.len()] {
                let out = lagged(&forms, body.chunks(size)).concat();
                assert_eq!(out, in_one, "{credential} in pieces of {size}");
            }
        }
    }

    /// A credential's own text may run into another form of it: `abcdefg6`
    /// and then its hexadecimal, `6162636465666736`, sharing the `6`. Masked
    /// one form at a time, what is left of the other beside the mask spells
    /// seven of its eight characters. In a text that comes piece by piece all
    /// that either covers is one mask.
    #[test]
    fn forms_that_run_into_each_other_are_one_mask() {
        let forms = Forms::of_credentials(&["abcdefg6"]);
        let said = "it is abcdefg6162636465666736, they say";
        assert_eq!(masked(&forms, said), "it is abcdefg[REDACTED], they say");
        for size in 1..=said.len() {
            let pieces = || said.as_bytes().chunks(size);
            for out in [
                streamed(&forms, pieces()),
                lagged(&forms, pieces()).concat(),
            ] {
                assert_eq!(out, b"it is [REDACTED], they say", "in pieces of {size}");
            }
        }
        // Of what began the other and is none, all is let out that the first
        // does not cover, and nothing where the text stopped short.
        let begun = "it is abcdefg61626364656667";
        let out = streamed(&forms, [begun.as_bytes()].into_iter());
        assert_eq!(out, b"it is [REDACTED]1626364656667");
        let mut stream = forms.stream();
        assert_eq!(stream.push(begun.as_bytes()), b"it is [REDACTED]");
        assert_eq!(stream.cut(), MASK.as_bytes());
        let mut stream = forms.stream();
        assert_eq!(stream.push(b"it is abcdefg6"), b"it is [REDACTED]");
        assert!(stream.cut().is_empty());
        // Two that only touch are two masks to a stream, and one kept back.
        let forms = Forms::of_credentials(&["abab", "bcbc"]);
        for (said, in_a_stream, kept_back) in [
            ("ababbcbc.", "[REDACTED][REDACTED].", "[REDACTED]."),
            ("abababcbc.", "[REDACTED].", "[REDACTED]."),
        ] {
            let pieces = || [said.as_bytes()].into_iter();
            assert_eq!(streamed(&forms, pieces()), in_a_stream.as_bytes(), "{said}");
            assert_eq!(
                lagged(&forms, pieces()).concat(),
                kept_back.as_bytes(),
                "{said}"
            );
        }
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(512))]

        /// Of forms that begin, hold and overlap one another and
        /// themselves, whatever the pieces: each lets out what the rule says
        /// of the text so far, and the end what it says of all of it.
        #[test]
        fn each_piece_lets_out_what_the_rule_says_of_the_text_kept_back(
            credentials in vec("[ab]{1,3}|[ab]{4,12}|[ab]\n[ab]{2}", 0..4),
            pieces in vec("[ab6172 \n]{0,9}|[ab]{0,300}", 0..10),
        ) {
            let credentials: Vec<_> = credentials.iter().map(String::as_str).collect();
            let forms = Forms::of_credentials(&credentials);
            let (mut lagging, mut text, mut out) = (forms.lagging(), String::new(), Vec::new());
            for piece in &pieces {
                text.push_str(piece);
                out.extend(lagging.push(piece.as_bytes()));
                let rule = by_the_rule_behind(forms.forms(), text.as_bytes(), forms.lag());
                prop_assert_eq!(&out, &rule, "after {} bytes", text.len());
            }
            out.extend(lagging.finish());
            prop_assert_eq!(out, covered(forms.forms(), text.as_bytes(), text.len()));
        }

        /// Of an answer that holds no form of it, what a credential lets
        /// out of each piece follows from the answer, from which power of
        /// two its longest form is within and from whether it holds a line
        /// feed. So two credentials that are alike in those let out pieces
        /// as long, whatever beginnings of either the pieces end in.
        #[test]
        fn what_a_piece_lets_out_follows_from_the_answer_and_two_facts_of_a_credential(
            values in vec(value(), 2),
            pieces in vec(
                ("[a-z <&\"é\n]{0,300}", any::<bool>(), any::<prop::sample::Index>()),
                1..8,
            ),
        ) {
            let pieces: Vec<String> = pieces
                .iter()
                .map(|(before, is_first, cut)| {
                    let guessed = &values[usize::from(!*is_first)];
                    let known = cut.index(guessed.chars().count());
                    let begins: String = guessed.chars().take(known).collect();
                    format!("{before}{begins}")
                })
                .collect();
            let answer = pieces.concat().into_bytes();
            let mut let_out = Vec::new();
            for value in &values {
                let forms = as_kept(value);
                let out = lagged(&forms, pieces.iter().map(String::as_bytes));
                prop_assume!(out.concat() == answer);
                let (lag, is_in_lines) = (forms.lag(), !value.contains('\n'));
                // Hexadecimal is two bytes for each, and no form more than six.
                prop_assert!(lag.is_power_of_two() && lag >= 2 * value.len());
                prop_assert!(lag <= (2 * LONGEST_ENCODING * value.len()).max(MIN_LAG_BYTES));
                // What the answer, and those two, say of each piece.
                let (mut came, mut clear, mut said) = (0, 0, Vec::new());
                for piece in &pieces {
                    let ended = piece.rfind('\n').filter(|_| is_in_lines);
                    let in_a_line = ended.map_or(clear, |at| came + at + 1);
                    came += piece.len();
                    let before = clear;
                    clear = in_a_line.max(came.saturating_sub(lag)).max(clear);
                    said.push(clear - before);
                }
                said.push(came - clear);
                let lengths: Vec<usize> = out.iter().map(Vec::len).collect();
                prop_assert_eq!(&lengths, &said, "of {:?}", value);
                let_out.push((lag, is_in_lines, lengths));
            }
            let [(lag, is_in_lines, one), (other_lag, other_is, other)] = &let_out[..] else {
                unreachable!("two values")
            };
            if (lag, is_in_lines) == (other_lag, other_is) {
                prop_assert_eq!(one, other);
            }
        }
    }

    /// Where two values overlap and neither holds the other, the whole
    /// text is masked as the carried masker masks one
    /// (`locusbackends.Mask`): the longest value first and, of two as long,
    /// the one given first. In a stream, as in the carried one
    /// (`locusbackends.Masker`), and kept back, all that either covers is one
    /// mask.
    #[test]
    fn of_two_values_that_overlap_the_whole_text_masks_the_one_given_first() {
        let text = "abcdefgh1234";
        let in_pieces = |forms: &Forms, text: &str| {
            String::from_utf8(streamed(forms, text.as_bytes().chunks(5))).unwrap()
        };
        let kept_back = |forms: &Forms, text: &str| {
            String::from_utf8(lagged(forms, text.as_bytes().chunks(5)).concat()).unwrap()
        };
        let as_the_vector_has_them = Forms::of_session_values(&["abcdefgh12", "cdefgh1234"]);
        assert_eq!(masked(&as_the_vector_has_them, text), "[REDACTED]34");
        assert_eq!(in_pieces(&as_the_vector_has_them, text), "[REDACTED]");
        assert_eq!(kept_back(&as_the_vector_has_them, text), "[REDACTED]");

        let the_other_way = Forms::of_session_values(&["cdefgh1234", "abcdefgh12"]);
        assert_eq!(masked(&the_other_way, text), "ab[REDACTED]");
        assert_eq!(in_pieces(&the_other_way, text), "[REDACTED]");

        // A longer value goes first wherever it was given.
        for values in [["cdefgh12345", "abcdefgh12"], ["abcdefgh12", "cdefgh12345"]] {
            let forms = Forms::of_session_values(&values);
            assert_eq!(masked(&forms, "abcdefgh12345"), "ab[REDACTED]");
            assert_eq!(in_pieces(&forms, "abcdefgh12345"), "[REDACTED]");
        }
        // Credentials are held to the same two rules.
        let credentials = Forms::of_credentials(&["cdefgh1234", "abcdefgh12"]);
        assert_eq!(masked(&credentials, text), "ab[REDACTED]");
        assert_eq!(in_pieces(&credentials, text), "[REDACTED]");
    }

    #[test]
    fn a_credential_of_few_characters_is_masked_as_it_is_however_many_bytes_it_takes() {
        // Two characters in four bytes: base64 `w6nDqQ==`, hexadecimal
        // `c3a9c3a9`.
        let forms = Forms::of_credentials(&["éé"]);
        let encoded = "w6nDqQ== w6nDqQ c3a9c3a9 %C3%A9%C3%A9 \\u00e9\\u00e9";
        assert_eq!(
            masked(&forms, &format!("éé {encoded}")),
            format!("[REDACTED] {encoded}")
        );
        // Four characters are encoded, in four bytes or in more.
        for (credential, encoded) in [("abcd", "YWJjZA=="), ("éééé", "w6nDqcOpw6k=")] {
            let forms = Forms::of_credentials(&[credential]);
            assert_eq!(
                masked(&forms, &format!("{credential} {encoded}")),
                "[REDACTED] [REDACTED]"
            );
        }
    }

    #[test]
    fn a_credential_is_found_as_each_writer_of_json_spells_it() {
        // `café`, a slash, a tag and a face, as a script's
        // `JSON.stringify`, Python's `json.dumps`, a writer of capitals,
        // Go's `json.Marshal` and PHP's `json_encode` each write it.
        let forms = Forms::of_credentials(&["café/<😀>"]);
        for spelled in [
            "café/<😀>",
            "caf\\u00e9/<\\ud83d\\ude00>",
            "caf\\u00E9/<\\uD83D\\uDE00>",
            "café/\\u003c😀\\u003e",
            "caf\\u00e9\\/<\\ud83d\\ude00>",
        ] {
            let shown = masked(&forms, &format!("{{\"key\":\"{spelled}\"}}"));
            assert_eq!(shown, "{\"key\":\"[REDACTED]\"}", "{spelled}");
        }
        let forms = Forms::of_credentials(&["café"]);
        assert_eq!(masked(&forms, "\"caf\\u00e9\""), "\"[REDACTED]\"");
    }

    /// U+007F is ASCII and is not printed: Python's `json.dumps` and
    /// .NET's writer escape it, and the others write the character.
    #[test]
    fn a_delete_character_is_found_as_the_writers_that_escape_it_spell_it() {
        let forms = Forms::of_credentials(&["caf\u{7f}"]);
        for spelled in ["caf\u{7f}", "caf\\u007f", "caf\\u007F"] {
            let text = format!("{{\"key\":\"{spelled}\"}} and {spelled}.");
            let shown = "{\"key\":\"[REDACTED]\"} and [REDACTED].";
            assert_eq!(masked(&forms, &text), shown, "{spelled}");
            // And wherever the text is cut in two.
            for cut in 0..=text.len() {
                let (head, tail) = text.as_bytes().split_at(cut);
                let out = streamed(&forms, [head, tail].into_iter());
                assert_eq!(
                    String::from_utf8(out).unwrap(),
                    shown,
                    "{spelled} cut at {cut}"
                );
            }
        }
        // PHP's writer, which escapes past ASCII and a solidus, leaves it.
        let forms = Forms::of_credentials(&["é/\u{7f}k"]);
        assert_eq!(
            masked(&forms, "\\u00e9\\/\u{7f}k \\u00e9\\/\\u007fk"),
            "[REDACTED] \\u00e9\\/\\u007fk"
        );
    }

    /// The mask that is out covers what is held where forms run into each
    /// other up to the text's last byte: a text that stopped short there
    /// ends in no second one, which would say that something more was there.
    #[test]
    fn a_text_that_stopped_short_under_a_mask_ends_in_no_second_one() {
        // Each `""` begins within the one before, so four quotes are one
        // mask, and the last two still begin the longer credential.
        let forms = Forms::of_credentials(&["\"\" ", "\"\""]);
        let mut stream = forms.stream();
        assert_eq!(stream.push(b"\"\"\"\""), MASK.as_bytes());
        assert!(stream.cut().is_empty());
        // A quote behind what the mask covers begins one anew, and is masked.
        let mut stream = forms.stream();
        assert_eq!(stream.push(b"\"\"\"\" \""), MASK.as_bytes());
        assert_eq!(stream.cut(), MASK.as_bytes());
    }

    /// Every text of `letters` of up to `longest` of them, the empty one
    /// first.
    fn every_text(letters: &str, longest: usize) -> Vec<String> {
        let mut texts = vec![String::new()];
        let mut from = 0;
        for _ in 0..longest {
            let until = texts.len();
            let longer: Vec<String> = texts[from..until]
                .iter()
                .flat_map(|text| letters.chars().map(move |letter| format!("{text}{letter}")))
                .collect();
            texts.extend(longer);
            from = until;
        }
        texts
    }

    /// Every two credentials of up to three of two letters, an empty and a
    /// blank one among them, in every text of up to six: one that holds the
    /// other, that begins where the other ends, that runs into itself or is
    /// there twice. Each text is another's beginning, so each is cut in the
    /// middle of every form. What a stream lets out of it is what the rule
    /// says so far, stopped short it ends as the rule says, and over it is
    /// the rule's whole. Kept back, it is masked as that rule says.
    #[test]
    fn every_small_text_of_every_two_small_credentials_is_masked_as_the_rules_say() {
        let (credentials, texts) = (every_text("a ", 3), every_text("a ", 6));
        for first in &credentials {
            for second in &credentials {
                let forms = Forms::of_credentials(&[first, second]);
                for text in &texts {
                    let said = format!("{first:?} and {second:?} in {text:?}");
                    let text = text.as_bytes();
                    let mut stream = forms.stream();
                    let out = stream.push(text);
                    assert_eq!(out, by_the_rule(forms.forms(), text, false), "{said}");
                    let end = cut_by_the_rule(forms.forms(), text);
                    assert_eq!(stream.cut(), end, "{said}, stopped short");
                    let over = streamed(&forms, text.chunks(1));
                    assert_eq!(over, by_the_rule(forms.forms(), text, true), "{said}");
                    let kept_back = lagged(&forms, text.chunks(1)).concat();
                    let covered = covered(forms.forms(), text, text.len());
                    assert_eq!(kept_back, covered, "{said}, kept back");
                }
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
