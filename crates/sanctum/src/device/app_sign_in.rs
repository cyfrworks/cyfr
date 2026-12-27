// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! CYFR's app signing in by a passkey, on the account service's page.
//!
//! The app opens the page in its own window with an `Opening` in the
//! address's fragment, offering a key it made for that one attempt. The page
//! ends at an `Ending` in its fragment. No message of it reaches a home:
//! this is what the two write, and what whoever takes an ending holds it to.

use std::borrow::Cow;

use prima::b64;
use prima::digest::Digest;
use prima::identity::grammar::Invalid;
use prima::identity::sign_in::MAX_FRAGMENT_BYTES;
use prima::identity::{Identifier, Key, State};
use prima::secret::eq_ct;

pub const ATTEMPT_BYTES: usize = 32;

/// How many digits of a key's name a person compares.
const CODE_DIGITS: usize = 16;

/// What the app opens the page with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Opening {
    /// Random, and of this opening alone.
    pub attempt: [u8; ATTEMPT_BYTES],
    /// The public half of the device key made for it.
    pub key: [u8; 32],
    /// The names of the keys the computer keeps and has just opened.
    pub known: Vec<Digest>,
}

/// How the page ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ending {
    /// The account lists this key as a device's.
    Done {
        identifier: Identifier,
        kid: Digest,
        attempt: [u8; ATTEMPT_BYTES],
    },
    /// Nobody is signed in: no passkey was used, or none the account takes.
    None { attempt: [u8; ATTEMPT_BYTES] },
}

/// Why an ending signs nobody in, by the first check that fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unsigned {
    /// It is of another opening.
    AnotherAttempt,
    /// It says itself that nobody is.
    NoPasskey,
    /// The log is of another account than it names.
    AnotherAccount,
    /// It names a key that was neither offered nor known.
    UnknownKey,
    /// The account does not list that key as a device's.
    NotListed,
}

/// The parameters of a fragment, each written as itself: none of them holds
/// a character that is escaped.
struct Parameters<'a>(Vec<(&'a str, Option<&'a str>)>);

impl<'a> Parameters<'a> {
    /// `fragment`'s, which are `names` and no other, each once.
    fn of(fragment: &'a str, names: &[&'static str]) -> Result<Self, Invalid> {
        if fragment.len() > MAX_FRAGMENT_BYTES {
            return Err(Invalid::TooLarge);
        }
        let mut given: Vec<(&str, Option<&str>)> = Vec::new();
        for part in fragment.split('&') {
            let (name, value) = match part.split_once('=') {
                Some((name, value)) => (name, Some(value)),
                None => (part, None),
            };
            let Some(name) = names.iter().find(|known| **known == name) else {
                return Err(Invalid::UnknownField(name.to_owned()));
            };
            if given.iter().any(|(before, _)| before == name) {
                return Err(invalid(name));
            }
            given.push((name, value));
        }
        match names
            .iter()
            .find(|name| given.iter().all(|(it, _)| it != *name))
        {
            Some(name) => Err(Invalid::MissingField(name)),
            None => Ok(Self(given)),
        }
    }

    fn need<T>(
        &self,
        name: &'static str,
        read: impl FnOnce(&'a str) -> Option<T>,
    ) -> Result<T, Invalid> {
        let value = self.0.iter().find(|(it, _)| *it == name);
        value
            .and_then(|(_, value)| read((*value)?))
            .ok_or(invalid(name))
    }

    /// A parameter that says one thing.
    fn is(&self, name: &'static str, said: &str) -> Result<(), Invalid> {
        self.need(name, |value| (value == said).then_some(()))
    }
}

const fn invalid(name: &'static str) -> Invalid {
    Invalid::InvalidField(Cow::Borrowed(name))
}

fn bytes(text: &str) -> Option<[u8; 32]> {
    b64::decode_url(text)?.try_into().ok()
}

fn digest(text: &str) -> Option<Digest> {
    Digest::parse(text).ok()
}

impl Opening {
    pub fn read(fragment: &str) -> Result<Self, Invalid> {
        let names = ["app", "attempt", "key", "alg", "kind", "code", "known"];
        let given = Parameters::of(fragment, &names)?;
        given.is("app", "1")?;
        let read = Self {
            attempt: given.need("attempt", bytes)?,
            key: given.need("key", bytes)?,
            known: given.need("known", |known| match known {
                "" => Some(Vec::new()),
                known => known.split(',').map(digest).collect(),
            })?,
        };
        given.is("alg", "ed25519")?;
        given.is("kind", "device")?;
        given.is("code", &read.code())?;
        Ok(read)
    }

    pub fn fragment(&self) -> String {
        let known: Vec<String> = self.known.iter().map(Digest::to_string).collect();
        format!(
            "app=1&attempt={}&key={}&alg=ed25519&kind=device&code={}&known={}",
            b64::encode_url(&self.attempt),
            b64::encode_url(&self.key),
            self.code(),
            known.join(",")
        )
    }

    /// The name of the key it offers.
    pub fn kid(&self) -> Digest {
        Key::Device { public: self.key }.kid()
    }

    /// What a person compares of that name.
    pub fn code(&self) -> String {
        self.kid().hex()[..CODE_DIGITS].to_owned()
    }

    /// The key that answers for `account`: the offered one or the first
    /// known one its log lists as a device's. Where it lists neither, none
    /// does until the offered key is added to it.
    pub fn listed(&self, account: &State) -> Option<Digest> {
        std::iter::once(self.kid())
            .chain(self.known.iter().copied())
            .find(|kid| device(account, kid).is_some())
    }

    /// The device key of `account` that `ending` signs in with. `account` is
    /// the one it names, as its log leaves it once the page has ended.
    pub fn signed_in<'a>(&self, ending: &Ending, account: &'a State) -> Result<&'a Key, Unsigned> {
        let (Ending::Done { attempt, .. } | Ending::None { attempt }) = ending;
        if !eq_ct(attempt, &self.attempt) {
            return Err(Unsigned::AnotherAttempt);
        }
        let Ending::Done {
            identifier, kid, ..
        } = ending
        else {
            return Err(Unsigned::NoPasskey);
        };
        if *identifier != account.identifier {
            return Err(Unsigned::AnotherAccount);
        }
        if *kid != self.kid() && !self.known.contains(kid) {
            return Err(Unsigned::UnknownKey);
        }
        device(account, kid).ok_or(Unsigned::NotListed)
    }
}

fn device<'a>(account: &'a State, kid: &Digest) -> Option<&'a Key> {
    account
        .key(kid)
        .filter(|key| matches!(key, Key::Device { .. }))
}

impl Ending {
    pub fn read(fragment: &str) -> Result<Self, Invalid> {
        if fragment.split('&').any(|part| part == "none") {
            let given = Parameters::of(fragment, &["none", "attempt"])?;
            return Ok(Self::None {
                attempt: given.need("attempt", bytes)?,
            });
        }
        let given = Parameters::of(fragment, &["done", "kid", "attempt"])?;
        Ok(Self::Done {
            identifier: given.need("done", Identifier::parse)?,
            kid: given.need("kid", digest)?,
            attempt: given.need("attempt", bytes)?,
        })
    }

    pub fn fragment(&self) -> String {
        match self {
            Self::Done {
                identifier,
                kid,
                attempt,
            } => format!(
                "done={identifier}&kid={kid}&attempt={}",
                b64::encode_url(attempt)
            ),
            Self::None { attempt } => format!("none&attempt={}", b64::encode_url(attempt)),
        }
    }
}
