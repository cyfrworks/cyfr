// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The ids every crate passes, each its own type.
//!
//! An id is a prefix that names its kind and a UUIDv7: `ath_0190…`. It is
//! printable, sorts by when it was made, and is read from text by `parse`
//! alone. Two ids of different kinds never compare or convert: the
//! compile-fail suite holds the compiler to it.

use std::collections::BTreeSet;
use std::fmt;
use std::num::NonZeroU64;
use std::str::FromStr;

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use uuid::{Builder, Uuid, Variant};

use crate::b64;

/// Text that is no id of the kind asked for. It names the kind, never the
/// text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidId(pub &'static str);

impl fmt::Display for InvalidId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "not a {} id", self.0)
    }
}

impl std::error::Error for InvalidId {}

/// The UUIDv7 `text` spells after `prefix`: 36 characters, lowercase, of
/// RFC 9562's variant and version 7, which are the only ones `mint` writes.
fn parse_uuid(prefix: &'static str, text: &str) -> Result<Uuid, InvalidId> {
    let invalid = InvalidId(prefix);
    let tail = text
        .strip_prefix(prefix)
        .and_then(|rest| rest.strip_prefix('_'))
        .ok_or(invalid)?;
    if tail.len() != 36 || tail.bytes().any(|b| b.is_ascii_uppercase()) {
        return Err(invalid);
    }
    let uuid = Uuid::try_parse(tail).map_err(|_| invalid)?;
    is_minted(&uuid).then_some(uuid).ok_or(invalid)
}

/// How many characters `compact` writes.
pub const COMPACT_CHARS: usize = 22;

fn parse_compact(prefix: &'static str, text: &str) -> Result<Uuid, InvalidId> {
    let invalid = InvalidId(prefix);
    let bytes = b64::decode_url(text).ok_or(invalid)?;
    let uuid = Uuid::from_slice(&bytes).map_err(|_| invalid)?;
    is_minted(&uuid).then_some(uuid).ok_or(invalid)
}

/// Whether `uuid` is of the one kind `mint` writes.
fn is_minted(uuid: &Uuid) -> bool {
    uuid.get_variant() == Variant::RFC4122 && uuid.get_version_num() == 7
}

macro_rules! text_serde {
    ($name:ident) => {
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.collect_str(self)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let text = String::deserialize(deserializer)?;
                $name::parse(&text).map_err(serde::de::Error::custom)
            }
        }

        impl FromStr for $name {
            type Err = InvalidId;

            fn from_str(text: &str) -> Result<Self, InvalidId> {
                $name::parse(text)
            }
        }
    };
}

macro_rules! ids {
    ($($(#[$doc:meta])* $name:ident = $prefix:literal;)+) => {$(
        $(#[$doc])*
        #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(Uuid);

        impl $name {
            /// What every id of this kind begins with, before its `_`.
            pub const PREFIX: &'static str = $prefix;

            /// A new id: `at_ms` is Unix milliseconds and `random` ten bytes
            /// the caller drew.
            pub fn mint(at_ms: u64, random: [u8; 10]) -> Self {
                Self(Builder::from_unix_timestamp_millis(at_ms, &random).into_uuid())
            }

            /// When it was minted, in Unix milliseconds: its `at_ms`.
            pub fn minted_at(self) -> u64 {
                let mut at = [0; 8];
                at[2..].copy_from_slice(&self.0.as_bytes()[..6]);
                u64::from_be_bytes(at)
            }

            /// The id `text` spells, exactly as `Display` writes it.
            pub fn parse(text: &str) -> Result<Self, InvalidId> {
                parse_uuid(Self::PREFIX, text).map(Self)
            }

            /// The same in `COMPACT_CHARS` characters, for what has no room
            /// for the text. It does not say which kind of id it is.
            pub fn compact(self) -> String {
                b64::encode_url(self.0.as_bytes())
            }

            /// The id `compact` wrote so, by whoever knows its kind.
            pub fn parse_compact(text: &str) -> Result<Self, InvalidId> {
                parse_compact(Self::PREFIX, text).map(Self)
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{}_{}", Self::PREFIX, self.0.as_hyphenated())
            }
        }

        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                fmt::Display::fmt(self, f)
            }
        }

        text_serde!($name);
    )+};
}

ids! {
    /// A person admitted to this home.
    PersonId = "usr";
    /// One person's private space: exactly one each.
    AthanorId = "ath";
    /// A thread several people sit in.
    SharedThreadId = "sth";
    /// A thread of one person's own.
    ThreadId = "thr";
    /// One message of a thread.
    MessageId = "msg";
    /// One run of a reagent.
    RunId = "exec";
    /// One turn of a person's Aqua.
    TurnId = "turn";
    /// One vault entry.
    EntryId = "ent";
    /// One system card.
    CardId = "card";
    /// One card a person's Aqua put in a thread.
    ThreadCardId = "tcd";
    /// A key, schedule, webhook, feed or channel that acts for its person.
    StandingId = "std";
    /// One signed-in session of a person's browser.
    SessionId = "ses";
    /// One opening of the home.
    Activation = "act";
    /// One declared restore.
    RestoreId = "rst";
    /// One offer of files to a person seated in the same shared thread.
    OfferId = "ofr";
    /// One thing a person shares, and with whom.
    ShareId = "shr";
}

/// A thread a call names: the caller's own, or one they sit in.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ThreadRef {
    Own(ThreadId),
    Shared(SharedThreadId),
}

impl ThreadRef {
    pub fn parse(text: &str) -> Result<Self, InvalidId> {
        ThreadId::parse(text)
            .map(Self::Own)
            .or_else(|_| SharedThreadId::parse(text).map(Self::Shared))
            .map_err(|_| InvalidId("thread"))
    }
}

impl fmt::Display for ThreadRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Own(id) => id.fmt(f),
            Self::Shared(id) => id.fmt(f),
        }
    }
}

impl fmt::Debug for ThreadRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

text_serde!(ThreadRef);

/// Where a tenant row lives, and what a turn has read from: one person's
/// athanor or one shared thread. There is no third kind.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ScopeId {
    Athanor(AthanorId),
    Shared(SharedThreadId),
}

impl ScopeId {
    pub fn parse(text: &str) -> Result<Self, InvalidId> {
        AthanorId::parse(text)
            .map(Self::Athanor)
            .or_else(|_| SharedThreadId::parse(text).map(Self::Shared))
            .map_err(|_| InvalidId("scope"))
    }
}

impl fmt::Display for ScopeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Athanor(id) => id.fmt(f),
            Self::Shared(id) => id.fmt(f),
        }
    }
}

impl fmt::Debug for ScopeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

text_serde!(ScopeId);

/// The scopes a run or a turn has read (`read_scopes`). It only grows:
/// nothing here removes one.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ScopeSet(BTreeSet<ScopeId>);

impl ScopeSet {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn insert(&mut self, scope: ScopeId) {
        self.0.insert(scope);
    }

    /// Adds every scope of `other`.
    pub fn absorb(&mut self, other: &ScopeSet) {
        self.0.extend(other.0.iter().copied());
    }

    pub fn contains(&self, scope: &ScopeId) -> bool {
        self.0.contains(scope)
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn iter(&self) -> impl Iterator<Item = &ScopeId> {
        self.0.iter()
    }
}

impl FromIterator<ScopeId> for ScopeSet {
    fn from_iter<I: IntoIterator<Item = ScopeId>>(scopes: I) -> Self {
        Self(scopes.into_iter().collect())
    }
}

/// This home, as the Locus wires carry it: 16 characters of lowercase
/// base32.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct HomeId([u8; 16]);

impl HomeId {
    /// A new home's id, from ten bytes the caller drew.
    pub fn mint(random: [u8; 10]) -> Self {
        const ALPHABET: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
        let mut text = [0u8; 16];
        for (chunk, out) in random
            .as_chunks::<5>()
            .0
            .iter()
            .zip(text.as_chunks_mut::<8>().0)
        {
            let bits = chunk.iter().fold(0u64, |bits, b| bits << 8 | u64::from(*b));
            for (index, letter) in out.iter_mut().enumerate() {
                *letter = ALPHABET[(bits >> (35 - 5 * index) & 31) as usize];
            }
        }
        Self(text)
    }

    pub fn parse(text: &str) -> Result<Self, InvalidId> {
        let bytes: [u8; 16] = text.as_bytes().try_into().map_err(|_| InvalidId("home"))?;
        bytes
            .iter()
            .all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(b))
            .then_some(Self(bytes))
            .ok_or(InvalidId("home"))
    }

    pub fn as_str(&self) -> &str {
        std::str::from_utf8(&self.0).expect("a home id is ASCII: `parse` and `mint` write no other")
    }
}

impl fmt::Display for HomeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl fmt::Debug for HomeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

text_serde!(HomeId);

/// Which opening of the home, or which attempt of a run, counting from 1.
/// The two are never compared: each is read beside what it counts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Generation(NonZeroU64);

impl Generation {
    pub const FIRST: Self = Self(NonZeroU64::MIN);

    pub fn new(value: u64) -> Option<Self> {
        NonZeroU64::new(value).map(Self)
    }

    pub fn get(self) -> u64 {
        self.0.get()
    }

    /// The one after, or none past the last `u64`.
    pub fn next(self) -> Option<Self> {
        self.0.checked_add(1).map(Self)
    }
}

/// How far a home has come, by the two of its numbers that only rise: which
/// opening of it this is, and how many commits took authority away. A home's
/// file that is behind what somebody outside it was told is an old one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Mark {
    pub generation: Generation,
    pub authority_rev: u64,
}

impl Mark {
    /// Where the opening `generation` is of which nothing more is known.
    pub const fn of(generation: Generation) -> Self {
        Self {
            generation,
            authority_rev: 0,
        }
    }

    /// The greater of each number.
    pub fn furthest(self, other: Self) -> Self {
        Self {
            generation: self.generation.max(other.generation),
            authority_rev: self.authority_rev.max(other.authority_rev),
        }
    }

    /// Whether neither number is less than `other`'s.
    pub fn covers(self, other: Self) -> bool {
        self.furthest(other) == self
    }
}

/// How many times one row changed. A writer names the one it read.
#[derive(
    Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize,
)]
#[serde(transparent)]
pub struct Revision(pub u64);

/// A place in one ordered journal.
#[derive(
    Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize,
)]
#[serde(transparent)]
pub struct Seq(pub u64);

#[cfg(test)]
mod tests {
    use super::*;

    const UUID: &str = "01a09fee-045b-770b-b745-a62792bb8798";

    #[test]
    fn an_id_reads_only_what_it_writes() {
        let text = format!("ath_{UUID}");
        assert_eq!(AthanorId::parse(&text).unwrap().to_string(), text);
        for other in [
            format!("sth_{UUID}"),
            format!("ath_{}", UUID.to_uppercase()),
            format!("ath_{}", UUID.replace('-', "")),
            format!("ath_{{{UUID}}}"),
            format!("ath{UUID}"),
            // Version 4.
            "ath_01a09fee-045b-470b-b745-a62792bb8798".to_owned(),
            // Version 7 of another variant than RFC 9562's: the reserved
            // one of NCS, Microsoft's, and the one kept for the future.
            "ath_01a09fee-045b-770b-0745-a62792bb8798".to_owned(),
            "ath_01a09fee-045b-770b-7745-a62792bb8798".to_owned(),
            "ath_01a09fee-045b-770b-c745-a62792bb8798".to_owned(),
            "ath_01a09fee-045b-770b-f745-a62792bb8798".to_owned(),
            UUID.to_owned(),
            String::new(),
        ] {
            assert_eq!(AthanorId::parse(&other), Err(InvalidId("ath")), "{other}");
        }
    }

    #[test]
    fn every_kind_of_id_reads_rfc_9562s_variant_alone() {
        macro_rules! held {
            ($($id:ident),+) => {$(
                for variant in "0123456789abcdef".chars() {
                    let text = format!("{}_01a09fee-045b-770b-{variant}745-a62792bb8798", $id::PREFIX);
                    let is_rfc = matches!(variant, '8' | '9' | 'a' | 'b');
                    assert_eq!($id::parse(&text).is_ok(), is_rfc, "{text}");
                }
            )+};
        }
        held!(
            PersonId,
            AthanorId,
            SharedThreadId,
            ThreadId,
            MessageId,
            RunId,
            TurnId,
            EntryId,
            CardId,
            ThreadCardId,
            StandingId,
            SessionId,
            Activation,
            RestoreId,
            OfferId,
            ShareId
        );
        // And what `mint` writes is of it, whatever was drawn.
        for random in [[0; 10], [0xff; 10]] {
            let minted = OfferId::mint(1, random).to_string();
            assert!(matches!(minted.as_bytes()[23], b'8'..=b'b'), "{minted}");
            assert_eq!(OfferId::parse(&minted).map(|id| id.to_string()), Ok(minted));
        }
    }

    #[test]
    fn a_minted_id_reads_back_and_sorts_by_time() {
        let early = RunId::mint(1_789_305_249_602, [0xff; 10]);
        let late = RunId::mint(1_789_305_249_603, [0; 10]);
        assert!(early < late);
        assert!(early.to_string() < late.to_string());
        assert_eq!(RunId::parse(&early.to_string()), Ok(early));
        assert_eq!(early.minted_at(), 1_789_305_249_602);
        assert_eq!(late.minted_at(), 1_789_305_249_603);
    }

    #[test]
    fn a_thread_ref_and_a_scope_read_their_two_kinds() {
        let shared = format!("sth_{UUID}");
        let own = format!("thr_{UUID}");
        assert!(matches!(ThreadRef::parse(&own), Ok(ThreadRef::Own(_))));
        assert!(matches!(
            ThreadRef::parse(&shared),
            Ok(ThreadRef::Shared(_))
        ));
        assert!(matches!(ScopeId::parse(&shared), Ok(ScopeId::Shared(_))));
        assert!(ScopeId::parse(&own).is_err());
        assert!(ThreadRef::parse(&format!("ath_{UUID}")).is_err());
    }

    #[test]
    fn a_home_id_is_sixteen_characters_of_lowercase_base32() {
        assert_eq!(
            HomeId::parse("abcdefghijklmnop").unwrap().as_str(),
            "abcdefghijklmnop"
        );
        for text in [
            "",
            "abcdefghijklmno",
            "ABCDEFGHIJKLMNOP",
            "abcdefghijklmno1",
            "abcdefghijklmnopq",
        ] {
            assert_eq!(HomeId::parse(text), Err(InvalidId("home")), "{text}");
        }
        assert_eq!(HomeId::mint([0; 10]).as_str(), "aaaaaaaaaaaaaaaa");
        assert_eq!(HomeId::mint([0xff; 10]).as_str(), "7777777777777777");
        // RFC 4648 §10's "fooba", twice, in lowercase.
        assert_eq!(HomeId::mint(*b"foobafooba").as_str(), "mzxw6ytbmzxw6ytb");
    }

    #[test]
    fn ids_cross_as_text() {
        let id = CardId::mint(1, [7; 10]);
        let json = serde_json::to_string(&id).unwrap();
        assert_eq!(json, format!("\"{id}\""));
        assert_eq!(serde_json::from_str::<CardId>(&json).unwrap(), id);
        assert!(serde_json::from_str::<TurnId>(&json).is_err());
        assert!(serde_json::from_str::<Generation>("0").is_err());
    }

    #[test]
    fn a_scope_set_only_gains() {
        let a = ScopeId::parse(&format!("ath_{UUID}")).unwrap();
        let b = ScopeId::parse(&format!("sth_{UUID}")).unwrap();
        let mut set = ScopeSet::from_iter([a]);
        set.absorb(&ScopeSet::from_iter([b, a]));
        assert_eq!(set.iter().count(), 2);
        assert!(set.contains(&a) && set.contains(&b));
    }
}
