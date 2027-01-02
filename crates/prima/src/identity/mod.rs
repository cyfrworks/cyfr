// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-identity/v2`: a person's account as the log of keys that may speak
//! for it, and what it is asked to sign (`sign_in`).
//!
//! An account is its genesis: its identifier is that entry's hash. Every
//! later entry names the hash before it and is signed by a key the log
//! listed until then, so whoever holds the log can walk it and believe
//! nobody. Prima walks it and says what each signature must cover. The
//! curves are the caller's (`Verifier`).

pub mod directory;
pub mod grammar;
pub mod recovery;
pub mod registry;
pub mod sign_in;
#[cfg(test)]
mod tests;
pub mod web_authn;

use std::fmt;

use crate::b64;
use crate::digest::{Digest, decode_hex, encode_hex};
use crate::json::{Members, Value, object};
use grammar::{Address, Fields, Invalid, bytes, canonical, encoded, number, some_bytes, time};
use web_authn::Assertion;

/// The protocol every entry names.
pub const PROTOCOL: &str = "cyfr-identity/v2";

/// The most bytes an entry's canonical form spans.
pub const MAX_ENTRY_BYTES: usize = 16_384;

/// The most recovery keys an account has.
pub const MAX_RECOVERY: usize = 8;

/// The most keys a `recover` entry lists.
pub const MAX_KEYS: usize = 64;

const MAX_CREDENTIAL_ID_BYTES: usize = 1_023;

/// Checks one signature. It says yes for exactly the signatures the two
/// standards accept, and no for a key or a signature that is none.
pub trait Verifier {
    /// Ed25519 (RFC 8032) by `key` over `message`.
    fn ed25519(&self, key: &[u8; 32], message: &[u8], signature: &[u8; 64]) -> bool;

    /// ECDSA over P-256 and SHA-256 by the uncompressed point `key` over
    /// `message`, the signature in DER.
    fn es256(&self, key: &[u8; 65], message: &[u8], signature: &[u8]) -> bool;
}

/// Who an account is: `per_` and the hash of its genesis.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Identifier(Digest);

impl Identifier {
    pub const PREFIX: &'static str = "per";

    pub fn parse(text: &str) -> Option<Self> {
        let digits = text.strip_prefix("per_")?;
        Some(Self(Digest::from_bytes(decode_hex(digits)?)))
    }

    /// The account a passkey's user handle names.
    pub fn from_user_id(text: &str) -> Option<Self> {
        let bytes = b64::decode_url(text)?.try_into().ok()?;
        Some(Self(Digest::from_bytes(bytes)))
    }

    /// A passkey's WebAuthn `user.id`: the hash's bytes, in base64url.
    pub fn user_id(&self) -> String {
        b64::encode_url(self.0.as_bytes())
    }

    fn read(value: &Value) -> Option<Self> {
        Self::parse(value.as_text()?)
    }
}

impl fmt::Display for Identifier {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}_{}", Self::PREFIX, encode_hex(self.0.as_bytes()))
    }
}

impl fmt::Debug for Identifier {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

/// A key that may speak for an account.
#[derive(Clone, PartialEq, Eq)]
pub enum Key {
    /// A machine's own Ed25519 key.
    Device { public: [u8; 32] },
    /// A P-256 key an authenticator holds, by its uncompressed point.
    Passkey {
        point: [u8; 65],
        credential_id: Vec<u8>,
    },
}

/// Which key it is and never its bytes.
impl fmt::Debug for Key {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let kind = match self {
            Self::Device { .. } => "device",
            Self::Passkey { .. } => "passkey",
        };
        write!(f, "{kind} {}", self.kid())
    }
}

impl Key {
    /// The key's name: the hash of its public bytes.
    pub fn kid(&self) -> Digest {
        match self {
            Self::Device { public } => Digest::of(public),
            Self::Passkey { point, .. } => Digest::of(point),
        }
    }

    pub fn read(value: &Value) -> Option<Self> {
        let fields = Fields::of(value, "key").ok()?;
        let named = |name: &str| fields.get(name)?.as_text();
        let key = match (named("alg")?, named("kind")?) {
            ("ed25519", "device") => {
                fields.only(&["kid", "alg", "kind", "pub"], &[]).ok()?;
                Self::Device {
                    public: bytes(fields.get("pub")?)?,
                }
            }
            ("es256", "passkey") => {
                let all = ["kid", "alg", "kind", "pub", "credential_id"];
                fields.only(&all, &[]).ok()?;
                Self::Passkey {
                    // SEC 1 §2.3.3: 4 begins an uncompressed point.
                    point: bytes(fields.get("pub")?).filter(|point: &[u8; 65]| point[0] == 4)?,
                    credential_id: some_bytes(
                        fields.get("credential_id")?,
                        MAX_CREDENTIAL_ID_BYTES,
                    )?,
                }
            }
            _ => return None,
        };
        (digest(fields.get("kid")?)? == key.kid()).then_some(key)
    }

    pub fn to_json(&self) -> Value {
        let kid = self.kid().to_string();
        let (alg, kind, public) = match self {
            Self::Device { public } => ("ed25519", "device", encoded(public)),
            Self::Passkey { point, .. } => ("es256", "passkey", encoded(point)),
        };
        let mut members = Members::from([
            ("alg".to_owned(), alg.into()),
            ("kid".to_owned(), kid.as_str().into()),
            ("kind".to_owned(), kind.into()),
            ("pub".to_owned(), public),
        ]);
        if let Self::Passkey { credential_id, .. } = self {
            members.insert("credential_id".to_owned(), encoded(credential_id));
        }
        Value::Object(members)
    }
}

/// Which key an entry says it is signed by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Signer {
    /// A key the log lists.
    Key(Digest),
    /// A recovery key, by its own name.
    Recovery(Digest),
}

impl Signer {
    fn parse(text: &str) -> Option<Self> {
        match text.strip_prefix("recovery:") {
            Some(kid) => Digest::parse(kid).ok().map(Self::Recovery),
            None => Digest::parse(text).ok().map(Self::Key),
        }
    }

    fn read(value: &Value) -> Option<Self> {
        Self::parse(value.as_text()?)
    }
}

impl fmt::Display for Signer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Key(kid) => write!(f, "{kid}"),
            Self::Recovery(kid) => write!(f, "recovery:{kid}"),
        }
    }
}

/// An entry's signature, in the form of whichever kind of key made it.
#[derive(Clone, PartialEq, Eq)]
pub enum Signature {
    Ed25519([u8; 64]),
    Passkey(Assertion),
}

impl fmt::Debug for Signature {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Ed25519(_) => f.write_str("an Ed25519 signature"),
            Self::Passkey(assertion) => fmt::Debug::fmt(assertion, f),
        }
    }
}

impl Signature {
    fn read(value: &Value) -> Option<Self> {
        if value.as_text().is_some() {
            bytes(value).map(Self::Ed25519)
        } else {
            Assertion::read(value).map(Self::Passkey)
        }
    }

    fn to_json(&self) -> Value {
        match self {
            Self::Ed25519(signature) => encoded(signature),
            Self::Passkey(assertion) => assertion.to_json(),
        }
    }
}

/// What an entry does to its account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Change {
    /// Begins one, signed by one of the recovery keys it lists.
    Genesis {
        /// Where the log is kept. A passkey's signature is made there.
        directory: Address,
        recovery: Vec<[u8; 32]>,
    },
    AddKey {
        key: Key,
        /// Which maker's authenticator a passkey is in, as it says.
        aaguid: Option<String>,
    },
    RemoveKey {
        kid: Digest,
    },
    /// Replaces every key and every recovery key.
    Recover {
        keys: Vec<Key>,
        recovery: Vec<[u8; 32]>,
    },
    /// Lists more recovery keys, and all of those before.
    AddRecovery {
        recovery: Vec<[u8; 32]>,
    },
}

/// Every kind of entry, as the wire names them.
pub const KINDS: [&str; 5] = [
    "genesis",
    "add_key",
    "remove_key",
    "recover",
    "add_recovery",
];

impl Change {
    pub const fn kind(&self) -> &'static str {
        match self {
            Self::Genesis { .. } => "genesis",
            Self::AddKey { .. } => "add_key",
            Self::RemoveKey { .. } => "remove_key",
            Self::Recover { .. } => "recover",
            Self::AddRecovery { .. } => "add_recovery",
        }
    }
}

/// One entry of an account's log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    /// The hash of the entry before it, which a genesis has none of.
    pub prev: Option<Digest>,
    pub seq: u64,
    pub at: u64,
    pub signer: Signer,
    pub change: Change,
    /// None until it is signed.
    pub signature: Option<Signature>,
}

fn digest(value: &Value) -> Option<Digest> {
    Digest::parse(value.as_text()?).ok()
}

/// A list of public keys, each once, of which there is one at least.
fn public_keys(value: &Value) -> Option<Vec<[u8; 32]>> {
    let keys: Vec<[u8; 32]> = value.as_list()?.iter().map(bytes).collect::<Option<_>>()?;
    let once = keys
        .iter()
        .enumerate()
        .all(|(at, key)| !keys[..at].contains(key));
    (!keys.is_empty() && once).then_some(keys)
}

fn recovery_keys(value: &Value) -> Option<Vec<[u8; 32]>> {
    // Counted before any is read: each is held to every one before it.
    let listed = value.as_list()?.len() <= MAX_RECOVERY;
    listed.then(|| public_keys(value)).flatten()
}

/// 32 lowercase hexadecimal digits in a UUID's groups.
fn aaguid(value: &Value) -> Option<String> {
    let text = value.as_text()?;
    let mut groups = text.split('-');
    let held = [8, 4, 4, 4, 12].iter().all(|length| {
        groups.next().is_some_and(|group| {
            group.len() == *length
                && group
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
    });
    (held && groups.next().is_none()).then(|| text.to_owned())
}

impl Entry {
    /// The signed entry `value` is.
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "entry")?;
        if canonical(value)?.len() > MAX_ENTRY_BYTES {
            return Err(Invalid::TooLarge);
        }
        fields.protocol(PROTOCOL)?;
        let kind = fields.get("kind").ok_or(Invalid::MissingField("kind"))?;
        let kind = kind.as_text().unwrap_or("");
        let (own, optional): (&[&'static str], &[&'static str]) = match kind {
            "genesis" => (&["directory", "recovery"], &[]),
            "add_key" => (&["prev", "key"], &["aaguid"]),
            "remove_key" => (&["prev", "kid"], &[]),
            "recover" => (&["prev", "keys", "recovery"], &[]),
            "add_recovery" => (&["prev", "recovery"], &[]),
            _ => return Err(Invalid::UnknownKind(kind.to_owned())),
        };
        let common = ["protocol", "kind", "seq", "at", "signer"];
        fields.only(&[&common, own, &["sig"]].concat(), optional)?;
        let begins = kind == "genesis";
        let seq = fields.need("seq", |value| {
            time(value).filter(|seq| !begins || *seq == 0)
        })?;
        let at = fields.need("at", time)?;
        let signer = fields.need("signer", Signer::read)?;
        let prev = if begins {
            None
        } else {
            Some(fields.need("prev", digest)?)
        };
        let change = match kind {
            "genesis" => Change::Genesis {
                directory: fields.need("directory", Address::read)?,
                recovery: fields.need("recovery", recovery_keys)?,
            },
            "add_key" => {
                let key = fields.need("key", Key::read)?;
                let passkey = matches!(key, Key::Passkey { .. });
                let aaguid = fields.may("aaguid", |value| aaguid(value).filter(|_| passkey))?;
                Change::AddKey { key, aaguid }
            }
            "remove_key" => Change::RemoveKey {
                kid: fields.need("kid", digest)?,
            },
            "recover" => Change::Recover {
                keys: fields.need("keys", |value| {
                    let keys = value.as_list().filter(|keys| keys.len() <= MAX_KEYS)?;
                    keys.iter().map(Key::read).collect::<Option<_>>()
                })?,
                recovery: fields.need("recovery", recovery_keys)?,
            },
            _ => Change::AddRecovery {
                recovery: fields.need("recovery", recovery_keys)?,
            },
        };
        let signature = Some(fields.need("sig", Signature::read)?);
        Ok(Self {
            prev,
            seq,
            at,
            signer,
            change,
            signature,
        })
    }

    pub fn to_json(&self) -> Value {
        let mut members = self.unsigned();
        if let Some(signature) = &self.signature {
            members.insert("sig".to_owned(), signature.to_json());
        }
        Value::Object(members)
    }

    fn unsigned(&self) -> Members {
        let mut members = Members::new();
        let mut put = |name: &str, value: Value| {
            members.insert(name.to_owned(), value);
        };
        let list = |keys: &[[u8; 32]]| Value::List(keys.iter().map(|key| encoded(key)).collect());
        put("protocol", PROTOCOL.into());
        put("kind", self.change.kind().into());
        put("seq", number(self.seq));
        put("at", number(self.at));
        put("signer", self.signer.to_string().as_str().into());
        if let Some(prev) = &self.prev {
            put("prev", prev.to_string().as_str().into());
        }
        match &self.change {
            Change::Genesis {
                directory,
                recovery,
            } => {
                put("directory", directory.as_str().into());
                put("recovery", list(recovery));
            }
            Change::AddKey { key, aaguid } => {
                put("key", key.to_json());
                if let Some(aaguid) = aaguid {
                    put("aaguid", aaguid.as_str().into());
                }
            }
            Change::RemoveKey { kid } => put("kid", kid.to_string().as_str().into()),
            Change::Recover { keys, recovery } => {
                put("keys", Value::List(keys.iter().map(Key::to_json).collect()));
                put("recovery", list(recovery));
            }
            Change::AddRecovery { recovery } => put("recovery", list(recovery)),
        }
        members
    }

    /// The bytes its signer signs: its canonical form without `sig`. A
    /// passkey's challenge is their hash.
    pub fn signing_bytes(&self) -> String {
        grammar::written(&Value::Object(self.unsigned()))
    }

    /// What the next entry's `prev` names.
    pub fn hash(&self) -> Digest {
        Digest::of(grammar::written(&self.to_json()).as_bytes())
    }
}

/// Why an entry does not follow the log before it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unfollowed {
    Invalid(Invalid),
    /// A log of nothing.
    Empty,
    NotGenesis,
    UnexpectedGenesis,
    /// It names another entry before it, or another place.
    BrokenLink,
    /// Whoever it names may not sign it, or did not.
    WrongSigner,
    /// A listed device's key signed it, and changes nothing about an account.
    /// The log is good again from a later `recover` on.
    DeviceSigned,
    DuplicateKey,
}

impl Unfollowed {
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Invalid(why) => why.name(),
            Self::Empty => "empty",
            Self::NotGenesis => "not_genesis",
            Self::UnexpectedGenesis => "unexpected_genesis",
            Self::BrokenLink => "broken_link",
            Self::WrongSigner | Self::DeviceSigned => "wrong_signer",
            Self::DuplicateKey => "duplicate_key",
        }
    }
}

impl From<Invalid> for Unfollowed {
    fn from(why: Invalid) -> Self {
        Self::Invalid(why)
    }
}

/// The first entry of a log that does not follow, and why.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Broken {
    pub index: usize,
    pub why: Unfollowed,
}

/// What an entry that follows is to its log.
enum By {
    /// A listed device's key signed it, which spoils the log.
    Device,
    /// The recovery key replaced every key, which mends one.
    Recover,
    Other,
}

/// An account as its log leaves it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct State {
    pub identifier: Identifier,
    pub directory: Address,
    /// The hash of the last entry.
    pub head: Digest,
    pub seq: u64,
    pub keys: Vec<Key>,
    pub recovery: Vec<[u8; 32]>,
}

impl State {
    /// The account a whole log leaves.
    pub fn walk(log: &[Value], verifier: &dyn Verifier) -> Result<Self, Broken> {
        let at = |why| Broken { index: 0, why };
        let (first, rest) = log.split_first().ok_or(Unfollowed::Empty).map_err(at)?;
        let begun = Self::begin(first, verifier).map_err(at)?;
        begun.follow(rest, verifier).map_err(|broken| Broken {
            index: broken.index + 1,
            ..broken
        })
    }

    /// The account after the entries `more`, the first of which is `Broken`'s
    /// 0. An entry that a device's key signed spoils it until a later
    /// `recover`, which replaces every key: what comes between is read, so that
    /// the `recover` is reached, and an account that is spoiled at the end is
    /// nobody's to use, for the last entry that spoiled it.
    pub fn follow(&self, more: &[Value], verifier: &dyn Verifier) -> Result<Self, Broken> {
        let mut state = self.clone();
        let mut spoiled = None;
        for (index, entry) in more.iter().enumerate() {
            let by;
            (state, by) = state
                .extend(entry, verifier)
                .map_err(|why| Broken { index, why })?;
            spoiled = match by {
                By::Recover => None,
                By::Device => Some(index),
                By::Other => spoiled,
            };
        }
        match spoiled {
            None => Ok(state),
            Some(index) => Err(Broken {
                index,
                why: Unfollowed::DeviceSigned,
            }),
        }
    }

    /// The account a genesis begins.
    pub fn begin(entry: &Value, verifier: &dyn Verifier) -> Result<Self, Unfollowed> {
        let entry = Entry::read(entry)?;
        let Change::Genesis {
            directory,
            recovery,
        } = &entry.change
        else {
            return Err(Unfollowed::NotGenesis);
        };
        let head = entry.hash();
        let state = Self {
            identifier: Identifier(head),
            directory: directory.clone(),
            head,
            seq: 0,
            keys: Vec::new(),
            recovery: recovery.clone(),
        };
        // Its own recovery key signs it, and nothing else can: it lists no
        // key yet.
        state.signed(&entry, verifier)?;
        Ok(state)
    }

    /// The account after one more entry, and what that is to the log.
    fn extend(&self, entry: &Value, verifier: &dyn Verifier) -> Result<(Self, By), Unfollowed> {
        let entry = Entry::read(entry)?;
        if matches!(entry.change, Change::Genesis { .. }) {
            return Err(Unfollowed::UnexpectedGenesis);
        }
        if entry.prev != Some(self.head) || Some(entry.seq) != self.seq.checked_add(1) {
            return Err(Unfollowed::BrokenLink);
        }
        let by = match (entry.signer, &entry.change) {
            (Signer::Recovery(_), Change::Recover { .. }) => By::Recover,
            (Signer::Recovery(_), _) => By::Other,
            // No key ends itself, and the recovery key alone recovers or adds
            // another.
            (Signer::Key(signer), Change::RemoveKey { kid }) if signer == *kid => {
                return Err(Unfollowed::WrongSigner);
            }
            (Signer::Key(signer), Change::AddKey { .. } | Change::RemoveKey { .. }) => {
                match self.key(&signer) {
                    Some(Key::Passkey { .. }) => By::Other,
                    Some(Key::Device { .. }) => By::Device,
                    None => return Err(Unfollowed::WrongSigner),
                }
            }
            (
                Signer::Key(_),
                Change::Genesis { .. } | Change::Recover { .. } | Change::AddRecovery { .. },
            ) => return Err(Unfollowed::WrongSigner),
        };
        self.signed(&entry, verifier)?;
        let mut state = Self {
            head: entry.hash(),
            seq: entry.seq,
            ..self.clone()
        };
        match entry.change {
            Change::Genesis { .. } => return Err(Unfollowed::UnexpectedGenesis),
            Change::AddKey { key, .. } => {
                if self.key(&key.kid()).is_some() {
                    return Err(Unfollowed::DuplicateKey);
                }
                state.keys.push(key);
            }
            Change::RemoveKey { kid } => {
                state.keys.retain(|key| key.kid() != kid);
                if state.keys.len() == self.keys.len() {
                    return Err(Invalid::field("kid").into());
                }
            }
            Change::Recover { keys, recovery } => {
                let kids: Vec<_> = keys.iter().map(Key::kid).collect();
                let once = |(at, kid): (usize, &Digest)| !kids[..at].contains(kid);
                if !kids.iter().enumerate().all(once) {
                    return Err(Unfollowed::DuplicateKey);
                }
                state.keys = keys;
                state.recovery = recovery;
            }
            Change::AddRecovery { recovery } => {
                let kept = self.recovery.iter().all(|key| recovery.contains(key));
                if !kept || recovery.len() <= self.recovery.len() {
                    return Err(Invalid::field("recovery").into());
                }
                state.recovery = recovery;
            }
        }
        Ok((state, by))
    }

    /// Whether the key `entry` names is listed and signed it, in its own
    /// kind's form.
    fn signed(&self, entry: &Entry, verifier: &dyn Verifier) -> Result<(), Unfollowed> {
        let message = entry.signing_bytes();
        let ed25519 = |key: &[u8; 32], signature: &[u8; 64]| {
            verifier.ed25519(key, message.as_bytes(), signature)
        };
        let signed = match (entry.signer, &entry.signature) {
            (Signer::Recovery(kid), Some(Signature::Ed25519(signature))) => self
                .recovery_key(&kid)
                .is_some_and(|key| ed25519(key, signature)),
            (Signer::Key(kid), Some(signature)) => match (self.key(&kid), signature) {
                (Some(Key::Device { public }), Signature::Ed25519(signature)) => {
                    ed25519(public, signature)
                }
                (Some(Key::Passkey { point, .. }), Signature::Passkey(assertion)) => {
                    let challenge = Digest::of(message.as_bytes());
                    assertion
                        .verify(point, &challenge, &self.directory.home(), verifier)
                        .is_ok()
                }
                (Some(Key::Device { .. }), Signature::Passkey(_))
                | (Some(Key::Passkey { .. }), Signature::Ed25519(_))
                | (None, _) => false,
            },
            (Signer::Recovery(_), Some(Signature::Passkey(_)) | None) | (Signer::Key(_), None) => {
                false
            }
        };
        if signed {
            Ok(())
        } else {
            Err(Unfollowed::WrongSigner)
        }
    }

    /// The listed key of this name.
    pub fn key(&self, kid: &Digest) -> Option<&Key> {
        self.keys.iter().find(|key| key.kid() == *kid)
    }

    /// The recovery key of this name.
    pub fn recovery_key(&self, kid: &Digest) -> Option<&[u8; 32]> {
        self.recovery.iter().find(|key| Digest::of(*key) == *kid)
    }

    /// The listed passkey an authenticator knows by `id`, and its point.
    pub fn passkey(&self, id: &[u8]) -> Option<(&Key, &[u8; 65])> {
        self.keys.iter().find_map(|key| match key {
            Key::Passkey {
                point,
                credential_id,
            } => (credential_id == id).then_some((key, point)),
            Key::Device { .. } => None,
        })
    }

    /// The account as a home keeps it.
    pub fn to_json(&self) -> Value {
        object([
            ("identifier", self.identifier.to_string().as_str().into()),
            ("directory", self.directory.as_str().into()),
            ("head", self.head.to_string().as_str().into()),
            ("seq", number(self.seq)),
            (
                "keys",
                Value::List(self.keys.iter().map(Key::to_json).collect()),
            ),
            (
                "recovery",
                Value::List(self.recovery.iter().map(|key| encoded(key)).collect()),
            ),
        ])
    }

    /// The account `to_json` wrote.
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "state")?;
        let all = ["identifier", "directory", "head", "seq", "keys", "recovery"];
        fields.only(&all, &[])?;
        Ok(Self {
            identifier: fields.need("identifier", Identifier::read)?,
            directory: fields.need("directory", Address::read)?,
            head: fields.need("head", digest)?,
            seq: fields.need("seq", time)?,
            keys: fields.need("keys", |value| {
                value.as_list()?.iter().map(Key::read).collect()
            })?,
            recovery: fields.need("recovery", public_keys)?,
        })
    }
}
