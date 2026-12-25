// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum keeps, row by row, and the two ways it is reached: read in
//! any transaction, written in the writer's.
//!
//! Everything that decides reads and writes through these two traits. The
//! home's file stands behind them (`tables`), and a test's memory
//! (`testing`).

use arca::{Head, OutboxRecord, StoreError};
use prima::chat::Platform;
use prima::dest::Destination;
use prima::digest::Digest;
use prima::teller::{CredentialKind, Envelope};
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

/// Sanctum's rows as one transaction sees them.
pub(crate) trait Rows {
    fn person(&self, id: PersonId) -> Kept<Option<PersonRow>>;
    fn person_of(&self, account: &str) -> Kept<Option<PersonRow>>;
    /// How many people the home knows.
    fn people(&self) -> Kept<u64>;
    fn athanor_of(&self, person: PersonId) -> Kept<Option<AthanorRow>>;
    fn athanor(&self, id: AthanorId) -> Kept<Option<AthanorRow>>;
    fn session(&self, id: SessionId) -> Kept<Option<SessionRow>>;
    fn session_by(&self, token: &Digest) -> Kept<Option<SessionRow>>;
    /// A person's sessions that have not been ended.
    fn sessions_of(&self, person: PersonId) -> Kept<Vec<SessionRow>>;
    fn standing(&self, id: StandingId) -> Kept<Option<StandingRow>>;
    fn channel(&self, standing: StandingId) -> Kept<Option<ChannelRow>>;
    /// Every channel of the home.
    fn channels(&self) -> Kept<Vec<ChannelRow>>;
    fn entry(&self, id: EntryId) -> Kept<Option<EntryRow>>;
    /// An athanor's entries, by name.
    fn entries(&self, athanor: AthanorId) -> Kept<Vec<EntryRow>>;
    fn envelope(&self, entry: EntryId, revision: u64) -> Kept<Option<Envelope>>;
    fn card(&self, id: CardId) -> Kept<Option<CardRow>>;
    /// The changes to an athanor's cards after `seq`, in their order: 500
    /// at most, which is how far back the stream of them is read.
    fn card_events_after(&self, athanor: AthanorId, seq: u64) -> Kept<Vec<CardEvent>>;
    /// An athanor's cards that wait, in the order they last changed.
    fn cards_waiting(&self, athanor: AthanorId) -> Kept<Vec<CardRow>>;
    /// The card `asker` raised for its call `number`.
    fn card_asked(&self, athanor: AthanorId, asker: &str, number: u64) -> Kept<Option<CardRow>>;
    /// The place of the last change to any card.
    fn last_card_seq(&self) -> Kept<u64>;
    fn answer(&self, athanor: AthanorId, caller: &Digest, line: &str) -> Kept<Option<AnswerRow>>;
    fn frame(&self, id: FrameId) -> Kept<Option<FrameRow>>;
    /// The call that holds `idem` for `person`.
    fn decision_of(&self, person: PersonId, idem: &str) -> Kept<Option<DecisionRow>>;
    fn decision(&self, id: u64) -> Kept<Option<DecisionRow>>;
    fn last_decision(&self) -> Kept<u64>;
}

/// The same rows, in the writer's transaction.
pub(crate) trait RowsMut: Rows {
    fn add_person(&self, row: &PersonRow) -> Kept<()>;
    fn set_person(&self, row: &PersonRow) -> Kept<()>;
    fn add_athanor(&self, row: &AthanorRow) -> Kept<()>;
    fn add_session(&self, row: &SessionRow) -> Kept<()>;
    fn set_session(&self, row: &SessionRow) -> Kept<()>;
    fn add_standing(&self, row: &StandingRow) -> Kept<()>;
    fn set_standing(&self, row: &StandingRow) -> Kept<()>;
    fn add_channel(&self, row: &ChannelRow) -> Kept<()>;
    fn set_channel(&self, row: &ChannelRow) -> Kept<()>;
    fn add_entry(&self, row: &EntryRow) -> Kept<()>;
    fn set_entry(&self, row: &EntryRow) -> Kept<()>;
    fn add_envelope(
        &self,
        athanor: AthanorId,
        entry: EntryId,
        revision: u64,
        sealed: &Envelope,
    ) -> Kept<()>;
    fn add_card(&self, row: &CardRow) -> Kept<()>;
    fn set_card(&self, row: &CardRow) -> Kept<()>;
    /// Keeps one change to a card, at its place.
    fn add_card_event(&self, event: &CardEvent) -> Kept<()>;
    /// Keeps `row` in the place of any answer to the same line by the same
    /// caller.
    fn put_answer(&self, row: &AnswerRow) -> Kept<()>;
    fn add_frame(&self, row: &FrameRow) -> Kept<()>;
    fn set_frame(&self, row: &FrameRow) -> Kept<()>;
    /// Ends every frame opened in `session`.
    fn end_frames(&self, session: SessionId) -> Kept<()>;
    fn add_decision(&self, row: &DecisionRow) -> Kept<()>;
    fn set_decision(&self, row: &DecisionRow) -> Kept<()>;
    /// Owes a reaction in `athanor`, with what this transaction does.
    fn emit(&self, athanor: AthanorId, record: OutboxRecord) -> Kept<()>;
    /// Tells whoever watches `head` to look again, once this commits.
    fn signal(&self, head: Head);
}

/// What stands behind the rows: the home's file, or a test's memory.
pub(crate) trait Keeps: Send + Sync {
    fn reading<'t, 'x: 't>(&'t self, rows: arca::SecurityRead<'t, 'x>) -> Box<dyn Rows + 't>;
    fn writing<'t, 'x: 't>(&'t self, rows: arca::SecurityTx<'t, 'x>) -> Box<dyn RowsMut + 't>;
}
