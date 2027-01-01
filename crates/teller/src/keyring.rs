// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's keys: the master keys envelopes are wrapped under, the key pair
//! browsers seal new secrets to, and the key the home is known by for life.
//! They are made for a folder that was never used, the last of them the first
//! time it is asked for, and never leave this process.
//!
//! The intake pair is replaced after `INTAKE_LASTS`, and the one before it
//! still opens what a form sealed to it for `PREVIOUS_LASTS`.

use std::collections::BTreeMap;
use std::time::{Duration, SystemTime};

use hpke::kem::DhP256HkdfSha256;
use hpke::{Deserializable as _, Kem, Serializable as _};
use prima::b64;
use prima::identity::sign_in::LIFETIME_MS;
use prima::teller::IntakeKey;
use prima::{Secret, mac};
use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};
use zeroize::Zeroizing;

use crate::disclose::written;
use crate::folder::Folder;

pub(crate) const FILE: &str = "keyring.json";

/// The label a new home's master key has.
const FIRST_LABEL: &str = "k1";

/// How long an intake key is given out before another takes its place.
const INTAKE_LASTS: Duration = Duration::from_secs(30 * 24 * 60 * 60);

/// How long what was sealed to it before then still opens.
const PREVIOUS_LASTS: Duration = Duration::from_secs(24 * 60 * 60);

// A secret is sealed to the key of that moment and opened once its person has
// signed for it, which they have far less time for.
const _: () = assert!(PREVIOUS_LASTS.as_millis() > 12 * LIFETIME_MS as u128);

/// The bytes of a public key's digest its name is made of.
const KID_BYTES: usize = 9;

pub(crate) type IntakePrivate = <DhP256HkdfSha256 as Kem>::PrivateKey;

pub(crate) struct Keyring {
    /// The label new envelopes are wrapped under.
    primary: String,
    keys: BTreeMap<String, mac::Key>,
    intake: Intake,
    /// When `intake` was made, in seconds of Unix time.
    since: u64,
    /// The intake key before it.
    previous: Option<Intake>,
    /// The seed of the key the home is known by (`vouch`), once one was made.
    home_key: Option<mac::Key>,
}

/// A key pair others seal to: new secrets, or a teller's files on their way
/// here.
pub(crate) struct Intake {
    pub(crate) kid: String,
    pub(crate) private: IntakePrivate,
}

/// The file: every key 32 bytes in unpadded base64url, and each intake key
/// under its name. It borrows, so that reading it copies no key.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored<'a> {
    primary: &'a str,
    #[serde(borrow)]
    keys: BTreeMap<&'a str, &'a str>,
    #[serde(borrow)]
    intake: BTreeMap<&'a str, &'a str>,
    /// A key nobody knows the age of is due to be replaced.
    #[serde(default)]
    since: u64,
    #[serde(borrow, default, skip_serializing_if = "Option::is_none")]
    previous: Option<BTreeMap<&'a str, &'a str>>,
    #[serde(borrow, default, skip_serializing_if = "Option::is_none")]
    home_key: Option<&'a str>,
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

/// Seconds of Unix time.
pub(crate) fn now() -> u64 {
    let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH);
    now.unwrap_or_default().as_secs()
}

/// The 32 bytes a key's `text` spells. Whatever was read of it is zeroed, also
/// where the text is no key's.
fn bytes(text: &str) -> Option<Zeroizing<[u8; 32]>> {
    // What 48 characters come to, for a decoder that asks for whole blocks.
    let mut read = Zeroizing::new([0; 36]);
    let length = b64::decode_url_slice(text, read.as_mut_slice())?;
    let mut key = Zeroizing::new([0; 32]);
    (length == key.len()).then(|| key.copy_from_slice(&read[..length]))?;
    Some(key)
}

fn key(text: &str) -> Option<mac::Key> {
    bytes(text).map(|key| Secret::new(*key))
}

/// What `text` says, a file that holds keys. None has an escape: serde would
/// spell that out in memory that nothing zeroes, and borrow no key from it.
pub(crate) fn borrowed<'a, T: Deserialize<'a>>(text: &'a [u8]) -> Option<T> {
    let is_plain = !text.contains(&b'\\');
    is_plain.then(|| serde_json::from_slice(text).ok())?
}

impl Intake {
    pub(crate) fn drawn() -> Self {
        let (private, _) = DhP256HkdfSha256::derive_keypair(random::<32>().as_slice());
        Self::new(private)
    }

    /// The one pair `stored` has, if it is under its own name.
    pub(crate) fn read(stored: &BTreeMap<&str, &str>) -> Option<Self> {
        let mut pairs = stored.iter();
        let (Some((kid, private)), None) = (pairs.next(), pairs.next()) else {
            return None;
        };
        let private = bytes(private)?;
        let intake = Self::new(IntakePrivate::from_bytes(private.as_slice()).ok()?);
        (intake.kid == *kid).then_some(intake)
    }

    pub(crate) fn write(&self) -> Zeroizing<String> {
        let mut private = Zeroizing::new([0; 32]);
        self.private.write_exact(private.as_mut_slice());
        Zeroizing::new(b64::encode_url(private.as_slice()))
    }

    fn new(private: IntakePrivate) -> Self {
        Self {
            kid: Self::name(&Self::point(&private)),
            private,
        }
    }

    /// What the key with this public half is called.
    pub(crate) fn name(point: &[u8]) -> String {
        b64::encode_url(&Sha256::digest(point)[..KID_BYTES])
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
    /// New keys, which are in no folder yet.
    pub(crate) fn new() -> Self {
        let master = Secret::new(*random::<32>());
        Self {
            primary: FIRST_LABEL.to_owned(),
            keys: BTreeMap::from([(FIRST_LABEL.to_owned(), master)]),
            intake: Intake::drawn(),
            since: now(),
            previous: None,
            home_key: None,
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

    /// The keyring a file's `text` holds.
    pub(crate) fn read(text: &[u8]) -> Option<Self> {
        let stored: Stored<'_> = borrowed(text)?;
        let mut keys = BTreeMap::new();
        for (label, text) in stored.keys {
            keys.insert(label.to_owned(), key(text)?);
        }
        let previous = match &stored.previous {
            Some(stored) => Some(Intake::read(stored)?),
            None => None,
        };
        let home_key = match stored.home_key {
            Some(text) => Some(key(text)?),
            None => None,
        };
        keys.contains_key(stored.primary).then_some(Self {
            primary: stored.primary.to_owned(),
            keys,
            intake: Intake::read(&stored.intake)?,
            since: stored.since,
            previous,
            home_key,
        })
    }

    fn write(&self) -> Zeroizing<Vec<u8>> {
        let text = |bytes: &[u8]| Zeroizing::new(b64::encode_url(bytes));
        let keys: Vec<_> = self
            .keys
            .iter()
            .map(|(label, key)| (label.as_str(), text(key.expose_secret())))
            .collect();
        let private = self.intake.write();
        let previous = self
            .previous
            .as_ref()
            .map(|it| (it.kid.as_str(), it.write()));
        let home_key = self.home_key.as_ref().map(|key| text(key.expose_secret()));
        let stored = Stored {
            primary: &self.primary,
            keys: keys
                .iter()
                .map(|(label, key)| (*label, key.as_str()))
                .collect(),
            intake: BTreeMap::from([(self.intake.kid.as_str(), private.as_str())]),
            since: self.since,
            previous: previous
                .as_ref()
                .map(|(kid, private)| BTreeMap::from([(*kid, private.as_str())])),
            home_key: home_key.as_ref().map(|key| key.as_str()),
        };
        written(&stored, usize::MAX).expect("a keyring is written to memory")
    }

    /// The master key new envelopes are wrapped under, and its label.
    pub(crate) fn primary(&self) -> (&str, &mac::Key) {
        (&self.primary, &self.keys[&self.primary])
    }

    pub(crate) fn master(&self, label: &str) -> Option<&mac::Key> {
        self.keys.get(label)
    }

    /// The key new secrets are sealed to.
    pub(crate) fn intake(&self) -> &Intake {
        &self.intake
    }

    /// The intake key `kid` names, if a secret may still be sealed to it.
    pub(crate) fn intake_of(&self, kid: &str, now: u64) -> Option<&Intake> {
        let previous = self.previous.as_ref().filter(|_| !self.is_spent(now));
        [Some(&self.intake), previous]
            .into_iter()
            .flatten()
            .find(|intake| intake.kid == kid)
    }

    /// The seed of the key the home is known by, which is made the first time
    /// and is the same for life. One the folder does not take is not used: who
    /// was told of it would take the home for another one later.
    pub(crate) fn home_key(&mut self, folder: &Folder) -> Result<&mac::Key, NoKeyring> {
        if self.home_key.is_none() {
            self.home_key = Some(Secret::new(*random::<32>()));
            if folder.replace(FILE, &self.write(), 0o400).is_err() {
                self.home_key = None;
            }
        }
        self.home_key.as_ref().ok_or(NoKeyring::Io)
    }

    /// Whether the previous intake key opens nothing any more.
    fn is_spent(&self, now: u64) -> bool {
        now.saturating_sub(self.since) >= PREVIOUS_LASTS.as_secs()
    }

    /// Makes a new intake key once this one's time is over, and forgets the
    /// one before it once nothing may be sealed to that any more. What the
    /// folder does not take is not done: a key is given out only once it
    /// would survive this process.
    pub(crate) fn tend(&mut self, folder: &Folder, now: u64) -> Result<(), NoKeyring> {
        let is_due = now.saturating_sub(self.since) >= INTAKE_LASTS.as_secs();
        let is_done = self.previous.is_some() && self.is_spent(now);
        if !is_due && !is_done {
            return Ok(());
        }
        let before = (self.since, self.previous.take());
        if is_due {
            let made = Intake::drawn();
            self.previous = Some(std::mem::replace(&mut self.intake, made));
            self.since = now;
        }
        let written = folder.replace(FILE, &self.write(), 0o400);
        if written.is_err() {
            if is_due && let Some(intake) = self.previous.take() {
                self.intake = intake;
            }
            (self.since, self.previous) = before;
        }
        written.map_err(|_| NoKeyring::Io)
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
        let of = |name: &str| whole.split_once(name).unwrap().1.split('"').next().unwrap();
        let escaped = |text: &str| {
            let first = format!("\"\\u{:04x}", text.as_bytes()[0]);
            whole.replacen(&format!("\"{text}"), &(first + &text[1..]), 1)
        };
        for broken in [
            "",
            "{}",
            &whole[..whole.len() - 1],
            &whole.replacen("\"k1\"", "\"k2\"", 1),
            &whole.replacen("\"intake\":{", "\"intake\":{\"x\":\"AA\",", 1),
            &whole.replacen("\"primary\"", "\"x\":1,\"primary\"", 1),
            &whole.replacen("\"since\"", "\"previous\":{},\"since\"", 1),
            // The same keyring, a key or a name of it spelt with an escape.
            &escaped(of("\"k1\":\"")),
            &escaped("primary"),
        ] {
            folder.replace(FILE, broken.as_bytes(), 0o400).unwrap();
            assert_eq!(
                Keyring::load(&folder, true).err(),
                Some(NoKeyring::Unreadable)
            );
        }
    }

    /// A key is 32 bytes and spelt one way, whichever it is of.
    #[test]
    fn a_text_that_is_no_key_s_is_read_as_none() {
        let intake = Intake::drawn();
        let written = intake.write();
        let private = |text: &str| {
            let pair = BTreeMap::from([(intake.kid.as_str(), text)]);
            Intake::read(&pair).map(|read| read.public())
        };
        assert_eq!(private(&written), Some(intake.public()));
        let master = b64::encode_url(&[7; 32]);
        assert_eq!(key(&master).unwrap().expose_secret(), &[7; 32]);

        for whole in [written.as_str(), &master] {
            // Of the last of 43 characters two bits are of no byte.
            let (most, last) = whole.split_at(42);
            let next = char::from(last.as_bytes()[0] + 1);
            for text in [
                String::new(),
                format!("{most}!"),
                format!("{most}{next}"),
                format!("{whole}="),
                format!("{whole}A"),
                most.to_owned(),
                b64::encode_url(&[7; 31]),
                b64::encode_url(&[7; 33]),
                b64::encode_url(&[7; 36]),
                b64::encode_url(&[7; 37]),
                b64::encode_url(&[7; 4096]),
            ] {
                assert!(key(&text).is_none(), "{text}");
                assert!(private(&text).is_none(), "{text}");
            }
        }
    }

    #[test]
    fn an_intake_key_is_replaced_after_30_days_and_opens_for_a_day_more() {
        const DAY: u64 = 24 * 60 * 60;
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut keyring = Keyring::load(&folder, true).unwrap();
        let (first, made) = (keyring.intake().kid.clone(), keyring.since);
        keyring.tend(&folder, made + 30 * DAY - 1).unwrap();
        assert_eq!(keyring.intake().kid, first);

        let turned = made + 30 * DAY;
        keyring.tend(&folder, turned).unwrap();
        let second = keyring.intake().kid.clone();
        assert_ne!(second, first);
        // Another process of this home's goes on from there.
        let mut keyring = Keyring::load(&folder, false).unwrap();
        assert_eq!(keyring.intake().kid, second);
        let opens = |keyring: &Keyring, kid: &str, now| keyring.intake_of(kid, now).is_some();
        assert!(opens(&keyring, &first, turned + DAY - 1) && opens(&keyring, &second, turned));
        assert!(!opens(&keyring, &first, turned + DAY) && !opens(&keyring, "k1", turned));

        // It is forgotten, on disk as well, and the new one keeps its time.
        keyring.tend(&folder, turned + DAY).unwrap();
        let text = std::fs::read_to_string(scratch.path().join(FILE)).unwrap();
        assert!(
            text.contains(&second) && !text.contains(&first),
            "a key that is spent stays"
        );
        keyring.tend(&folder, turned + 30 * DAY - 1).unwrap();
        assert_eq!(keyring.intake().kid, second);
        keyring.tend(&folder, turned + 30 * DAY).unwrap();
        assert_ne!(keyring.intake().kid, second);
    }

    /// By this one the home's devices know it, for life.
    #[test]
    fn the_homes_own_key_is_made_once_and_kept_with_the_others() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut keyring = Keyring::load(&folder, true).unwrap();
        let text = || std::fs::read_to_string(scratch.path().join(FILE)).unwrap();
        assert!(!text().contains("home_key"));
        let made = *keyring.home_key(&folder).unwrap().expose_secret();
        assert_eq!(keyring.home_key(&folder).unwrap().expose_secret(), &made);

        let mut again = Keyring::load(&folder, false).unwrap();
        assert_eq!(again.home_key(&folder).unwrap().expose_secret(), &made);
        // Another intake key takes nothing of it.
        again
            .tend(&folder, again.since + INTAKE_LASTS.as_secs())
            .unwrap();
        let mut again = Keyring::load(&folder, false).unwrap();
        assert_eq!(again.home_key(&folder).unwrap().expose_secret(), &made);

        // One that reads as no key is none to make another for.
        let broken = text().replacen(&b64::encode_url(&made), "AA", 1);
        folder.replace(FILE, broken.as_bytes(), 0o400).unwrap();
        let read = Keyring::load(&folder, false);
        assert_eq!(read.err(), Some(NoKeyring::Unreadable));
    }

    /// A key is given out only once it is on disk.
    #[test]
    fn a_key_the_folder_does_not_take_is_not_given_out() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut keyring = Keyring::load(&folder, true).unwrap();
        let (first, made) = (keyring.intake().kid.clone(), keyring.since);
        // What is in the way of the file that would take its place.
        std::fs::create_dir(scratch.path().join("keyring.json.new")).unwrap();
        let late = made + INTAKE_LASTS.as_secs();
        assert_eq!(keyring.tend(&folder, late), Err(NoKeyring::Io));
        assert_eq!(
            (keyring.intake().kid.as_str(), keyring.since),
            (first.as_str(), made)
        );
        assert!(keyring.previous.is_none());
        assert_eq!(keyring.home_key(&folder).err(), Some(NoKeyring::Io));
        assert!(keyring.home_key.is_none());
    }
}
