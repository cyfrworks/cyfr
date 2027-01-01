// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The way to a home by its private link, which `cyfr-dial` opens.
//!
//! The host reads of a link what a person may have cut off, what lets them in,
//! and whether this app is too old for it. Where the link leads is `cyfr-dial`'s
//! to say (`Homes::led`): what it names inside is written in a form of the
//! tunnel's own.
//!
//! Who has the link may knock at its home, and who has the key is taken there
//! for this installation. Neither is written in any word that is printed.

use std::fmt;

use prima::device::wire::Admission;
use prima::digest::encode_hex;
use zeroize::Zeroizing;

use crate::outside::Draw;

/// What every link begins with, whatever its version.
const SCHEME: &str = "cyfr://link/";
/// The version this app reads.
const VERSION: &str = "1";
/// The most characters of a link: one is a few hundred.
const MAX_LINK_CHARS: usize = 4_096;

/// Why a text is no link that is gone by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoLink {
    /// It is for an app that is newer than this one.
    Newer,
    /// It is not a whole link.
    Broken,
}

/// A home's link, without what lets a person in.
#[derive(Clone, PartialEq, Eq)]
pub struct Link(Zeroizing<String>);

impl fmt::Debug for Link {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a private link")
    }
}

impl Link {
    /// Whether `text` is meant to be one, whole or not.
    pub(crate) fn is_meant(text: &str) -> bool {
        let scheme = text.split(':').next().unwrap_or_default();
        scheme.len() < text.len() && scheme.eq_ignore_ascii_case("cyfr")
    }

    /// The link `text` is, and the word that lets its person in, where it has
    /// one.
    pub fn read(text: &str) -> Result<(Self, Option<Admission>), NoLink> {
        let rest = text.strip_prefix(SCHEME).ok_or(NoLink::Broken)?;
        let (version, rest) = rest.split_once('/').ok_or(NoLink::Broken)?;
        let is_version = !version.starts_with('0') && are_digits(version);
        if !is_version {
            return Err(NoLink::Broken);
        }
        if version != VERSION {
            return Err(NoLink::Newer);
        }
        let (way, word) = match rest.split_once('#') {
            Some((way, word)) => (way, Some(word)),
            None => (rest, None),
        };
        let mut parts = way.split('/');
        let (port, address) = (parts.next(), parts.next());
        let (port, address) = port.zip(address).ok_or(NoLink::Broken)?;
        let admission = match (parts.next(), word) {
            (None, None) => None,
            (Some("setup"), Some(token)) => Admission::setup(token),
            (Some("invite"), Some(code)) => Admission::invitation(code),
            _ => return Err(NoLink::Broken),
        };
        let is_whole = parts.next().is_none()
            && admission.is_some() == word.is_some()
            && text.len() <= MAX_LINK_CHARS
            && is_port(port)
            && is_address(address);
        let link = Self(Zeroizing::new(format!(
            "{SCHEME}{VERSION}/{port}/{address}"
        )));
        is_whole.then_some((link, admission)).ok_or(NoLink::Broken)
    }

    /// The link alone, as it is kept.
    pub(crate) fn plain(text: &str) -> Option<Self> {
        match Self::read(text) {
            Ok((link, None)) => Some(link),
            Ok((_, Some(_))) | Err(_) => None,
        }
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

fn are_digits(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit())
}

fn is_port(text: &str) -> bool {
    !text.starts_with('0') && are_digits(text) && text.parse::<u16>().is_ok()
}

/// Whether `text` may be an address of the tunnel's. What is in it is the
/// tunnel's to read.
fn is_address(text: &str) -> bool {
    let is_one = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_');
    let rest = text.strip_prefix("tc");
    rest.is_some_and(|rest| !rest.is_empty() && rest.bytes().all(is_one))
}

/// The key of the tunnel that this installation has at one home, for one
/// account. A home knows by it who comes by its link, before anything is said.
#[derive(Clone, PartialEq, Eq)]
pub struct TunnelKey(Zeroizing<String>);

impl fmt::Debug for TunnelKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a tunnel's key")
    }
}

impl TunnelKey {
    pub(crate) fn draw(draw: &dyn Draw) -> Self {
        let bytes = Zeroizing::new(draw.bytes::<32>());
        Self(Zeroizing::new(encode_hex(&*bytes)))
    }

    /// The key that 64 lowercase hexadecimal digits are.
    pub(crate) fn parse(text: &str) -> Option<Self> {
        let is_one = |byte: u8| matches!(byte, b'0'..=b'9' | b'a'..=b'f');
        let is_key = text.len() == 64 && text.bytes().all(is_one);
        is_key.then(|| Self(Zeroizing::new(text.to_owned())))
    }

    /// Its 64 digits.
    pub fn hex(&self) -> &str {
        &self.0
    }
}

/// By what a home is reached that is gone to by its link.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ByLink {
    pub link: Link,
    pub key: TunnelKey,
}

/// Why nobody was led anywhere by a link that reads as one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unled {
    No(NoLink),
    /// It goes through a relay that this app does not go to.
    Relay,
    /// `cyfr-dial` did not start, or said nothing that is its to say.
    NotStarted,
}

#[cfg(test)]
mod tests {
    use prima::testkit::vectors;

    use super::*;

    /// What is left out of the vectors' refusals is in the address, which
    /// `cyfr-dial` reads.
    const ITS_TO_READ: [&str; 3] = [
        "an address that names its relay region by number",
        "an address with no pre-shared key",
        "an address cut short",
    ];

    #[test]
    fn a_link_is_read_as_the_link_service_writes_it() {
        let vectors = vectors("link");
        for case in vectors.cases("links") {
            let text = case["text"].as_str().unwrap();
            let (link, admission) = Link::read(text).unwrap_or_else(|why| panic!("{why:?} {case}"));
            let role = match &admission {
                None => "",
                Some(Admission::Setup(_)) => "setup",
                Some(Admission::Invitation(_)) => "invite",
            };
            assert_eq!(role, case["role"].as_str().unwrap_or_default(), "{case}");
            let plain = text.split("/setup#").next().unwrap();
            let plain = plain.split("/invite#").next().unwrap();
            assert_eq!(link.as_str(), plain);
            assert_eq!(Link::plain(plain), Some(link));
            assert_eq!(Link::plain(text).is_some(), admission.is_none());
        }
        let mut left = Vec::new();
        for case in vectors.cases("link_refusals") {
            let text = case["text"].as_str().unwrap();
            let why = case["why"].as_str().unwrap();
            match Link::read(text) {
                Ok(_) => left.push(why),
                Err(NoLink::Newer) => assert!(case["newer"] == true, "{why}"),
                Err(NoLink::Broken) => assert!(case["newer"] == false, "{why}"),
            }
        }
        assert_eq!(left, ITS_TO_READ);
    }

    #[test]
    fn neither_a_link_nor_its_key_is_printed() {
        struct Ones;
        impl Draw for Ones {
            fn fill(&self, bytes: &mut [u8]) {
                bytes.fill(0x1f);
            }
        }
        let case = &vectors("link").cases("links")[0];
        let link = Link::plain(case["text"].as_str().unwrap()).unwrap();
        let key = TunnelKey::draw(&Ones);
        assert_eq!(key.hex(), "1f".repeat(32));
        assert_eq!(TunnelKey::parse(key.hex()), Some(key.clone()));
        for other in ["1F".repeat(32), "1f".repeat(31), "1g".repeat(32)] {
            assert_eq!(TunnelKey::parse(&other), None);
        }
        let printed = format!("{:?}", ByLink { link, key });
        assert!(
            !printed.contains("1f1f") && !printed.contains("tc"),
            "{printed}"
        );
    }
}
