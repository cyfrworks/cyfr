// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Cards: the one place that asks a person to decide what only they may.
//!
//! A card is a row, raised in its asker's own transaction. Everyone who
//! shows cards reads the same row, everyone settles it with
//! `system.settle`, and which surface may give which verdict is decided
//! here.

use std::sync::Arc;

use arca::WriteTx;
use prima::dest::Destination;
use prima::digest::Digest;
use prima::teller::{Binding, Envelope};
use prima::{Actor, CardId, Generation, PersonId, Refusal, StandingId};

use crate::Core;

/// What a guarded call is about to do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LineKind {
    /// A request that carries no credential.
    Http { host: String },
    /// A request a credential is attached to, for the manifest's `need`.
    Credential {
        need: String,
        destination: Destination,
    },
}

/// One guarded call, asked about once: the same number with the same digest
/// is the same question, and with another it is refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Line {
    /// The run or the turn that asks.
    pub by: Actor,
    /// Its own number for the call, from 1.
    pub number: u64,
    /// The code that asks: another manifest is another asker.
    pub manifest: Digest,
    /// Of exactly what is about to be done.
    pub digest: Digest,
    pub kind: LineKind,
    /// What is shown of it.
    pub facts: Vec<Fact>,
}

/// One labelled fact on a card. What an outsider wrote is `untrusted`, and
/// shown as text that may say anything.
#[derive(Clone, PartialEq, Eq)]
pub struct Fact {
    pub label: String,
    pub value: String,
    pub untrusted: bool,
}

prima::lengths_only! {
    Fact { label, value }
}

/// What is decided of a line.
#[must_use]
pub enum Checked {
    /// Do it, once.
    Allowed(Allowed),
    /// A card waits for the person. Its settling is an outbox record.
    Asked(CardId),
    Refused(Refusal),
}

/// Permission for one call. It is not copied, and what uses it takes it:
///
/// ```compile_fail,E0382
/// fn twice(allowed: sanctum::cards::Allowed) {
///     drop(allowed);
///     drop(allowed);
/// }
/// ```
#[must_use]
pub struct Allowed {
    pub(crate) line: Digest,
    /// The credential to attach and the opening that asks, for a line that
    /// names one.
    pub(crate) credential: Option<Box<Attachable>>,
}

/// A credential as it is handed to the teller, which alone opens it.
pub(crate) struct Attachable {
    pub(crate) generation: Generation,
    pub(crate) binding: Binding,
    pub(crate) envelope: Envelope,
}

/// A person signed for this change, and the signature is used up.
#[derive(Debug)]
#[must_use]
pub struct Confirmed {
    pub(crate) person: PersonId,
    pub(crate) digest: Digest,
}

impl Confirmed {
    pub fn person(&self) -> PersonId {
        self.person
    }

    /// Of what they signed.
    pub fn digest(&self) -> Digest {
        self.digest
    }
}

/// Why a card nobody settled goes away.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Withdrawal {
    /// The run, turn or frame that asked has ended.
    AskerEnded,
    /// The change it was for is no longer the one it showed.
    Superseded,
}

pub struct Cards {
    core: Arc<Core>,
}

impl Cards {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Decides a guarded call: by a standing answer, by what was already
    /// answered to this very question, or by raising a card in `tx`.
    pub fn check(&self, tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        self.core.judge.line(&self.core, tx, line)
    }

    /// Ends every open card `asker` raised.
    pub fn withdraw(&self, tx: &WriteTx<'_>, asker: Actor, why: Withdrawal) -> Result<(), Refusal> {
        todo!()
    }

    /// What a chat's own pairing allows: one request to its platform with
    /// its bot's token.
    pub async fn channel(&self, channel: StandingId) -> Result<Allowed, Refusal> {
        todo!()
    }
}
