// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the identity documents are written in: closed records, homes and
//! directory addresses, each in the one spelling it is signed in.

use std::borrow::Cow;
use std::fmt;

use crate::b64;
use crate::jcs;
use crate::json::{MAX_SAFE_INTEGER, Members, Value};

/// Why a document is none of its protocol's. A field is named and its value
/// never is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Invalid {
    UnknownField(String),
    MissingField(&'static str),
    InvalidField(Cow<'static, str>),
    WrongProtocol,
    TooLarge,
    /// An entry of a kind there is none of.
    UnknownKind(String),
}

impl Invalid {
    pub(crate) const fn field(name: &'static str) -> Self {
        Self::InvalidField(Cow::Borrowed(name))
    }

    pub const fn name(&self) -> &'static str {
        match self {
            Self::UnknownField(_) => "unknown_field",
            Self::MissingField(_) => "missing_field",
            Self::InvalidField(_) => "invalid_field",
            Self::WrongProtocol => "wrong_protocol",
            Self::TooLarge => "too_large",
            Self::UnknownKind(_) => "unknown_kind",
        }
    }
}

impl fmt::Display for Invalid {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownField(name) => write!(f, "{name} is no field of it"),
            Self::MissingField(name) => write!(f, "{name} is missing"),
            Self::InvalidField(name) => write!(f, "{name} is not what it may be"),
            Self::WrongProtocol => f.write_str("it is another protocol's"),
            Self::TooLarge => f.write_str("it is too large"),
            Self::UnknownKind(name) => write!(f, "{name} is no kind of entry"),
        }
    }
}

impl std::error::Error for Invalid {}

/// The members of a closed record.
#[derive(Clone, Copy)]
pub(crate) struct Fields<'a>(&'a Members);

impl<'a> Fields<'a> {
    /// `value`'s members, before any is held to the record. `what` names
    /// the whole document.
    pub(crate) fn of(value: &'a Value, what: &'static str) -> Result<Self, Invalid> {
        value.as_object().map(Self).ok_or(Invalid::field(what))
    }

    /// Whether the document is of `protocol`.
    pub(crate) fn protocol(self, protocol: &str) -> Result<(), Invalid> {
        match self.0.get("protocol") {
            None => Err(Invalid::MissingField("protocol")),
            Some(value) if value.as_text() == Some(protocol) => Ok(()),
            Some(_) => Err(Invalid::WrongProtocol),
        }
    }

    /// Holds the record to these members: each of `required`, any of
    /// `optional`, and no other.
    pub(crate) fn only(
        self,
        required: &[&'static str],
        optional: &[&'static str],
    ) -> Result<(), Invalid> {
        let known = |name: &&str| required.contains(name) || optional.contains(name);
        if let Some(name) = self.0.names().find(|name| !known(name)) {
            return Err(Invalid::UnknownField(name.to_owned()));
        }
        match required.iter().find(|name| !self.0.contains_key(name)) {
            Some(name) => Err(Invalid::MissingField(name)),
            None => Ok(()),
        }
    }

    pub(crate) fn get(self, name: &str) -> Option<&'a Value> {
        self.0.get(name)
    }

    pub(crate) fn need<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<T, Invalid> {
        self.get(name).and_then(read).ok_or(Invalid::field(name))
    }

    /// A field that may be left out. A `null` is no way to leave it out.
    pub(crate) fn may<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<Option<T>, Invalid> {
        self.get(name)
            .map(|value| read(value).ok_or(Invalid::field(name)))
            .transpose()
    }
}

/// The canonical form of a document someone else wrote. A number that has
/// none is said by the member that holds it.
pub(crate) fn canonical(value: &Value) -> Result<String, Invalid> {
    jcs::canonical(value).map_err(|_| {
        let holder = value.as_object().and_then(|members| {
            members
                .iter()
                .find(|(_, value)| jcs::canonical(value).is_err())
        });
        let name = holder.map_or(String::new(), |(name, _)| name.to_owned());
        Invalid::InvalidField(name.into())
    })
}

/// The canonical form of a document this module wrote, whose integers are
/// all within what one holds.
pub(crate) fn written(value: &Value) -> String {
    jcs::canonical(value).unwrap_or_default()
}

/// Milliseconds since the Unix epoch.
pub(crate) fn time(value: &Value) -> Option<u64> {
    value.as_integer()
}

pub(crate) fn number(value: u64) -> Value {
    Value::from(value.min(MAX_SAFE_INTEGER))
}

/// `N` bytes in unpadded base64url.
pub(crate) fn bytes<const N: usize>(value: &Value) -> Option<[u8; N]> {
    b64::decode_url(value.as_text()?)?.try_into().ok()
}

/// 1 to `max` bytes in unpadded base64url.
pub(crate) fn some_bytes(value: &Value, max: usize) -> Option<Vec<u8>> {
    b64::decode_url(value.as_text()?).filter(|bytes| (1..=max).contains(&bytes.len()))
}

pub(crate) fn encoded(bytes: &[u8]) -> Value {
    b64::encode_url(bytes).as_str().into()
}

/// Whether a person who is shown `text` sees what it says: it is not empty,
/// and holds no control character and none of Unicode's bidirectional
/// controls (UAX #9 §2), which have what is around them read in another
/// order than it is written.
pub fn is_shown(text: &str) -> bool {
    let hides = |c: char| {
        c.is_control()
            || matches!(
                c,
                '\u{61c}'
                    | '\u{200e}'
                    | '\u{200f}'
                    | '\u{202a}'..='\u{202e}'
                    | '\u{2066}'..='\u{2069}'
            )
    };
    !text.is_empty() && !text.contains(hides)
}

/// Text of 1 to `max` bytes that a person is shown.
pub(crate) fn text(value: &Value, max: usize) -> Option<String> {
    let text = value.as_text()?;
    (text.len() <= max && is_shown(text)).then(|| text.to_owned())
}

/// A lowercase host name: labels of 1 to 63 of `a-z0-9-` that neither begin
/// nor end with `-`, 253 characters at most.
pub(crate) fn is_host(text: &str) -> bool {
    let label = |label: &str| {
        (1..=63).contains(&label.len())
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    };
    text.len() <= 253 && text.split('.').all(label)
}

/// The scheme, host and rest of an http or https address whose port is
/// named only where it is not the scheme's own.
fn split(text: &str) -> Option<(&str, &str, &str)> {
    let (scheme, after) = text.split_once("://")?;
    let default = match scheme {
        "http" => 80,
        "https" => 443,
        _ => return None,
    };
    let (authority, rest) = after.split_at(after.find('/').unwrap_or(after.len()));
    let host = match authority.split_once(':') {
        None => authority,
        Some((host, port)) => {
            let number: u16 = port.parse().ok()?;
            let is_one = number.to_string() == port && number != 0;
            (is_one && number != default).then_some(host)?
        }
    };
    is_host(host).then_some((scheme, host, rest))
}

/// Where a home is reached: `https://` or `http://`, its host and, where it
/// is not the scheme's own, its port. One home has one spelling.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Home(String);

impl Home {
    pub fn parse(text: &str) -> Option<Self> {
        let (_, _, rest) = split(text)?;
        rest.is_empty().then(|| Self(text.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn host(&self) -> &str {
        split(&self.0).map_or("", |(_, host, _)| host)
    }

    pub(crate) fn read(value: &Value) -> Option<Self> {
        Self::parse(value.as_text()?)
    }
}

/// The most bytes an address spans.
const MAX_ADDRESS_BYTES: usize = 2_048;

/// An address on some home: its origin and a path that ends in no slash,
/// with no query and no fragment. An account's directory is one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Address(String);

impl Address {
    pub fn parse(text: &str) -> Option<Self> {
        let (_, _, path) = split(text)?;
        let held = path.is_empty() || path.split('/').skip(1).all(is_segment);
        (text.len() <= MAX_ADDRESS_BYTES && held).then(|| Self(text.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// The home the address is on, which is a passkey's origin there.
    pub fn home(&self) -> Home {
        let path = split(&self.0).map_or(0, |(_, _, path)| path.len());
        Home(self.0[..self.0.len() - path].to_owned())
    }

    pub(crate) fn read(value: &Value) -> Option<Self> {
        Self::parse(value.as_text()?)
    }
}

/// One segment of a path: RFC 3986's `pchar`s, of which there is one at
/// least.
fn is_segment(text: &str) -> bool {
    let mut bytes = text.bytes();
    while let Some(byte) = bytes.next() {
        let held = match byte {
            b'%' => {
                let mut digit = || bytes.next().is_some_and(|b| b.is_ascii_hexdigit());
                digit() && digit()
            }
            _ => byte.is_ascii_alphanumeric() || b"._~!$&'()*+,;=:@-".contains(&byte),
        };
        if !held {
            return false;
        }
    }
    !text.is_empty()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_home_has_one_spelling() {
        for text in [
            "https://cyfr.run",
            "http://localhost:4000",
            "https://a-b.example:444",
            "http://alice.example:443",
        ] {
            assert_eq!(Home::parse(text).unwrap().as_str(), text);
        }
        assert_eq!(
            Home::parse("http://alice.example:8080").unwrap().host(),
            "alice.example"
        );
        let long = format!("https://{}.example", "a".repeat(64));
        for text in [
            "https://cyfr.run/",
            "https://cyfr.run:443",
            "http://cyfr.run:80",
            "https://cyfr.run:0443",
            "https://cyfr.run:65536",
            "https://cyfr.run:",
            "https://CYFR.run",
            "HTTPS://cyfr.run",
            "https://-a.example",
            "https://a..example",
            "https://",
            "https://me@cyfr.run",
            "https://[::1]",
            "ftp://cyfr.run",
            "cyfr.run",
            &long,
        ] {
            assert_eq!(Home::parse(text), None, "{text}");
        }
    }

    /// `addresses.json`: whatever reads an address reads it so.
    #[test]
    fn an_address_is_read_as_every_side_reads_it() {
        let vectors = crate::testkit::vectors("addresses");
        for case in vectors.cases("addresses") {
            let (name, text) = (&case["name"], case["value"].as_str().unwrap());
            assert_eq!(Home::parse(text).is_some(), case["home"], "{name}");
            assert_eq!(Address::parse(text).is_some(), case["directory"], "{name}");
        }
    }

    #[test]
    fn a_text_is_shown_as_it_is_written() {
        let vectors = crate::testkit::vectors("sign_in");
        for (list, shown) in [("shown", true), ("not_shown", false)] {
            let texts = vectors.section("shown")[list].as_array().unwrap();
            assert!(texts.len() > 5);
            for text in texts {
                let text = text.as_str().unwrap();
                assert_eq!(is_shown(text), shown, "{text:?}");
            }
        }
        let of = |codes: std::ops::RangeInclusive<u32>| codes.filter_map(char::from_u32);
        let hidden = of(0..=0x1f)
            .chain(of(0x7f..=0x9f))
            .chain(['\u{61c}', '\u{200e}', '\u{200f}'])
            .chain(of(0x202a..=0x202e))
            .chain(of(0x2066..=0x2069));
        for hidden in hidden {
            let text = format!("pay{hidden}alice");
            assert!(!is_shown(&text), "{text:?}");
            assert_eq!(super::text(&text.as_str().into(), 64), None, "{text:?}");
        }
        assert!(!is_shown(""));
        assert_eq!(text(&"abc".into(), 2), None);
    }

    #[test]
    fn an_address_is_a_home_and_a_path() {
        let address = Address::parse("https://cyfr.run:444/a/b%2Fc").unwrap();
        assert_eq!(address.home().as_str(), "https://cyfr.run:444");
        for text in [
            "https://cyfr.run/",
            "https://cyfr.run/a/",
            "https://cyfr.run//a",
            "https://cyfr.run/a?b",
            "https://cyfr.run/a#b",
            "https://cyfr.run/%2",
            "https://cyfr.run/%zz",
            "https://cyfr.run/é",
        ] {
            assert_eq!(Address::parse(text), None, "{text}");
        }
        let long = format!("https://cyfr.run/{}", "a".repeat(MAX_ADDRESS_BYTES));
        assert_eq!(Address::parse(&long), None);
    }
}
