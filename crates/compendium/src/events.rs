// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The records Compendium owes the other domains, each by its kind and what
//! it says, and the signals that only wake a reader.

use arca::{Head, OutboxRecord, RecordKind, ScopedTx};
use prima::digest::{Digest, encode_hex};
use prima::{Actor, Class, EntryRef, PersonId, Reason, Refusal, Revision, RunId, ThreadId};
use serde::{Deserialize, Serialize};

/// Owed when another version of an entry becomes the one that runs. What was
/// answered under another manifest is not an answer to this one.
pub const ENTRY_ACTIVATED: RecordKind = RecordKind::new("compendium.entry.activated");
/// Owed when an entry is removed with every version of it.
pub const ENTRY_REMOVED: RecordKind = RecordKind::new("compendium.entry.removed");
/// Owed when a build order has ended, however it did.
pub const BUILD_ENDED: RecordKind = RecordKind::new("compendium.build.ended");
/// Owed when a page says to its person's Aqua what it keeps. The first
/// that is consumed is told all that was said until then, and the others find
/// nothing.
pub const FRAME_SENT: RecordKind = RecordKind::new("compendium.frame.sent");

/// Rises when a version is stored.
pub const ENTRY_PUBLISHED: Head = Head::new("compendium.entry.published");
/// Rises when what a frame keeps changes, or a shared thread's page does.
pub const FRAME_STATE: Head = Head::new("compendium.frame_state");
/// Rises when a person's layout changes.
pub const LAYOUT: Head = Head::new("compendium.layout.changed");

/// What an `ENTRY_ACTIVATED` record says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EntryActivated {
    /// At the version that runs now.
    pub entry: EntryRef,
    pub manifest: Digest,
    /// The manifest of the version that ran until now. None for an entry's
    /// first, and for one whose version is no longer stored.
    pub replaced: Option<Digest>,
}

/// What an `ENTRY_REMOVED` record says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EntryRemoved {
    pub entry: EntryRef,
    /// Of every version that went.
    pub manifests: Vec<Digest>,
}

/// What a `BUILD_ENDED` record says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BuildEnded {
    pub build: RunId,
    /// At the version it was to make.
    pub entry: EntryRef,
    /// Whoever ordered it: a turn waits for its own.
    pub by: Actor,
    /// Whether that version is stored now.
    pub built: bool,
}

/// What a `FRAME_SENT` record says. What was said is `Frames::takes_sent`'s.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FrameSent {
    pub thread: ThreadId,
    /// Whose thread it is.
    pub person: PersonId,
}

/// Bytes nobody else has.
pub(crate) fn random() -> Result<[u8; 10], Refusal> {
    let mut bytes = [0; 10];
    getrandom::fill(&mut bytes).map_err(|_| {
        Refusal::new(
            Class::Unavailable,
            Reason::new("no_randomness"),
            "Something went wrong.",
        )
    })?;
    Ok(bytes)
}

/// Owes `payload` about `of`, with the commit of `rows`. An entry can go and
/// come back, so each record is told from every other by more than its name.
pub(crate) fn owe<P: Serialize>(
    rows: &impl ScopedTx,
    kind: RecordKind,
    of: &str,
    revision: Revision,
    payload: &P,
) -> Result<(), Refusal> {
    const UNWRITABLE: Refusal = Refusal::new(
        Class::Internal,
        Reason::new("record_unwritable"),
        "Something went wrong.",
    );
    rows.emit(OutboxRecord {
        kind,
        source_id: format!("{of}/{}", encode_hex(&random()?)),
        source_revision: revision,
        payload: serde_json::to_value(payload).map_err(|_| UNWRITABLE)?,
    })?;
    Ok(())
}
