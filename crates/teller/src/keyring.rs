// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's keys: the master key every envelope is wrapped under, and the
//! key pair browsers seal new secrets to. They are made once, for a folder
//! that was never used, and never leave this process.

use std::collections::BTreeMap;

use hpke::kem::DhP256HkdfSha256;
use hpke::{Deserializable as _, Kem, Serializable as _};
use prima::b64;
use prima::teller::IntakeKey;
use prima::{Secret, mac};
use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};
use zeroize::Zeroizing;

use crate::folder::Folder;

const FILE: &str = "keyring.json";

/// The label a new home's master key has.
const FIRST_LABEL: &str = "k1";

/// The bytes of a public key's digest its name is made of.
const KID_BYTES: usize = 9;

/// More than the file's text takes, so that writing it moves no buffer.
const FILE_ROOM: usize = 4096;

pub(crate) type IntakePrivate = <DhP256HkdfSha256 as Kem>::PrivateKey;

pub(crate) struct Keyring {
    /// The label new envelopes are wrapped under.
    primary: String,
    keys: BTreeMap<String, mac::Key>,
    intake: Intake,
}

/// The key pair new secrets are sealed to.
pub(crate) struct Intake {
    pub(crate) kid: String,
    pub(crate) private: IntakePrivate,
}

/// The file: every key 32 bytes in unpadded base64url. It borrows, so that
/// reading it copies no key.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored<'a> {
    primary: &'a str,
    #[serde(borrow)]
    keys: BTreeMap<&'a str, &'a str>,
    #[serde(borrow)]
    intake: BTreeMap<&'a str, &'a str>,
}

/// Why there is no keyring to use. None of them says what the file holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NoKeyring {
    /// The folder served an opening before, and its keys are gone.
    Lost,
    /// The file is none this teller writes.
    Unreadable,
    Io,
}

/// Fresh random bytes from the system.
pub(crate) fn random<const N: usize>() -> Zeroizing<[u8; N]> {
    let mut bytes = Zeroizing::new([0; N]);
    getrandom::fill(bytes.as_mut_slice()).expect("the system has random bytes to give");
    bytes
}

fn key(text: &str) -> Option<mac::Key> {
    let bytes = Zeroizing::new(b64::decode_url(text)?);
    <[u8; 32]>::try_from(bytes.as_slice()).ok().map(Secret::new)
}

impl Intake {
    fn new(private: IntakePrivate) -> Self {
        let digest = Sha256::digest(Self::point(&private));
        Self {
            kid: b64::encode_url(&digest[..KID_BYTES]),
            private,
        }
    }

    /// The public half: the uncompressed point.
    fn point(private: &IntakePrivate) -> Vec<u8> {
        DhP256HkdfSha256::sk_to_pk(private).to_bytes().to_vec()
    }

    pub(crate) fn public(&self) -> IntakeKey {
        IntakeKey {
            kid: self.kid.clone(),
            public_key: b64::encode_url(&Self::point(&self.private)),
        }
    }
}

impl Keyring {
    fn new() -> Self {
        let master = Secret::new(*random::<32>());
        let (private, _) = DhP256HkdfSha256::derive_keypair(random::<32>().as_slice());
        Self {
            primary: FIRST_LABEL.to_owned(),
            keys: BTreeMap::from([(FIRST_LABEL.to_owned(), master)]),
            intake: Intake::new(private),
        }
    }

    /// The keyring `folder` holds. A folder that never served, `unused`,
    /// gets a new one.
    pub(crate) fn load(folder: &Folder, unused: bool) -> Result<Self, NoKeyring> {
        match folder.read(FILE).map_err(|_| NoKeyring::Io)? {
            Some(text) => Self::read(&text).ok_or(NoKeyring::Unreadable),
            None if unused => {
                let keyring = Self::new();
                folder
                    .replace(FILE, &keyring.write(), 0o400)
                    .map_err(|_| NoKeyring::Io)?;
                Ok(keyring)
            }
            None => Err(NoKeyring::Lost),
        }
    }

    fn read(text: &[u8]) -> Option<Self> {
        let stored: Stored<'_> = serde_json::from_slice(text).ok()?;
        let mut keys = BTreeMap::new();
        for (label, text) in stored.keys {
            keys.insert(label.to_owned(), key(text)?);
        }
        let mut pairs = stored.intake.into_iter();
        let (Some((kid, private)), None) = (pairs.next(), pairs.next()) else {
            return None;
        };
        let private = Zeroizing::new(b64::decode_url(private)?);
        let intake = Intake::new(IntakePrivate::from_bytes(&private).ok()?);
        (intake.kid == kid && keys.contains_key(stored.primary)).then(|| Self {
            primary: stored.primary.to_owned(),
            keys,
            intake,
        })
    }

    fn write(&self) -> Zeroizing<Vec<u8>> {
        let text = |bytes: &[u8]| Zeroizing::new(b64::encode_url(bytes));
        let keys: Vec<_> = self
            .keys
            .iter()
            .map(|(label, key)| (label.as_str(), text(key.expose_secret())))
            .collect();
        let mut private = Zeroizing::new([0; 32]);
        self.intake.private.write_exact(private.as_mut_slice());
        let private = text(private.as_slice());
        let stored = Stored {
            primary: &self.primary,
            keys: keys
                .iter()
                .map(|(label, key)| (*label, key.as_str()))
                .collect(),
            intake: BTreeMap::from([(self.intake.kid.as_str(), private.as_str())]),
        };
        let mut out = Zeroizing::new(Vec::with_capacity(FILE_ROOM));
        serde_json::to_writer(&mut *out, &stored).expect("a keyring is written to memory");
        out
    }

    /// The master key new envelopes are wrapped under, and its label.
    pub(crate) fn primary(&self) -> (&str, &mac::Key) {
        (&self.primary, &self.keys[&self.primary])
    }

    pub(crate) fn master(&self, label: &str) -> Option<&mac::Key> {
        self.keys.get(label)
    }

    pub(crate) fn intake(&self) -> &Intake {
        &self.intake
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;

    use super::*;
    use crate::testing::Scratch;

    #[test]
    fn a_keyring_is_made_once_and_read_back() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let made = Keyring::load(&folder, true).unwrap();
        let read = Keyring::load(&folder, true).unwrap();
        assert_eq!(made.intake().public(), read.intake().public());
        assert_eq!(made.primary().0, "k1");
        assert!(made.primary().1.eq_ct(read.primary().1));
        let mode = std::fs::metadata(scratch.path().join(FILE)).unwrap();
        assert_eq!(mode.permissions().mode() & 0o777, 0o400);

        let other = Scratch::new();
        let theirs = Keyring::load(&other.folder(), true).unwrap();
        assert!(!theirs.primary().1.eq_ct(made.primary().1));
        assert_ne!(theirs.intake().kid, made.intake().kid);
    }

    #[test]
    fn a_public_key_is_an_uncompressed_point_named_by_its_digest() {
        let key = Keyring::new().intake().public();
        let point = b64::decode_url(&key.public_key).unwrap();
        assert_eq!((point.len(), point[0], key.public_key.len()), (65, 4, 87));
        assert_eq!(
            key.kid,
            b64::encode_url(&Sha256::digest(&point)[..KID_BYTES])
        );
    }

    /// New keys in the place of lost ones would turn every envelope of the
    /// home into one that does not open, without a word.
    #[test]
    fn lost_or_broken_keys_are_never_replaced() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        assert_eq!(Keyring::load(&folder, false).err(), Some(NoKeyring::Lost));
        let whole = Keyring::new().write();
        let whole = std::str::from_utf8(&whole).unwrap();
        for broken in [
            "",
            "{}",
            &whole[..whole.len() - 1],
            &whole.replacen("\"k1\"", "\"k2\"", 1),
            &whole.replacen("\"intake\":{", "\"intake\":{\"x\":\"AA\",", 1),
            &whole.replacen("\"primary\"", "\"x\":1,\"primary\"", 1),
        ] {
            folder.replace(FILE, broken.as_bytes(), 0o400).unwrap();
            assert_eq!(
                Keyring::load(&folder, true).err(),
                Some(NoKeyring::Unreadable)
            );
        }
    }
}
