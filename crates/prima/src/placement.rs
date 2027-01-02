// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where in a request a credential goes. It is part of what a secret is
//! sealed for (`teller::Binding`), as where the request goes is (`dest`):
//! whoever builds a request chooses neither.

use std::fmt;

use serde::{Deserialize, Serialize};

use crate::dest::PathPrefix;
use crate::locus::host_api::{is_header_name, is_header_value};
use crate::net;
use crate::teller::CredentialKind;

/// The longest a placement is spelled.
pub const MAX_PLACEMENT_BYTES: usize = 512;

/// What the member of a socket's first message is said between, before the
/// header. No header's name has a space in it.
const SOCKET: (&str, &str) = ("socket ", " + ");

/// The one header beside those of `net` that the teller says itself, in every
/// request.
const THE_TELLERS: &str = "accept-encoding";

/// The one place of a request that a credential goes in, spelled as its
/// person reads it, with `{}` for the credential:
///
/// | In | Spelled |
/// |---|---|
/// | A header, whose name is in lower case | `authorization: Bearer {}` |
/// | A member of the query | `?key={}` |
/// | What the path begins with | `/bot{}` |
///
/// A chat's token that goes in a header may open a socket too, where it is the
/// whole of one member of the first message. Which one is said before the
/// header, as a pointer: `socket /d/token + authorization: Bot {}`.
///
/// Each has one spelling, so that two are the same place where they are the
/// same text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct Placement(String);

/// A placement in its parts: what the place is called, and what is before
/// the credential in it and after it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Place<'a> {
    Header {
        name: &'a str,
        around: (&'a str, &'a str),
    },
    Query {
        name: &'a str,
        around: (&'a str, &'a str),
    },
    /// The request's own path comes after it.
    Path { around: (&'a str, &'a str) },
}

/// Text that says no one place, or says it another way than the one it is
/// spelled in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidPlacement;

impl fmt::Display for InvalidPlacement {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(
            "a placement is one header, ?query= or /path, with {} exactly once, \
             and `socket /member + ` before the header of a token that opens one",
        )
    }
}

impl std::error::Error for InvalidPlacement {}

/// The characters that are the same in a query escaped and not, which is what
/// a member's name is made of.
fn is_unreserved(text: &str) -> bool {
    let unreserved = |b: u8| b.is_ascii_alphanumeric() || b"-._~".contains(&b);
    !text.is_empty() && text.bytes().all(unreserved)
}

/// The member of a socket's first message that `text` begins with, and the
/// header after it.
fn in_a_socket(text: &str) -> Option<(&str, &str)> {
    text.strip_prefix(SOCKET.0)?.split_once(SOCKET.1)
}

/// Whether `text` points to a member of an object, by names that no pointer
/// escapes.
fn is_member(text: &str) -> bool {
    let inner = |b: u8| b.is_ascii_alphanumeric() || b"-_".contains(&b);
    let is_name = |name: &str| !name.is_empty() && name.bytes().all(inner);
    text.strip_prefix('/')
        .is_some_and(|names| names.split('/').all(is_name))
}

/// The parts of `text`, wherever it says a place at all.
fn parts(text: &str) -> Option<Place<'_>> {
    if let Some((member, header)) = in_a_socket(text) {
        let place = parts(header).filter(|_| in_a_socket(header).is_none())?;
        return (is_member(member) && matches!(place, Place::Header { .. })).then_some(place);
    }
    if text.starts_with('/') {
        let around = text.split_once("{}")?;
        return Some(Place::Path { around });
    }
    let (name, value, is_query) = match text.strip_prefix('?') {
        Some(member) => {
            let (name, value) = member.split_once('=')?;
            (name, value, true)
        }
        None => {
            let (name, value) = text.split_once(": ")?;
            (name, value, false)
        }
    };
    let around = value.split_once("{}")?;
    Some(if is_query {
        Place::Query { name, around }
    } else {
        Place::Header { name, around }
    })
}

impl Placement {
    pub fn parse(text: &str) -> Result<Self, InvalidPlacement> {
        let is_one = text.len() <= MAX_PLACEMENT_BYTES
            && text.matches("{}").count() == 1
            && text.bytes().all(|b| matches!(b, 0x20..=0x7e));
        let is_spelled = match parts(text).ok_or(InvalidPlacement)? {
            Place::Header { name, around } => {
                let is_lower = !name.bytes().any(|b| b.is_ascii_uppercase());
                let value = [around.0, "{}", around.1].concat();
                is_header_name(name)
                    && is_lower
                    && !net::is_framing_or_override(name)
                    && !net::asks_for_a_part(name)
                    && name != THE_TELLERS
                    && is_header_value(&value)
                    && value.trim() == value
            }
            // What would end the member or the query is not hidden in it:
            // it goes out escaped, and would be read as if it did not.
            Place::Query {
                name,
                around: (before, after),
            } => is_unreserved(name) && ![before, after].concat().contains(['&', ';', '#']),
            // With a credential in it, it is one of the prefixes that a
            // destination has.
            Place::Path {
                around: (before, after),
            } => PathPrefix::parse(&[before, "x", after].concat())
                .is_ok_and(|path| path.to_string().len() + 1 == text.len()),
        };
        (is_one && is_spelled)
            .then(|| Self(text.to_owned()))
            .ok_or(InvalidPlacement)
    }

    /// In the header `name`, whatever case that is written in, as `template`
    /// says it with `{}` in it.
    pub fn header(name: &str, template: &str) -> Result<Self, InvalidPlacement> {
        let name = name.to_ascii_lowercase();
        let placement = Self::parse(&format!("{name}: {template}"))?;
        let is_it = matches!(placement.place(), Place::Header { name: it, .. } if it == name);
        is_it.then_some(placement).ok_or(InvalidPlacement)
    }

    /// In the query's member `name`, as `template` says it with `{}` in it.
    pub fn query(name: &str, template: &str) -> Result<Self, InvalidPlacement> {
        let placement = Self::parse(&format!("?{name}={template}"))?;
        let is_it = matches!(placement.place(), Place::Query { name: it, .. } if it == name);
        is_it.then_some(placement).ok_or(InvalidPlacement)
    }

    /// The placement this source names.
    ///
    /// # Panics
    ///
    /// Where `text` is none.
    pub fn declared(text: &'static str) -> Self {
        Self::parse(text).expect("the source names a placement")
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// Whether it is in a header, and so in no address.
    pub fn is_header(&self) -> bool {
        matches!(self.place(), Place::Header { .. })
    }

    pub fn place(&self) -> Place<'_> {
        // `parse` made it, and lets nothing through that has no parts.
        parts(&self.0).unwrap_or(Place::Path { around: ("", "") })
    }

    /// The member of a socket's first message that the credential is the
    /// whole of, as a pointer, where it opens one.
    pub fn in_a_socket(&self) -> Option<&str> {
        in_a_socket(&self.0).map(|(member, _)| member)
    }

    /// Whether a credential of `kind` may be placed here: a chat's token
    /// alone in a path or in a socket, and a client's secret, a signing
    /// secret or a bundle nowhere. A place says nothing of which field of a
    /// bundle it is for.
    pub fn takes(&self, kind: CredentialKind) -> bool {
        match kind {
            CredentialKind::OauthClient | CredentialKind::Signing | CredentialKind::Bundle => false,
            CredentialKind::Chat => true,
            CredentialKind::ApiKey | CredentialKind::Oauth | CredentialKind::Registry => {
                !matches!(self.place(), Place::Path { .. }) && self.in_a_socket().is_none()
            }
        }
    }

    /// Whether a request with these `headers` and this `query` already says
    /// something in this place, so that whoever reads it might take that for
    /// the credential, or the credential for that.
    pub fn is_filled<'a>(
        &self,
        mut headers: impl Iterator<Item = &'a str>,
        query: Option<&str>,
    ) -> bool {
        match self.place() {
            Place::Header { name, .. } => headers.any(|own| own.eq_ignore_ascii_case(name)),
            Place::Query { name, .. } => query.is_some_and(|query| has_member(query, name)),
            // What the request says comes after it.
            Place::Path { .. } => false,
        }
    }
}

impl fmt::Display for Placement {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl TryFrom<String> for Placement {
    type Error = InvalidPlacement;

    fn try_from(text: String) -> Result<Self, InvalidPlacement> {
        Self::parse(&text)
    }
}

impl From<Placement> for String {
    fn from(placement: Placement) -> Self {
        placement.0
    }
}

/// The name one member of a query has as whoever reads it may read it:
/// decoded, and without case or the space around it. None where it does not
/// decode.
fn member_name(member: &str) -> Option<String> {
    let name = member.split('=').next()?;
    let mut bytes = Vec::with_capacity(name.len());
    let mut rest = name.bytes();
    while let Some(byte) = rest.next() {
        bytes.push(match byte {
            b'+' => b' ',
            b'%' => {
                let mut digit = || char::from(rest.next()?).to_digit(16);
                let (high, low) = (digit()?, digit()?);
                u8::try_from(high * 16 + low).ok()?
            }
            byte => byte,
        });
    }
    Some(String::from_utf8(bytes).ok()?.trim().to_lowercase())
}

/// Whether `query` has a member that may be read as `name`: in any case,
/// encoded or not, once or often, or as a list of that name. One that cannot
/// be read may be it.
fn has_member(query: &str, name: &str) -> bool {
    let name = name.to_lowercase();
    query.split(['&', ';']).any(|member| {
        member_name(member).is_none_or(|own| {
            let list = own.split('[').next().unwrap_or_default().trim_end();
            own == name || list == name
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{text, vectors};

    fn placement(text: &str) -> Placement {
        Placement::parse(text).unwrap()
    }

    #[test]
    fn a_place_has_one_spelling() {
        for (text, place) in [
            (
                "authorization: Bearer {}",
                Place::Header {
                    name: "authorization",
                    around: ("Bearer ", ""),
                },
            ),
            (
                "x-api-key: {}",
                Place::Header {
                    name: "x-api-key",
                    around: ("", ""),
                },
            ),
            (
                "?key={}",
                Place::Query {
                    name: "key",
                    around: ("", ""),
                },
            ),
            (
                "?auth=user:{}",
                Place::Query {
                    name: "auth",
                    around: ("user:", ""),
                },
            ),
            (
                "/bot{}",
                Place::Path {
                    around: ("/bot", ""),
                },
            ),
            (
                "socket /d/token + authorization: Bot {}",
                Place::Header {
                    name: "authorization",
                    around: ("Bot ", ""),
                },
            ),
        ] {
            let placement = placement(text);
            assert_eq!(placement.place(), place);
            assert_eq!(placement.to_string(), text);
            let said = serde_json::to_string(&placement).unwrap();
            assert_eq!(said, format!("{text:?}"));
            let read: Placement = serde_json::from_str(&said).unwrap();
            assert_eq!(read, placement);
        }
    }

    #[test]
    fn placements() {
        let vectors = vectors("placements");
        // What a person types is the kernel's to spell.
        vectors.assert_sections(&["cases", "refused"], &["typed"]);
        for case in vectors.cases("cases") {
            let read = Placement::parse(text(&case["placement"]));
            let place = read.as_ref().ok().map(|it| match it.place() {
                Place::Header { .. } => "header",
                Place::Query { .. } => "query",
                Place::Path { .. } => "path",
            });
            assert_eq!(place, case["in"].as_str(), "{case}");
            let member = read.as_ref().ok().and_then(Placement::in_a_socket);
            assert_eq!(member, case["socket"].as_str(), "{case}");
        }
        for case in vectors.cases("refused") {
            let read = Placement::parse(text(&case["placement"]));
            assert_eq!(read, Err(InvalidPlacement), "{case}");
        }
    }

    #[test]
    fn a_name_and_a_template_say_one_place_or_none() {
        assert_eq!(
            Placement::header("Authorization", "Bearer {}"),
            Ok(placement("authorization: Bearer {}"))
        );
        assert_eq!(Placement::query("Key", "{}"), Ok(placement("?Key={}")));
        // What is written as the name is the name, and no other place.
        for (name, template) in [
            ("x: y", "{}"),
            ("?key=", "{}"),
            ("/bot", "{}"),
            ("", "{}"),
            ("socket /x + x", "{}"),
        ] {
            assert!(Placement::header(name, template).is_err(), "{name}");
        }
        for (name, template) in [("a=b", "{}"), ("", "{}"), ("key", "x")] {
            assert!(Placement::query(name, template).is_err(), "{name}");
        }
    }

    #[test]
    fn a_path_and_a_socket_take_a_chat_token_alone() {
        let (path, header) = (placement("/bot{}"), placement("authorization: Bearer {}"));
        let query = placement("?key={}");
        let socket = placement("socket /d/token + authorization: Bot {}");
        for place in [&path, &socket] {
            assert!(place.takes(CredentialKind::Chat));
        }
        for kind in [
            CredentialKind::ApiKey,
            CredentialKind::Oauth,
            CredentialKind::Registry,
        ] {
            assert!(!path.takes(kind) && header.takes(kind) && query.takes(kind));
            assert!(!socket.takes(kind));
        }
        for kind in [
            CredentialKind::Signing,
            CredentialKind::OauthClient,
            CredentialKind::Bundle,
        ] {
            let places = [&path, &header, &query, &socket];
            assert!(!places.iter().any(|it| it.takes(kind)));
        }
    }

    #[test]
    fn a_request_that_fills_the_place_itself_is_found_however_it_spells_it() {
        let none = || std::iter::empty();
        let header = placement("x-goog-api-key: {}");
        assert!(header.is_filled(["accept", "X-Goog-Api-Key"].into_iter(), None));
        assert!(!header.is_filled(["accept"].into_iter(), Some("x-goog-api-key=a")));
        let query = placement("?key={}");
        for own in [
            "key",
            "key=",
            "a=1&key=2",
            "a;KEY=2",
            "%6b%65%79=1",
            "%4Bey=1",
            "+key+=1",
            "key[]=1",
            "key[a]=1",
            "%6bey%5B0%5D=1",
            // Nobody can say what these are read as.
            "a%=1",
            "a%4=1",
            "a%zz=1",
            "%ff=1",
            "a%+1=1",
        ] {
            assert!(query.is_filled(none(), Some(own)), "{own}");
        }
        for other in [
            "", "a=key", "keys=1", "akey=1", "a=%", "a[key]=1", "k%20ey=1",
        ] {
            assert!(!query.is_filled(none(), Some(other)), "{other}");
        }
        assert!(!query.is_filled(["key"].into_iter(), None));
        assert!(!placement("/bot{}").is_filled(["bot"].into_iter(), Some("bot=1")));
    }
}
