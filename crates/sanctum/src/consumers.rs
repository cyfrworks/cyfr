// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum does about what became of others' things: an entry whose
//! active version is another one, or that is gone, and a run, a program's
//! session or a turn that ended. Each only takes away what stood on it.
//!
//! Whoever owns a kind of record here writes it with the payload that is
//! declared here for it, in the scope of the athanor the thing is of. A home
//! is built with a consumer once every kind it hears has an owner that emits
//! it: `sanctum.entry` is one of every home's, and `sanctum.run` joins them
//! with the first domain that owes a record of work that ended.

use std::collections::BTreeSet;
use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, RecordKind, Tx, WriteTx};
use prima::digest::Digest;
use prima::{Actor, AthanorId, EntryRef, Refusal, RunId, ScopeId, TurnId};
use serde::{Deserialize, Serialize};

use crate::cards::Withdrawal;
use crate::rows::{CardRow, CardState};
use crate::tables::{RowsMut, SanctumTables};
use crate::{Core, Entered, Reactions, Sanctum, deck, frames};

/// Owed when another version of an entry becomes the active one of an
/// athanor.
pub const ENTRY_ACTIVATED: RecordKind = RecordKind::new("compendium.entry.activated");
/// Owed when an entry is removed from an athanor.
pub const ENTRY_REMOVED: RecordKind = RecordKind::new("compendium.entry.removed");
/// Owed when a run has ended.
pub const RUN_ENDED: RecordKind = RecordKind::new("opus.run.ended");
/// Owed when a program's session has ended.
pub const PROGRAM_SESSION_ENDED: RecordKind = RecordKind::new("opus.session.ended");
/// Owed when a turn has ended.
pub const TURN_ENDED: RecordKind = RecordKind::new("aqua.turn.ended");

/// What an `ENTRY_ACTIVATED` record says. A record that says anything else
/// is not read as one that says less.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EntryActivated {
    /// At the version that is active from here on.
    pub entry: EntryRef,
    /// Its manifest.
    pub manifest: Digest,
    /// The manifest of the version that was active until here. None for an
    /// entry's first, which the record says: one without it is not read.
    #[serde(deserialize_with = "Option::deserialize")]
    pub replaced: Option<Digest>,
}

/// What an `ENTRY_REMOVED` record says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EntryRemoved {
    pub entry: EntryRef,
    /// The manifest of every version of it that was ever active there.
    pub manifests: Vec<Digest>,
}

/// What a `RUN_ENDED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct RunEnded {
    pub run: RunId,
}

/// What a `PROGRAM_SESSION_ENDED` record says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProgramSessionEnded {
    /// Its owner's own id for it.
    pub session: String,
}

/// What a `TURN_ENDED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnEnded {
    pub turn: TurnId,
}

/// The athanor `record` is of. None of these is of a shared thread or of the
/// home.
fn athanor_of(record: &Delivered<'_>) -> Option<AthanorId> {
    match record.scope() {
        Some(ScopeId::Athanor(athanor)) => Some(athanor),
        Some(ScopeId::Shared(_)) | None => None,
    }
}

/// Withdraws what waits for an answer to code that is no longer active, and
/// drops every answer for good that was given to it: it asks again, as the
/// code it is then. A frame that shows it ends.
pub(crate) struct EntryChanges(Arc<Core>);

impl EntryChanges {
    pub(crate) fn of(sanctum: &Sanctum) -> Self {
        Self(sanctum.core.clone())
    }

    /// Those of `manifests` that are not the active version's in `tx`: a
    /// version that was replaced and is active again keeps what it was
    /// given since.
    fn over<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
        entry: &EntryRef,
        manifests: impl IntoIterator<Item = Digest>,
    ) -> Result<Vec<Digest>, Refusal> {
        let core = &self.0;
        let active = match Reactions::new(core.clone()).enter(tx, record)? {
            Entered::Athanor(grant) => {
                let rows = tx.read_athanor(&grant);
                core.entries.manifest(&rows, &entry.unversioned())?
            }
            // Nothing runs in an athanor nobody may enter.
            Entered::Seats(_) | Entered::Nothing => None,
        };
        let over = manifests.into_iter().filter(|it| Some(*it) != active);
        Ok(over.collect())
    }
}

impl Consumer for EntryChanges {
    type Domain = SanctumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "sanctum.entry",
        subscribes: &[ENTRY_ACTIVATED, ENTRY_REMOVED],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
    };
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Some(athanor) = athanor_of(record) else {
            return Ok(Reaction::Done);
        };
        let (entry, over) = if record.is(ENTRY_ACTIVATED) {
            let EntryActivated {
                entry, replaced, ..
            } = record.read()?;
            let over = self.over(tx, record, &entry, replaced)?;
            (entry, over)
        } else {
            let EntryRemoved { entry, manifests } = record.read()?;
            let over = self.over(tx, record, &entry, manifests)?;
            (entry, over)
        };
        let rows = self.0.rows_mut(tx);
        let asked = |row: &CardRow| row.manifest.is_some_and(|it| over.contains(&it));
        frames::end_of_manifests(&rows, athanor, &entry, &over)?;
        for mut row in rows.cards_waiting(athanor)?.into_iter().filter(asked) {
            row.state = CardState::Withdrawn;
            deck::close(&rows, &mut row)?;
        }
        for manifest in &over {
            rows.drop_answers_to(athanor, manifest)?;
        }
        Ok(Reaction::Done)
    }
}

/// Withdraws the open cards of a run, a program's session or a turn that
/// ended, and leaves the ones that were left for their person. What was
/// disclosed to it is read by nobody any more, so a replaced credential's
/// envelope goes with the last disclosure that was of it.
#[cfg_attr(
    not(feature = "testkit"),
    expect(
        dead_code,
        reason = "no home is built with a consumer of what nobody emits"
    )
)]
pub(crate) struct EndedWork(Arc<Core>);

#[cfg_attr(
    not(feature = "testkit"),
    expect(
        dead_code,
        reason = "no home is built with a consumer of what nobody emits"
    )
)]
impl EndedWork {
    pub(crate) fn of(sanctum: &Sanctum) -> Self {
        Self(sanctum.core.clone())
    }
}

impl Consumer for EndedWork {
    type Domain = SanctumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "sanctum.run",
        subscribes: &[RUN_ENDED, PROGRAM_SESSION_ENDED, TURN_ENDED],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
    };
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let rows = self.0.rows_mut(tx);
        let athanor = athanor_of(record).map(|athanor| rows.athanor(athanor));
        let Some(athanor) = athanor.transpose()?.flatten() else {
            return Ok(Reaction::Done);
        };
        let person = athanor.person;
        let (asker, reader) = if record.is(RUN_ENDED) {
            let RunEnded { run } = record.read()?;
            let asker = Actor::Run {
                id: run,
                principal: person,
            };
            (Some(asker), format!("run:{run}"))
        } else if record.is(TURN_ENDED) {
            let TurnEnded { turn } = record.read()?;
            let asker = Actor::Turn { id: turn, person };
            (Some(asker), format!("turn:{turn}"))
        } else {
            // It asks as the run or the turn it is of, and reads as itself.
            let ProgramSessionEnded { session } = record.read()?;
            (None, format!("session:{session}"))
        };
        if let Some(asker) = asker {
            deck::withdraw(&self.0, tx, asker, Withdrawal::AskerEnded)?;
        }
        forget(&rows, athanor.id, &reader)?;
        Ok(Reaction::Done)
    }
}

/// Forgets what was disclosed to `reader`, or to one attempt of it
/// (`reader:attempt`), and drops the envelopes that only that kept: the ones
/// of a revision that was replaced and that nobody else reads.
fn forget(rows: &RowsMut<'_, '_>, athanor: AthanorId, reader: &str) -> Result<(), Refusal> {
    let its = |recipient: &str| {
        let rest = recipient.strip_prefix(reader);
        rest.is_some_and(|rest| rest.is_empty() || rest.starts_with(':'))
    };
    let (over, live): (Vec<_>, Vec<_>) = rows
        .disclosures(athanor)?
        .into_iter()
        .partition(|disclosed| its(&disclosed.recipient));
    for recipient in over.iter().map(|it| &it.recipient).collect::<BTreeSet<_>>() {
        rows.drop_disclosures(athanor, recipient)?;
    }
    let read: BTreeSet<_> = live.iter().map(|it| (it.entry, it.revision)).collect();
    for (entry, revision) in rows.envelopes(athanor)? {
        let current = rows.entry(entry)?.map(|entry| entry.revision);
        let replaced = current.is_some_and(|current| revision < current);
        if replaced && !read.contains(&(entry, revision)) {
            rows.drop_envelope(entry, revision)?;
        }
    }
    Ok(())
}
