// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The account directory a home names on its sign-in page, for CYFR's app:
//! one attribute of one element, which the app reads before any sign-in
//! begins and without running the page.

use prima::identity::grammar::Address;

/// The page that names it.
pub const PATH: &str = "/login";

/// The attribute that holds it.
pub const ATTRIBUTE: &str = "data-account-directory";

/// `directory` as the attribute's value between double quotes.
pub fn value(directory: &Address) -> String {
    let mut out = String::new();
    for letter in directory.as_str().chars() {
        match letter {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            other => out.push(other),
        }
    }
    out
}

/// Why a page names no directory a sign-in can go to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unnamed {
    /// No element has the attribute.
    Missing,
    /// More than one has it, whatever each says.
    Duplicate,
    /// What it holds is no directory's address over https.
    Invalid,
}

impl Unnamed {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Missing => "missing",
            Self::Duplicate => "duplicate",
            Self::Invalid => "invalid",
        }
    }
}

/// The directory `page` names. Its account's pages are at its `home`.
///
/// Attributes are those of HTML's own tokenizer: the name in text, in a
/// comment, in a script or in another attribute's value is none.
pub fn read(page: &str) -> Result<Address, Unnamed> {
    let mut named = Page {
        rest: page.as_bytes(),
    };
    let value = named.next_value().ok_or(Unnamed::Missing)?;
    if named.next_value().is_some() {
        return Err(Unnamed::Duplicate);
    }
    std::str::from_utf8(value)
        .ok()
        .and_then(unescaped)
        .filter(|text| text.starts_with("https://"))
        .and_then(|text| Address::parse(&text))
        .ok_or(Unnamed::Invalid)
}

/// What an attribute's value spells. A home writes no character reference
/// but `value`'s, so one that is none of the five characters, or that no
/// `;` ends, makes the whole no address.
fn unescaped(value: &str) -> Option<String> {
    let mut parts = value.split('&');
    let mut out = parts.next()?.to_owned();
    for part in parts {
        let (name, rest) = part.split_once(';')?;
        out.push(match name {
            "amp" | "#38" => '&',
            "lt" | "#60" => '<',
            "gt" | "#62" => '>',
            "quot" | "#34" => '"',
            "apos" | "#39" => '\'',
            _ => return None,
        });
        out.push_str(rest);
    }
    Some(out)
}

/// The elements whose content is text, up to their own end tag.
const TEXT_ONLY: [&[u8]; 9] = [
    b"iframe",
    b"noembed",
    b"noframes",
    b"noscript",
    b"script",
    b"style",
    b"textarea",
    b"title",
    b"xmp",
];

/// What of a page is not read yet.
struct Page<'p> {
    rest: &'p [u8],
}

fn is_space(byte: u8) -> bool {
    matches!(byte, b' ' | b'\n' | b'\r' | b'\t' | b'\x0c')
}

/// Whether `text` begins with `tag`, in either case, and `tag` ends there.
fn begins(text: &[u8], tag: &[u8]) -> bool {
    text.get(..tag.len())
        .is_some_and(|start| start.eq_ignore_ascii_case(tag))
        && text
            .get(tag.len())
            .is_some_and(|byte| is_space(*byte) || matches!(byte, b'/' | b'>'))
}

/// Where `needle` first is in `text`.
fn find(text: &[u8], needle: &[u8]) -> Option<usize> {
    text.windows(needle.len()).position(|at| at == needle)
}

impl<'p> Page<'p> {
    fn skip(&mut self, count: usize) {
        self.rest = self.rest.get(count..).unwrap_or_default();
    }

    /// Everything before the first byte that `ends`, or all there is.
    fn take_until(&mut self, ends: impl Fn(u8) -> bool) -> &'p [u8] {
        let end = self.rest.iter().position(|byte| ends(*byte));
        let (taken, rest) = self.rest.split_at(end.unwrap_or(self.rest.len()));
        self.rest = rest;
        taken
    }

    fn skip_space(&mut self) {
        self.take_until(|byte| !is_space(byte));
    }

    /// The attribute's value on the next element that has it.
    fn next_value(&mut self) -> Option<&'p [u8]> {
        loop {
            self.take_until(|byte| byte == b'<');
            match *self.rest.get(1)? {
                b'!' if self.rest.starts_with(b"<!--") => self.skip_comment(),
                b'!' | b'?' => self.skip_to_close(),
                b'/' if self.rest.get(2).is_some_and(u8::is_ascii_alphabetic) => {
                    self.skip(2);
                    self.tag()?;
                }
                b'/' => self.skip_to_close(),
                letter if letter.is_ascii_alphabetic() => {
                    self.skip(1);
                    let (name, value) = self.tag()?;
                    if name.eq_ignore_ascii_case(b"plaintext") {
                        self.rest = &[];
                    } else if let Some(name) = TEXT_ONLY
                        .into_iter()
                        .find(|only| name.eq_ignore_ascii_case(only))
                    {
                        self.skip_text(name);
                    }
                    if value.is_some() {
                        return value;
                    }
                }
                _ => self.skip(1),
            }
        }
    }

    fn skip_to_close(&mut self) {
        self.take_until(|byte| byte == b'>');
        self.skip(1);
    }

    fn skip_comment(&mut self) {
        // `<!-->` and `<!--->` are whole.
        self.skip(b"<!--".len());
        for end in [b">".as_slice(), b"->"] {
            if self.rest.starts_with(end) {
                return self.skip(end.len());
            }
        }
        while let Some(at) = find(self.rest, b"--") {
            self.skip(at);
            for end in [b"-->".as_slice(), b"--!>"] {
                if self.rest.starts_with(end) {
                    return self.skip(end.len());
                }
            }
            self.skip(1);
        }
        self.rest = &[];
    }

    /// Skips the text of the element `name`, up to its end tag. In a script
    /// a comment hides the end tag of a script that is opened within it.
    fn skip_text(&mut self, name: &[u8]) {
        let is_script = name == b"script";
        let (mut hidden, mut within) = (false, false);
        while !self.rest.is_empty() {
            let closes = |rest: &[u8]| rest.starts_with(b"</") && begins(&rest[2..], name);
            if closes(self.rest) {
                if !within {
                    return;
                }
                within = false;
            } else if hidden && self.rest.starts_with(b"-->") {
                (hidden, within) = (false, false);
            } else if hidden && !within {
                within = self.rest.starts_with(b"<") && begins(&self.rest[1..], name);
            } else if is_script && !hidden && self.rest.starts_with(b"<!--") {
                hidden = true;
                // Its hyphens may be those that end it.
                self.skip(1);
            }
            self.skip(1);
        }
    }

    /// The rest of a tag: its name, and the attribute's value where it has
    /// one. An attribute given twice is its first. None where the page ends
    /// within the tag, which is then no tag.
    fn tag(&mut self) -> Option<(&'p [u8], Option<&'p [u8]>)> {
        let name = self.take_until(|byte| is_space(byte) || matches!(byte, b'/' | b'>'));
        let mut found = None;
        loop {
            self.skip_space();
            match self.rest.first()? {
                b'>' => {
                    self.skip(1);
                    return Some((name, found));
                }
                b'/' => self.skip(1),
                _ => {
                    let (name, value) = self.attribute()?;
                    if name.eq_ignore_ascii_case(ATTRIBUTE.as_bytes()) {
                        found = found.or(Some(value));
                    }
                }
            }
        }
    }

    /// One attribute, and what it holds: nothing where it is not given.
    fn attribute(&mut self) -> Option<(&'p [u8], &'p [u8])> {
        let whole = self.rest;
        // An `=` with no name before it is the name's first letter.
        self.skip(1);
        self.take_until(|byte| is_space(byte) || matches!(byte, b'/' | b'>' | b'='));
        let name = &whole[..whole.len() - self.rest.len()];
        self.skip_space();
        if self.rest.first()? != &b'=' {
            return Some((name, &[]));
        }
        self.skip(1);
        self.skip_space();
        let value = match self.rest.first()? {
            quote @ (b'"' | b'\'') => {
                self.skip(1);
                let value = self.take_until(|byte| byte == *quote);
                self.rest.first()?;
                self.skip(1);
                value
            }
            b'>' => &[],
            _ => self.take_until(|byte| is_space(byte) || byte == b'>'),
        };
        Some((name, value))
    }
}
