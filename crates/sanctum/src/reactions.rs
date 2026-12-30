// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a consumer of an outbox record may touch.

use std::sync::Arc;

use arca::{AthanorGrant, Delivered, EndingCap, PurgeCap, SeatCheck, WriteTx};
use prima::{Class, PersonId, Reason, Refusal, ScopeId, SharedThreadId};

use crate::Core;
use crate::events::{SEAT_CHANGED, SeatChanged};
use crate::live::{Live, whose};
use crate::rows::{AthanorState, ThreadState};
use crate::tables::Rows;

/// Where the record's scope can be entered.
pub enum Entered<'x> {
    Athanor(AthanorGrant<'x>),
    /// Every seat of a shared thread. None are left when everyone has.
    Seats(Vec<SeatCheck<'x>>),
    /// The scope is gone, or the record is the home's own.
    Nothing,
}

/// `person`, as whom what they had begun in `thread` is ended, whether or not
/// they sit there by now, and whoever else does. None of a thread that is not
/// there or is being erased, which has everything of it deleted, and none of
/// somebody the home never knew.
pub(crate) fn ending<'x>(
    core: &Core,
    tx: &WriteTx<'x>,
    thread: SharedThreadId,
    person: PersonId,
) -> Result<Option<EndingCap<'x>>, Refusal> {
    let known = core.judge.ends(&core.rows(tx), thread, person)?;
    Ok(known.then(|| EndingCap::mint(&core.cap, tx, thread, person)))
}

pub struct Reactions {
    core: Arc<Core>,
}

impl Reactions {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Where a consumer of `record` may work, in the transaction it was
    /// handed the record in: the athanor the record is of, while it is live
    /// and the home lets its person in, or the seat of everyone who sits in
    /// the shared thread it is of.
    pub fn enter<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
    ) -> Result<Entered<'x>, Refusal> {
        let id = match record.scope() {
            Some(ScopeId::Athanor(id)) => id,
            Some(ScopeId::Shared(thread)) => {
                let sitting = self.core.judge.sitting(&self.core.rows(tx), thread)?;
                let seats = sitting.into_iter().map(|(seated, standing)| {
                    SeatCheck::mint(&self.core.cap, tx, thread, seated.person, standing)
                });
                return Ok(Entered::Seats(seats.collect()));
            }
            None => return Ok(Entered::Nothing),
        };
        let rows = self.core.rows(tx);
        let Some(athanor) = rows.athanor(id)? else {
            return Ok(Entered::Nothing);
        };
        match whose(&rows, athanor.person, None) {
            Ok(found) if found.athanor == id => {
                let standing = found.standing;
                let grant = AthanorGrant::mint(&self.core.cap, tx, id, standing);
                Ok(Entered::Athanor(grant))
            }
            Ok(_) => Ok(Entered::Nothing),
            // The right is gone. Anything else is the home's own trouble, and
            // the record is owed again.
            Err(why) if why.class == Class::Unauthenticated => Ok(Entered::Nothing),
            Err(why) => Err(why),
        }
    }

    /// Whoever lost their seat by `record`, for a consumer of `SEAT_CHANGED`:
    /// what they had begun there by then is what they began at an older
    /// revision of the thread than the record's. They may sit there again,
    /// and what they began since is not. None where nobody lost a seat, and
    /// once the thread is being erased.
    pub fn left<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
    ) -> Result<Option<EndingCap<'x>>, Refusal> {
        let Some(ScopeId::Shared(thread)) = record.scope() else {
            return Ok(None);
        };
        if !record.is(SEAT_CHANGED) {
            return Ok(None);
        }
        let SeatChanged {
            thread: of,
            person,
            seated,
        } = record.read()?;
        if seated || of != thread {
            return Ok(None);
        }
        ending(&self.core, tx, thread, person)
    }

    /// For a consumer of a `…purging` record, once `tx` shows the scope is
    /// being erased.
    pub fn purge<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
    ) -> Result<PurgeCap<'x>, Refusal> {
        const NOT_ERASING: Refusal = Refusal::new(
            Class::Forbidden,
            Reason::new("scope_not_purging"),
            "Nothing is being erased there.",
        );
        let rows = self.core.rows(tx);
        let scope = record.scope().ok_or(NOT_ERASING)?;
        let erasing = match scope {
            ScopeId::Athanor(id) => rows
                .athanor(id)?
                .is_some_and(|row| row.state == AthanorState::Purging),
            ScopeId::Shared(id) => rows
                .thread(id)?
                .is_some_and(|row| row.state == ThreadState::Purging),
        };
        if erasing {
            Ok(PurgeCap::mint(&self.core.cap, tx, scope))
        } else {
            Err(NOT_ERASING)
        }
    }
}

/// What is decided for whoever reacts to a record.
pub(crate) trait Reacting: Send + Sync {
    /// Whether what `person` had begun in `thread` may be ended: the thread is
    /// there and is not being erased, and the home knows them.
    fn ends(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<bool, Refusal>;
}

impl Reacting for Live {
    fn ends(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<bool, Refusal> {
        let there = rows.thread(thread)?;
        let there = there.is_some_and(|row| row.state != ThreadState::Purging);
        Ok(there && rows.person(person)?.is_some())
    }
}
