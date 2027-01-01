// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The way to a home by its private link, which `cyfr-dial` opens.
//!
//! A link says which home it leads to, by that home's lasting key
//! (`prima::link`), and by which address that is called. By which tunnel key
//! this installation comes there `cyfr-dial` says (`Homes::led`), since it has
//! the tunnel: the device signs that with whatever lets it in.
//!
//! Who has the link may knock at its home, and who has the key is taken there
//! for this installation. Neither is written in any word that is printed.

use std::fmt;

use prima::digest::encode_hex;
use prima::identity::grammar::Home;
use prima::link::{PeerKey, PlainLink};
use zeroize::Zeroizing;

use crate::outside::Draw;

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
    pub link: PlainLink,
    pub key: TunnelKey,
    /// The public half of `key`, by which the home sees who comes.
    pub own: PeerKey,
}

/// The address that the home of `link` has by it.
pub(crate) fn home_of(link: &PlainLink) -> Home {
    Home::parse(&link.home()).expect("a private name is a home's")
}

/// Why `cyfr-dial` opens no way by a link that reads as one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unled {
    /// It is for an app that is newer than this one.
    Newer,
    /// What it says of the tunnel does not read.
    Broken,
    /// It goes through a relay that this app does not go to.
    Relay,
    /// `cyfr-dial` did not start, or said nothing that is its to say.
    NotStarted,
}

#[cfg(test)]
mod tests {
    use prima::testkit::{text, vectors};

    use super::*;

    #[test]
    fn neither_a_link_nor_its_key_is_printed() {
        struct Ones;
        impl Draw for Ones {
            fn fill(&self, bytes: &mut [u8]) {
                bytes.fill(0x1f);
            }
        }
        let vectors = vectors("link");
        let case = &vectors.cases("links")[0];
        let link = PlainLink::parse(text(&case["text"])).unwrap();
        assert_eq!(home_of(&link).as_str(), text(&case["home"]));
        let key = TunnelKey::draw(&Ones);
        assert_eq!(key.hex(), "1f".repeat(32));
        assert_eq!(TunnelKey::parse(key.hex()), Some(key.clone()));
        for other in ["1F".repeat(32), "1f".repeat(31), "1g".repeat(32)] {
            assert_eq!(TunnelKey::parse(&other), None);
        }
        let own = PeerKey::parse(text(&case["public"])).unwrap();
        let printed = format!("{:?}", ByLink { link, key, own });
        assert!(
            !printed.contains("1f1f") && !printed.contains("tc"),
            "{printed}"
        );
    }
}
