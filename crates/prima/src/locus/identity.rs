// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who a home takes for its Locus (`locus_homes.json`). Each Locus draws a
//! key once, for itself, and says its public half in a file that whoever runs
//! the machine shows the home. The home takes the certificate of nobody else,
//! and its teller, which is shown the same file, seals a credential's value to
//! nobody that one of these keys does not vouch for (`recipient`).

use std::collections::BTreeMap;

use serde::Deserialize;

use crate::b64;
use crate::{jcs, json};

/// The version of the file.
const VERSION: u64 = 1;
/// How many Loci a home may have.
const MAX_LOCI: usize = 64;
/// The most bytes the file spans.
pub const MAX_BYTES: usize = 64 * 1024;

/// What an Ed25519 key's subject public key info begins with (RFC 8410), its
/// 32 bytes after it.
const SPKI: [u8; 12] = [
    0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00,
];

/// The Loci a home takes for its own, each by its name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Identities(BTreeMap<String, [u8; 32]>);

/// Text that names no Locus, or not as the file does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unread;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Said {
    v: u64,
    loci: BTreeMap<String, Locus>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Locus {
    tls_key: String,
}

/// `loc_` and 1 to 64 lowercase letters, digits, `_` and `-`.
fn is_name(text: &str) -> bool {
    let of = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-');
    text.strip_prefix("loc_")
        .is_some_and(|rest| (1..=64).contains(&rest.len()) && rest.bytes().all(of))
}

impl Identities {
    pub fn read(text: &[u8]) -> Result<Self, Unread> {
        // It is written one way, in its canonical form, which names nothing
        // twice.
        let canonical = json::read(text)
            .ok()
            .and_then(|it| jcs::canonical(&it).ok());
        canonical.filter(|it| it.as_bytes() == text).ok_or(Unread)?;
        let said: Said = serde_json::from_slice(text).map_err(|_| Unread)?;
        if said.v != VERSION || !(1..=MAX_LOCI).contains(&said.loci.len()) {
            return Err(Unread);
        }
        let key = |(name, locus): (String, Locus)| {
            let key = b64::decode_url(&locus.tls_key).filter(|_| is_name(&name))?;
            Some((name, key.try_into().ok()?))
        };
        let loci = said.loci.into_iter().map(key);
        loci.collect::<Option<_>>().map(Self).ok_or(Unread)
    }

    /// The name of the Locus whose certificate's subject public key info
    /// this is.
    pub fn whose(&self, spki: &[u8]) -> Option<&str> {
        let key = spki.strip_prefix(&SPKI)?;
        let its = self.0.iter().find(|(_, its)| its.as_slice() == key);
        its.map(|(name, _)| name.as_str())
    }

    /// Each Locus's name and its Ed25519 public key.
    pub fn keys(&self) -> impl Iterator<Item = (&str, &[u8; 32])> {
        self.0.iter().map(|(name, key)| (name.as_str(), key))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::digest::encode_hex;
    use crate::locus::worker::Root;
    use crate::mac::key_from_hex;
    use crate::testkit::{hex, text, unhex, vectors};
    use crate::{Secret, locus::worker::WorkerKey};

    #[test]
    fn locus_homes() {
        let vectors = vectors("locus_homes");
        // Homes' own files are the keeper's to read, and whoever makes a
        // home's to write. What a role is certified by is `cyfrd`'s to take, who
        // speaks TLS.
        let others = [
            "homes",
            "homes_refused",
            "role_key",
            "certificates",
            "certificates_refused",
        ];
        vectors.assert_sections(&["keys", "identity", "public", "public_refused"], &others);
        for case in vectors.cases("public") {
            let read = Identities::read(text(&case["text"]).as_bytes()).unwrap();
            let loci = case["loci"].as_object().unwrap();
            let read: BTreeMap<_, _> = read.keys().map(|(name, key)| (name, hex(key))).collect();
            assert_eq!(read.len(), loci.len());
            for (name, key) in loci {
                assert_eq!(read[name.as_str()], text(key), "{}", case["why"]);
            }
        }
        for case in vectors.cases("public_refused") {
            let read = Identities::read(text(&case["text"]).as_bytes());
            assert_eq!(read, Err(Unread), "{}", case["why"]);
        }

        let its = vectors.section("identity");
        let one = text(&vectors.cases("public")[0]["text"]);
        let one = Identities::read(one.as_bytes()).unwrap();
        let spki = unhex(&its["spki_hex"]);
        assert_eq!(one.whose(&spki), its["name"].as_str());
        // Another key, and the same one said to be of another kind.
        for at in [spki.len() - 1, 8] {
            let mut other = spki.clone();
            other[at] ^= 1;
            assert_eq!(one.whose(&other), None);
        }
        assert_eq!(one.whose(&spki[..spki.len() - 1]), None);
    }

    #[test]
    fn the_key_a_locus_is_given_is_the_one_its_home_derives() {
        let keys = vectors("locus_homes").section("keys");
        let secret = Secret::new(text(&keys["secret_hex"]).to_owned());
        let root = Root::new(key_from_hex(&secret).unwrap());
        let worker = root.worker_key(text(&keys["service"])).unwrap();
        let given: [u8; 32] = unhex(&keys["worker_hex"]).try_into().unwrap();
        let given = WorkerKey::given(Secret::new(given));
        assert!(worker.dispatch_seal().eq_ct(&given.dispatch_seal()));
        let of = |key: crate::mac::Key| encode_hex(key.expose_secret());
        assert_eq!(of(root.builds_key()), text(&keys["builds_hex"]));
        assert_eq!(of(root.backends_key()), text(&keys["backends_hex"]));
    }
}
