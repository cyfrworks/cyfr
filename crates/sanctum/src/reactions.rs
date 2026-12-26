// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a consumer of an outbox record may touch.

use std::sync::Arc;

use arca::{Access, AthanorGrant, Delivered, PurgeCap, SeatCheck, WriteTx};
use prima::{Class, Refusal, ScopeId};

use crate::Core;
use crate::live::{Live, whose};

/// Where the record's scope can be entered.
pub enum Entered<'x> {
    Athanor(AthanorGrant<'x>),
    /// Every seat of a shared thread. None are left when everyone has.
    Seats(Vec<SeatCheck<'x>>),
    /// The scope is gone, or the record is the home's own.
    Nothing,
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
                let seats = sitting.into_iter().map(|(person, standing)| {
                    SeatCheck::mint(&self.core.cap, tx, thread, person, standing)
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
                let grant = AthanorGrant::mint(&self.core.cap, tx, id, Access::Own, standing);
                Ok(Entered::Athanor(grant))
            }
            Ok(_) => Ok(Entered::Nothing),
            // The right is gone. Anything else is the home's own trouble, and
            // the record is owed again.
            Err(why) if why.class == Class::Unauthenticated => Ok(Entered::Nothing),
            Err(why) => Err(why),
        }
    }

    /// For a consumer of a `…purging` record, once `tx` shows the scope is
    /// being erased.
    pub fn purge<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
    ) -> Result<PurgeCap<'x>, Refusal> {
        todo!()
    }
}

/// What is decided for whoever reacts to a record.
pub(crate) trait Reacting: Send + Sync {}

impl Reacting for Live {}
