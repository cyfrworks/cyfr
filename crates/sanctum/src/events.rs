// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The records Sanctum owes the other domains, beside `ATHANOR_MADE` and
//! `CARD_SETTLED`: each by its kind and what it says.
//!
//! A home is built only of records somebody consumes, so a kind joins
//! `DOMAIN` with the commit that owes it. Everything else Sanctum changes
//! rises as a signal: nobody owes a reaction to it.

use arca::{Head, RecordKind};
use prima::{PersonId, SharedThreadId, StandingId};
use serde::{Deserialize, Serialize};

use crate::tables::RowsMut;

/// Owed when an archived athanor is to be erased, in its own scope. Every
/// domain deletes what it keeps there, and Sanctum the athanor last.
pub const ATHANOR_PURGING: RecordKind = RecordKind::new("sanctum.athanor.purging");

/// Owed when a closed shared thread nobody reads any more is to be erased,
/// in its own scope.
pub const SHARED_THREAD_PURGING: RecordKind = RecordKind::new("sanctum.shared_thread.purging");

/// Owed when a person's own place in the home, or one of the standings
/// that act for them, is suspended, given back or revoked.
pub const STANDING_CHANGED: RecordKind = RecordKind::new("sanctum.standing.changed");

/// Owed when a seat in a shared thread is given or taken away.
pub const SEAT_CHANGED: RecordKind = RecordKind::new("sanctum.seat.changed");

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

/// Says that a right to act changed, in the commit that changes it: whoever
/// watches the head of `STANDING_CHANGED` looks again. The record itself is
/// owed from the commit that gives it a consumer.
pub(crate) fn standing_changed(rows: &RowsMut<'_, '_>, changed: StandingChanged) {
    let _ = changed;
    rows.signal(Head::of(STANDING_CHANGED));
}

/// Says that a seat was given or taken away, in the commit that does it:
/// whoever watches the head of `SEAT_CHANGED` looks again. The record itself
/// is owed from the commit that gives it a consumer.
pub(crate) fn seat_changed(rows: &RowsMut<'_, '_>, changed: SeatChanged) {
    let _ = changed;
    rows.signal(Head::of(SEAT_CHANGED));
}
