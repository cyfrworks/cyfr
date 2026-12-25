// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum keeps, row by row. `tables` reads and writes them.

use arca::StoreError;
use prima::chat::Platform;
use prima::dest::Destination;
use prima::digest::Digest;
use prima::teller::CredentialKind;
use prima::{
    AthanorId, CardId, EntryId, EntryRef, FrameId, Ingress, PersonId, SessionId, StandingId,
};

use crate::frames::FrameBinding;
use crate::ops::system::Verdict;

pub(crate) type Kept<T> = Result<T, StoreError>;

/// One person the home knows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PersonRow {
    pub(crate) id: PersonId,
    /// The account's identifier at its directory.
    pub(crate) account: String,
    pub(crate) administrator: bool,
    /// Whether the home lets them in.
    pub(crate) admitted: bool,
    pub(crate) rev: u64,
    /// The account as its log last left it, verified here.
    pub(crate) log: String,
    /// When that log was last read.
    pub(crate) read_at: u64,
}

/// A person's one athanor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AthanorRow {
    pub(crate) id: AthanorId,
    pub(crate) person: PersonId,
    pub(crate) name: String,
    pub(crate) live: bool,
    pub(crate) rev: u64,
}

/// One signed-in session. The token itself is nowhere.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SessionRow {
    pub(crate) id: SessionId,
    pub(crate) token: Digest,
    pub(crate) person: PersonId,
    /// The address the browser signed in at.
    pub(crate) address: String,
    /// The account key that signed it in.
    pub(crate) signer: Digest,
    pub(crate) ingress: Ingress,
    pub(crate) expires_at: u64,
    pub(crate) ended: bool,
}

/// Whether a standing acts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum StandingState {
    Active,
    /// Why it waits: `unpaired`, until its chat sends the code.
    Suspended(String),
    Revoked,
}

/// What acts for a person who is not there. In this home: a paired chat.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StandingRow {
    pub(crate) id: StandingId,
    pub(crate) athanor: AthanorId,
    pub(crate) state: StandingState,
    pub(crate) rev: u64,
}

/// A pairing code that waits to be sent. Only its hash is kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PendingCode {
    pub(crate) hash: Digest,
    pub(crate) expires_at: u64,
    pub(crate) tries: u32,
}

/// One chat channel of a standing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ChannelRow {
    pub(crate) standing: StandingId,
    pub(crate) athanor: AthanorId,
    pub(crate) platform: Platform,
    /// The vault entry that holds the bot's token.
    pub(crate) bot: EntryId,
    /// The platform's own ids, once paired.
    pub(crate) chat: Option<String>,
    pub(crate) user: Option<String>,
    /// And its id of the message that held the code, which says nothing else.
    pub(crate) paired_by: Option<String>,
    pub(crate) allow_once: bool,
    pub(crate) code: Option<PendingCode>,
}

/// What is known of a credential. Its secret is in its envelopes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EntryRow {
    pub(crate) id: EntryId,
    pub(crate) athanor: AthanorId,
    pub(crate) name: String,
    pub(crate) kind: CredentialKind,
    pub(crate) destination: Destination,
    pub(crate) disclosable: bool,
    pub(crate) live: bool,
    pub(crate) revision: u64,
}

/// Which question a card asks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CardKind {
    Line,
    Fresh,
}

/// Where a card stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CardState {
    Open,
    Left,
    Settled,
    /// Settled, and what it allowed was done.
    Spent,
    Expired,
    Withdrawn,
}

/// One card.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CardRow {
    pub(crate) id: CardId,
    pub(crate) athanor: AthanorId,
    pub(crate) kind: CardKind,
    /// Who asked: a run or a turn for a line, the operation for a
    /// confirmation.
    pub(crate) asker: String,
    /// The asker's own number for the call. None for a confirmation.
    pub(crate) number: Option<u64>,
    /// Of exactly what is asked.
    pub(crate) digest: Digest,
    /// The code that asks a line, and what a standing answer to it names.
    pub(crate) manifest: Option<Digest>,
    pub(crate) line: Option<String>,
    /// The credential a line would attach.
    pub(crate) entry: Option<EntryId>,
    /// What the card shows, as JSON: a line's words and facts, or the
    /// request a confirmation's person signs.
    pub(crate) shown: String,
    pub(crate) revision: u64,
    pub(crate) state: CardState,
    pub(crate) verdict: Option<Verdict>,
    pub(crate) deadline: Option<u64>,
    /// The place of its last change among every change to any card.
    pub(crate) seq: u64,
}

/// One change to one card: what was so of it from then until its next.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CardEvent {
    /// Its place among every change to any card.
    pub(crate) seq: u64,
    pub(crate) athanor: AthanorId,
    pub(crate) card: CardId,
    pub(crate) revision: u64,
    pub(crate) state: CardState,
    pub(crate) verdict: Option<Verdict>,
    pub(crate) deadline: Option<u64>,
}

impl CardEvent {
    /// The change that left `row` as it is.
    pub(crate) fn of(row: &CardRow) -> Self {
        Self {
            seq: row.seq,
            athanor: row.athanor,
            card: row.id,
            revision: row.revision,
            state: row.state,
            verdict: row.verdict,
            deadline: row.deadline,
        }
    }
}

/// A standing answer to one kind of line by one caller.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AnswerRow {
    pub(crate) athanor: AthanorId,
    /// The manifest of the code that asks.
    pub(crate) caller: Digest,
    pub(crate) line: String,
    pub(crate) allow: bool,
    pub(crate) entry: Option<EntryId>,
    pub(crate) until: Option<u64>,
}

/// One open frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct FrameRow {
    pub(crate) id: FrameId,
    pub(crate) person: PersonId,
    pub(crate) athanor: AthanorId,
    pub(crate) session: SessionId,
    pub(crate) entry: EntryRef,
    pub(crate) manifest: Digest,
    pub(crate) binding: FrameBinding,
    pub(crate) expires_at: u64,
    pub(crate) open: bool,
}

/// One decision of the Gate. It holds what was asked by its digest and its
/// size, and never by its text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DecisionRow {
    pub(crate) id: u64,
    pub(crate) person: Option<PersonId>,
    /// Who acted, as JSON.
    pub(crate) actor: Option<String>,
    pub(crate) named: String,
    pub(crate) stream: bool,
    pub(crate) scope: Option<String>,
    pub(crate) digest: Digest,
    pub(crate) bytes: u64,
    pub(crate) idem: Option<String>,
    /// Whether the call holds its key: it was admitted, is made once, and
    /// did not end because its right had.
    pub(crate) keyed: bool,
    pub(crate) admitted: bool,
    /// Why it was refused, as JSON: by the Gate, or by its owner once it
    /// ended.
    pub(crate) refusal: Option<String>,
    pub(crate) at: u64,
    /// None while an admitted call has not ended.
    pub(crate) ended_at: Option<u64>,
    pub(crate) answer_bytes: u64,
}
