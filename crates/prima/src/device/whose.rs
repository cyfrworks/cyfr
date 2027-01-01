// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-home-proof/v1`: how a home shows which one it is.
//!
//! A home draws one key when it is first opened and keeps it with its rows,
//! and every device it lets in is told the public half
//! (`wire::FromHome::Admitted`). A device that knows a home's key asks on each
//! connection it opens, before it says anything else there, whose it is. It
//! names a word that nobody was asked by before. What comes back is signed by
//! the home's key over that word, the address the device went to and, at a
//! link's address, the tunnel key it came by.
//!
//! So an answer is good for the one connection it was asked on. Whoever
//! passes the question on to the home is at another address, or comes by a
//! tunnel key of their own, and the answer names that.
//!
//! The answer says nothing of the home that whoever asked did not know: whose
//! key signed it is seen by those alone who have the key.

use crate::b64;
use crate::identity::Verifier;
use crate::identity::grammar::{Home, Invalid};
use crate::json::{Members, Value, object};
use crate::link::{PeerKey, is_private_host};

use super::Signer;
use super::fields::{Fields, bytes, encoded, text, written};

/// The protocol a question and its answer name.
pub const PROTOCOL: &str = "cyfr-home-proof/v1";

/// Where a home is asked, by a `GET` with the word as `nonce`.
pub const PATH: &str = "/auth/whose";

pub const NONCE_BYTES: usize = 32;

/// What a device asks on one connection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Question {
    home: Home,
    peer: Option<PeerKey>,
    nonce: [u8; NONCE_BYTES],
}

impl Question {
    /// Whose `home` is. `peer` is the tunnel key it is gone to by, and there
    /// is one at a link's address and at no other. `nonce` is drawn for this
    /// connection and for nothing else.
    pub fn new(home: Home, peer: Option<PeerKey>, nonce: [u8; NONCE_BYTES]) -> Option<Self> {
        let is_by_link = is_private_host(home.host());
        (is_by_link == peer.is_some()).then_some(Self { home, peer, nonce })
    }

    /// Where the question goes, as a request names it.
    pub fn target(&self) -> String {
        format!("{PATH}?nonce={}", b64::encode_url(&self.nonce))
    }

    /// The word that `query`, which is all that follows the `?`, asks by.
    pub fn asked_by(query: &str) -> Option<[u8; NONCE_BYTES]> {
        b64::decode_url(query.strip_prefix("nonce=")?)?
            .try_into()
            .ok()
    }

    /// The bytes the home's key signs: the question in its canonical form.
    pub fn signing_bytes(&self) -> String {
        let mut members = Members::from([
            ("protocol".to_owned(), PROTOCOL.into()),
            ("home".to_owned(), self.home.as_str().into()),
            ("nonce".to_owned(), encoded(&self.nonce)),
        ]);
        if let Some(peer) = &self.peer {
            members.insert("peer".to_owned(), text(peer));
        }
        written(&Value::Object(members))
    }

    /// The answer of the home whose key is `home`.
    pub fn answer(&self, home: &dyn Signer) -> Answer {
        Answer(home.sign(self.signing_bytes().as_bytes()))
    }
}

/// What a home answers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Answer([u8; 64]);

impl Answer {
    pub fn read(value: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(value, "answer")?;
        fields.protocol(PROTOCOL)?;
        fields.only(&["protocol", "sig"], &[])?;
        Ok(Self(fields.need("sig", bytes)?))
    }

    pub fn to_json(&self) -> Value {
        object([("protocol", PROTOCOL.into()), ("sig", encoded(&self.0))])
    }

    /// Whether the home whose public key is `key` answered `question` with
    /// it.
    pub fn is_of(&self, key: &[u8; 32], question: &Question, verifier: &dyn Verifier) -> bool {
        verifier.ed25519(key, question.signing_bytes().as_bytes(), &self.0)
    }
}
