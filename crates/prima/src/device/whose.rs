// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-home-proof/v1`: how a home shows which one it is.
//!
//! A home has one key that lasts, which its teller makes, keeps and uses, and
//! which signs nothing but `Statement`s. With one, the teller says at each
//! opening of the home, and again before the last one is over, which key
//! answers for the home for now. That one is drawn for the opening and kept
//! nowhere.
//!
//! Each connection that a device opens to a home begins with a `Question`,
//! before the device says anything else there, its name among it. What comes
//! back is the home's statement and, signed by the key that one names, the
//! question itself: the word the device drew for this connection, the address
//! it went to and, at a link's address, the tunnel key it came by. The device
//! holds both to the key it knows the home by. Where it knows none yet, as at
//! an address somebody typed, it keeps the answer and holds it to the key that
//! the home then names (`wire::Ways`).
//!
//! What that proves depends on the way:
//!
//! - By a link, that the home itself is at the other end. Whoever passes the
//!   question on to it comes by a tunnel key of their own, and the answer names
//!   that.
//! - At a domain, that the home answers to that name. Whoever holds the name and
//!   a certificate for it while the home still answers to it can pass the
//!   question on, and the answer back. What holds there is TLS.
//! - At this computer's own address, that the home runs there or is asked by a
//!   program that has the port.
//!
//! An answer says nothing of the home that whoever asked did not know: whose
//! key it is by is seen by those alone who have the key.

use std::fmt;

use crate::b64;
use crate::identity::Verifier;
use crate::identity::grammar::{Home, Invalid};
use crate::json::{MAX_SAFE_INTEGER, Members, Value, object};
use crate::link::{PeerKey, is_private_host};

use super::Signer;
use super::fields::{Fields, bytes, encoded, number, text, time, written};

/// The protocol an answer names, and what is signed for it.
pub const PROTOCOL: &str = "cyfr-home-proof/v1";

/// The protocol a statement is signed for.
pub const STATEMENT: &str = "cyfr-home-key/v1";

/// Where a home is asked, by a `GET`.
pub const PATH: &str = "/auth/whose";

pub const NONCE_BYTES: usize = 32;

/// The number of what this release reads of a home and a device to each other:
/// this protocol, the device's channel and whatever goes over it. A later
/// release that says something more has the next one, and reads whatever an
/// earlier one says. Each side learns the other's by the question and its
/// answer, and both speak the lower of the two: a member that nobody knows is
/// refused, everywhere. So the question's own form is for ever.
pub const READS: u64 = 1;

/// How long a statement is good after it was made.
pub const LASTS_MS: u64 = 24 * 60 * 60 * 1_000;

/// How far a device's clock may be ahead of a statement's end.
pub const TOLERANCE_MS: u64 = 5 * 60 * 1_000;

/// The public half of a home's lasting key, by which its devices know it.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct HomeKey([u8; 32]);

impl HomeKey {
    pub const fn of(key: [u8; 32]) -> Self {
        Self(key)
    }

    /// The key `text` spells: 32 bytes in unpadded base64url, in their one
    /// spelling.
    pub fn parse(text: &str) -> Option<Self> {
        b64::decode_url(text)?.try_into().ok().map(Self)
    }

    pub const fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

impl fmt::Display for HomeKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&b64::encode_url(&self.0))
    }
}

impl fmt::Debug for HomeKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

/// A home's word, by its lasting key, that another key answers for it for now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Statement {
    /// The key that answers.
    key: [u8; 32],
    /// When it does so no more.
    until: u64,
    sig: [u8; 64],
}

impl Statement {
    /// The bytes the lasting key signs for `key` until `until`.
    pub fn signing_bytes(key: &[u8; 32], until: u64) -> String {
        written(&object([
            ("protocol", STATEMENT.into()),
            ("key", encoded(key)),
            ("until", number(until)),
        ]))
    }

    /// The statement of the home whose lasting key is `home`, made at `now`.
    pub fn make(key: [u8; 32], now: u64, home: &dyn Signer) -> Self {
        let until = now.saturating_add(LASTS_MS).min(MAX_SAFE_INTEGER);
        let sig = home.sign(Self::signing_bytes(&key, until).as_bytes());
        Self { key, until, sig }
    }

    /// The statement whose parts came apart, as the teller answers them.
    pub const fn of(key: [u8; 32], until: u64, sig: [u8; 64]) -> Self {
        Self { key, until, sig }
    }

    pub const fn sig(&self) -> &[u8; 64] {
        &self.sig
    }

    /// The instant it is good no more from.
    pub const fn until(&self) -> u64 {
        self.until
    }

    fn read(value: &Value) -> Option<Self> {
        let fields = Fields::of(value, "statement").ok()?;
        fields.only(&["key", "until", "sig"], &[]).ok()?;
        Some(Self {
            key: fields.need("key", bytes).ok()?,
            until: fields.need("until", time).ok()?,
            sig: fields.need("sig", bytes).ok()?,
        })
    }

    fn to_json(&self) -> Value {
        object([
            ("key", encoded(&self.key)),
            ("until", number(self.until)),
            ("sig", encoded(&self.sig)),
        ])
    }
}

/// What a device asks as it opens one connection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Question {
    home: Home,
    peer: Option<PeerKey>,
    nonce: [u8; NONCE_BYTES],
    reads: u64,
}

impl Question {
    /// Whose `home` is, asked by one that reads as far as `reads`. `peer` is the
    /// tunnel key it is gone to by, and there is one at a link's address and at
    /// no other. `nonce` is drawn for this connection and for nothing else.
    pub fn new(
        home: Home,
        peer: Option<PeerKey>,
        nonce: [u8; NONCE_BYTES],
        reads: u64,
    ) -> Option<Self> {
        let is_by_link = is_private_host(home.host());
        let is_number = (1..=MAX_SAFE_INTEGER).contains(&reads);
        (is_by_link == peer.is_some() && is_number).then_some(Self {
            home,
            peer,
            nonce,
            reads,
        })
    }

    /// Where the question goes, as a request names it.
    pub fn target(&self) -> String {
        let nonce = b64::encode_url(&self.nonce);
        format!("{PATH}?nonce={nonce}&reads={}", self.reads)
    }

    /// The word that `query` asks by, which is all that follows the `?`, and how
    /// far the device reads.
    pub fn asked_by(query: &str) -> Option<([u8; NONCE_BYTES], u64)> {
        let (nonce, reads) = query.strip_prefix("nonce=")?.split_once("&reads=")?;
        let number: u64 = reads.parse().ok()?;
        let is_number = (1..=MAX_SAFE_INTEGER).contains(&number) && number.to_string() == reads;
        let nonce = b64::decode_url(nonce)?.try_into().ok()?;
        is_number.then_some((nonce, number))
    }

    /// The bytes that are signed for it by a home that reads as far as `reads`:
    /// the question in its canonical form, and that number.
    pub fn signing_bytes(&self, reads: u64) -> String {
        let mut members = Members::from([
            ("protocol".to_owned(), PROTOCOL.into()),
            ("home".to_owned(), self.home.as_str().into()),
            ("nonce".to_owned(), encoded(&self.nonce)),
            ("device_reads".to_owned(), number(self.reads)),
            ("home_reads".to_owned(), number(reads)),
        ]);
        if let Some(peer) = &self.peer {
            members.insert("peer".to_owned(), text(peer));
        }
        written(&Value::Object(members))
    }

    /// The answer of the home that made `statement` for the key `answers`.
    pub fn answer(&self, statement: Statement, reads: u64, answers: &dyn Signer) -> Answer {
        Answer {
            statement,
            reads,
            sig: answers.sign(self.signing_bytes(reads).as_bytes()),
        }
    }
}

/// Why an answer is not the home's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotIts {
    /// Another home answers, or none.
    AnotherKey,
    /// The statement is over, or the device's clock is ahead.
    Over,
    /// What is signed is another question: another connection's, another
    /// address's, or one that somebody passed on.
    AnotherQuestion,
}

impl NotIts {
    pub const fn name(self) -> &'static str {
        match self {
            Self::AnotherKey => "another_key",
            Self::Over => "over",
            Self::AnotherQuestion => "another_question",
        }
    }
}

/// What a home answers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Answer {
    statement: Statement,
    /// How far the home reads.
    reads: u64,
    sig: [u8; 64],
}

impl Answer {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "answer")?;
        fields.protocol(PROTOCOL)?;
        fields.only(&["protocol", "statement", "reads", "sig"], &[])?;
        Ok(Self {
            statement: fields.need("statement", Statement::read)?,
            reads: fields.need("reads", |value| time(value).filter(|reads| *reads > 0))?,
            sig: fields.need("sig", bytes)?,
        })
    }

    pub fn to_json(&self) -> Value {
        object([
            ("protocol", PROTOCOL.into()),
            ("statement", self.statement.to_json()),
            ("reads", number(self.reads)),
            ("sig", encoded(&self.sig)),
        ])
    }

    /// How far the home reads, once it is known to be the home's.
    pub const fn reads(&self) -> u64 {
        self.reads
    }

    /// Whether the home whose lasting key is `key` answered `question`, by
    /// `now`. The checks are made in the order of `NotIts`.
    pub fn is_of(
        &self,
        key: &HomeKey,
        question: &Question,
        now: u64,
        verifier: &dyn Verifier,
    ) -> Result<(), NotIts> {
        let Statement {
            key: by,
            until,
            sig,
        } = &self.statement;
        let said = Statement::signing_bytes(by, *until);
        if !verifier.ed25519(key.as_bytes(), said.as_bytes(), sig) {
            return Err(NotIts::AnotherKey);
        }
        if now >= until.saturating_add(TOLERANCE_MS) {
            return Err(NotIts::Over);
        }
        let asked = question.signing_bytes(self.reads);
        if !verifier.ed25519(by, asked.as_bytes(), &self.sig) {
            return Err(NotIts::AnotherQuestion);
        }
        Ok(())
    }
}
