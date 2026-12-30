// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum does about what became of others' things: an entry whose
//! active version is another one or none, or that is gone, and a run, a program's
//! session or a turn that ended. Each only takes away what stood on it.
//!
//! Whoever owns a kind of record here writes it with the payload that is
//! declared here for it, in the scope of the athanor the thing is of. A home
//! has both consumers, whoever of those owners is there yet.

use std::collections::BTreeSet;
use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, RecordKind, Tx, WriteTx};
use prima::digest::Digest;
use prima::{Actor, AthanorId, EntryRef, Refusal, RunId, ScopeId, TurnId};
use serde::{Deserialize, Serialize};

use crate::cards::{Withdrawal, sessions_of};
use crate::rows::{CardRow, CardState};
use crate::tables::{RowsMut, SanctumTables};
use crate::{Core, Entered, Reactions, Sanctum, deck, vault};

/// Owed when another version of an entry becomes the active one of an
/// athanor.
pub const ENTRY_ACTIVATED: RecordKind = RecordKind::new("compendium.entry.activated");
/// Owed when no version of an entry is active in an athanor any more, and all
/// of them are kept.
pub const ENTRY_DEACTIVATED: RecordKind = RecordKind::new("compendium.entry.deactivated");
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

/// What an `ENTRY_DEACTIVATED` record says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EntryDeactivated {
    pub entry: EntryRef,
    /// The manifest of the version that was active until here.
    pub manifest: Digest,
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
    /// The version of its program that ended with it, where it was the last
    /// session of that version and no other is ever opened of it. What a
    /// program is shown is shown to a version, which its sessions share.
    pub over: Option<ProgramVersion>,
}

/// A program at one version, as a `Reader::Session` names both.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProgramVersion {
    pub server: String,
    pub epoch: u64,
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
/// code it is then.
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
        subscribes: &[ENTRY_ACTIVATED, ENTRY_DEACTIVATED, ENTRY_REMOVED],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
        undone: "Cards and standing answers for a version that is no longer used were not withdrawn.",
    };
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Some(athanor) = athanor_of(record) else {
            return Ok(Reaction::Done);
        };
        let over = if record.is(ENTRY_ACTIVATED) {
            let EntryActivated {
                entry, replaced, ..
            } = record.read()?;
            self.over(tx, record, &entry, replaced)?
        } else if record.is(ENTRY_DEACTIVATED) {
            let EntryDeactivated { entry, manifest } = record.read()?;
            self.over(tx, record, &entry, [manifest])?
        } else {
            let EntryRemoved { entry, manifests } = record.read()?;
            self.over(tx, record, &entry, manifests)?
        };
        let rows = self.0.rows_mut(tx);
        let asked = |row: &CardRow| row.manifest.is_some_and(|it| over.contains(&it));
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
pub(crate) struct EndedWork(Arc<Core>);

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
        undone: "Cards of a run, a turn or a session that ended were not withdrawn.",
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
            (Some(asker), Some(format!("run:{run}")))
        } else if record.is(TURN_ENDED) {
            let TurnEnded { turn } = record.read()?;
            let asker = Actor::Turn { id: turn, person };
            (Some(asker), Some(format!("turn:{turn}")))
        } else {
            // It asks as the run or the turn it is of, and reads as its
            // program's version does.
            let ProgramSessionEnded { over, .. } = record.read()?;
            let over = over.map(|it| sessions_of(athanor.id, &it.server, it.epoch));
            (None, over)
        };
        if let Some(asker) = asker {
            deck::withdraw(&self.0, tx, asker, Withdrawal::AskerEnded)?;
        }
        if let Some(reader) = reader {
            forget(&rows, athanor.id, &reader)?;
        }
        Ok(Reaction::Done)
    }
}

/// Whether `recipient` is `reader`, or a part of it: what is behind the
/// reader's name begins with a `:`.
fn is_of(recipient: &str, reader: &str) -> bool {
    let rest = recipient.strip_prefix(reader);
    rest.is_some_and(|rest| rest.is_empty() || rest.starts_with(':'))
}

/// Forgets what was disclosed to `reader`, or to one attempt of it
/// (`reader:attempt`), and drops the envelopes that only that kept.
fn forget(rows: &RowsMut<'_, '_>, athanor: AthanorId, reader: &str) -> Result<(), Refusal> {
    let shown = rows.disclosures(athanor)?.into_iter();
    let shown = shown.map(|it| it.recipient);
    let over: BTreeSet<_> = shown.filter(|it| is_of(it, reader)).collect();
    for recipient in &over {
        rows.drop_disclosures(athanor, recipient)?;
    }
    Ok(vault::drop_unread(rows, athanor)?)
}

#[cfg(test)]
mod tests {
    use prima::Generation;
    use prima::teller::SessionOwner;

    use super::*;
    use crate::Reader;
    use crate::cards::recipient;

    /// What one was shown goes with it alone, however alike another's names
    /// and numbers begin.
    #[test]
    fn nothing_is_forgotten_of_a_reader_whose_name_only_begins_the_same() {
        let athanor = |n: u8| AthanorId::mint(1, [n; 10]);
        let mut versions = Vec::new();
        for of in [athanor(1), athanor(2)] {
            for server in ["mcp_1", "mcp_10", "mcp_1:3", "mcp_1:3:4", "mcp", "", ":"] {
                versions.extend([1, 3, 10, 11, 33].map(|epoch| (of, server, epoch)));
            }
        }
        for (of, server, epoch) in &versions {
            for (generation, boot) in [(1, "bb_1"), (10, "bb_1:1"), (3, "")] {
                let shown = recipient(&Reader::Session(SessionOwner {
                    athanor: *of,
                    server: (*server).to_owned(),
                    generation,
                    epoch: *epoch,
                    boot: boot.to_owned(),
                }));
                for over in &versions {
                    let is_it = over == &(*of, *server, *epoch);
                    let over = sessions_of(over.0, over.1, over.2);
                    assert_eq!(is_of(&shown, &over), is_it, "{shown} of {over}");
                }
            }
        }
        let run = |n: u8| RunId::mint(1, [n; 10]);
        for attempt in [1, 10] {
            let attempt = Generation::new(attempt).unwrap();
            let shown = recipient(&Reader::Attempt {
                run: run(1),
                attempt,
            });
            assert!(is_of(&shown, &format!("run:{}", run(1))));
            assert!(!is_of(&shown, &format!("run:{}", run(2))));
        }
        assert!(!is_of("run:1:10", "run:1:1"));
    }
}
