// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The records Sanctum owes the other domains, beside `ATHANOR_MADE` and
//! `CARD_SETTLED`: each by its kind and what it says.
//!
//! `DOMAIN` lists every kind. Everything else Sanctum changes rises as a
//! signal: nobody owes a reaction to it.

use arca::{OutboxRecord, RecordKind, StoreError};
use prima::digest::encode_hex;
use prima::{AthanorId, Mark, PersonId, Revision, SharedThreadId, StandingId};
use serde::{Deserialize, Serialize};

use crate::rows::Kept;
use crate::tables::RowsMut;

/// Owed to every live athanor at each opening of the home, in its own scope:
/// whoever puts something of a release in every one of them brings this one
/// what is new.
pub const ATHANOR_FOLLOW: RecordKind = RecordKind::new("sanctum.athanor.follow");

/// Owed when an archived athanor is to be erased, in its own scope. Every
/// domain deletes what it keeps there, and Sanctum the athanor last.
pub const ATHANOR_PURGING: RecordKind = RecordKind::erasing("sanctum.athanor.purging");

/// Owed when a closed shared thread nobody reads any more is to be erased,
/// in its own scope.
pub const SHARED_THREAD_PURGING: RecordKind = RecordKind::erasing("sanctum.shared_thread.purging");

/// Owed when a person's own place in the home, or one of the standings
/// that act for them, is suspended, given back or revoked, in the scope of
/// their athanor. One that takes the place away finds the athanor shut.
pub const STANDING_CHANGED: RecordKind = RecordKind::new("sanctum.standing.changed");

/// Owed when a seat in a shared thread is given or taken away, in the
/// thread's scope.
pub const SEAT_CHANGED: RecordKind = RecordKind::new("sanctum.seat.changed");

/// Owed by every commit that takes authority away, in the home's own scope: how
/// far the home came with it.
pub const AUTHORITY_REDUCED: RecordKind = RecordKind::new("sanctum.authority.reduced");

/// A person's account is read again, in their athanor's scope: what waited
/// while the home could not believe what it had of it goes on.
pub const PERSON_RESUMED: RecordKind = RecordKind::new("sanctum.person.resumed");

/// What became of a right to act.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StandingChange {
    Suspended,
    Reenabled,
    Revoked,
}

/// What a `STANDING_CHANGED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct StandingChanged {
    pub person: PersonId,
    /// The standing that changed. None for the person's own place in the
    /// home, which every standing of theirs follows.
    pub standing: Option<StandingId>,
    pub change: StandingChange,
}

/// What a `SEAT_CHANGED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SeatChanged {
    pub thread: SharedThreadId,
    pub person: PersonId,
    /// Whether they sit there now.
    pub seated: bool,
}

/// Owes the record that a right to act changed, in the commit that changes
/// it and in the scope of its person's `athanor`. `rev` is the revision of the
/// row that says so, the standing's own or its person's: each change is one
/// record.
pub(crate) fn standing_changed(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    changed: StandingChanged,
    rev: u64,
) -> Kept<()> {
    let source = changed.standing.map(|standing| standing.to_string());
    let record = OutboxRecord {
        kind: STANDING_CHANGED,
        source_id: source.unwrap_or_else(|| changed.person.to_string()),
        source_revision: Revision(rev),
        payload: serde_json::to_value(changed).map_err(|_| StoreError::Internal)?,
    };
    rows.emit(athanor, record)
}

/// Owes the record that what waits of `person`'s goes on, in the commit that
/// has it do so. Each pause that ends is one record, however soon after another
/// it does: `nth` tells them apart.
pub(crate) fn person_resumed(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    person: PersonId,
    nth: [u8; 10],
) -> Kept<()> {
    let record = OutboxRecord {
        kind: PERSON_RESUMED,
        source_id: format!("{person}:{}", encode_hex(&nth)),
        source_revision: Revision(1),
        payload: serde_json::Value::Object(serde_json::Map::new()),
    };
    rows.emit(athanor, record)
}

/// Owes the record that a seat was given or taken away, in the commit that
/// does it and in the scope of its thread. `rev` is the thread's revision with
/// that seat changed: each change is one record.
pub(crate) fn seat_changed(rows: &RowsMut<'_, '_>, changed: SeatChanged, rev: u64) -> Kept<()> {
    let record = OutboxRecord {
        kind: SEAT_CHANGED,
        source_id: changed.thread.to_string(),
        source_revision: Revision(rev),
        payload: serde_json::to_value(changed).map_err(|_| StoreError::Internal)?,
    };
    rows.emit_shared(changed.thread, record)
}

/// The record of a commit that takes authority away, by which
/// the home came as far as `mark`: each such commit is one record.
pub(crate) fn authority_reduced(mark: Mark) -> Kept<OutboxRecord> {
    Ok(OutboxRecord {
        kind: AUTHORITY_REDUCED,
        source_id: "home".to_owned(),
        source_revision: Revision(mark.authority_rev),
        payload: serde_json::to_value(mark).map_err(|_| StoreError::Internal)?,
    })
}
