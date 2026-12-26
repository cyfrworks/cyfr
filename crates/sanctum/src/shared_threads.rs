// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shared threads as places people sit in: which there are, and who has a
//! seat in each. What is said in one is its owner's to keep.
//!
//! Every seat is equal. Whoever sits in a thread renames it, seats someone
//! of the home, takes a seat away or leaves, and nobody closes it for the
//! others: it closes when the last of them has gone.

use std::sync::Arc;

use arca::{AthanorGrant, SeatCheck, StandingRev, Tx, WriteTx};
use prima::{PersonId, Refusal, SharedThreadId};

use crate::Core;
use crate::gate::NOWHERE;
use crate::live::Live;
use crate::tables::Rows;

/// What taking a seat away left.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unseated {
    /// Whether anyone still sits there. A thread nobody sits in is closed.
    pub open: bool,
}

pub struct SharedThreads {
    core: Arc<Core>,
}

impl SharedThreads {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Makes a thread with its maker seated in it, in the transaction that
    /// holds their athanor open.
    pub fn make<'x>(
        &self,
        tx: &WriteTx<'x>,
        maker: &AthanorGrant<'x>,
        title: &str,
    ) -> Result<SharedThreadId, Refusal> {
        todo!()
    }

    /// The one thread two people have between them: made when they have
    /// none, and opened again when it had closed.
    pub fn pair<'x>(
        &self,
        tx: &WriteTx<'x>,
        one: &AthanorGrant<'x>,
        other: PersonId,
    ) -> Result<SharedThreadId, Refusal> {
        todo!()
    }

    pub fn rename<'x>(
        &self,
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        title: &str,
    ) -> Result<(), Refusal> {
        todo!()
    }

    /// Seats someone the home lets in. Whoever is seated there from now on
    /// is another audience: the thread's audience revision rises.
    pub fn add<'x>(
        &self,
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        person: PersonId,
    ) -> Result<(), Refusal> {
        todo!()
    }

    /// Takes `person`'s seat away. They read nothing written after this
    /// commit.
    pub fn remove<'x>(
        &self,
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        person: PersonId,
    ) -> Result<Unseated, Refusal> {
        todo!()
    }

    /// Gives up the seat, which is used up with it.
    pub fn leave<'x>(&self, tx: &WriteTx<'x>, seat: SeatCheck<'x>) -> Result<Unseated, Refusal> {
        todo!()
    }

    /// Everyone seated in the thread of `seat`, as `tx` has them: the
    /// readers a write into it is cleared against (`Flow::clear`).
    pub fn people<'x>(
        &self,
        tx: &impl Tx<'x>,
        seat: &SeatCheck<'x>,
    ) -> Result<Vec<PersonId>, Refusal> {
        todo!()
    }
}

/// What is decided of seats: the judge that ships reads the home's rows, and a
/// test's answers what the test told it.
pub(crate) trait Seats: Send + Sync {
    /// Whether `person` sits in `thread`, as `rows` have it.
    fn seated(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal>;
}

impl Seats for Live {
    fn seated(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        Err(NOWHERE)
    }
}
