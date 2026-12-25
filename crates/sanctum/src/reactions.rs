// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a consumer of an outbox record may touch.

use std::sync::Arc;

use arca::{AthanorGrant, Delivered, PurgeCap, SeatCheck, WriteTx};
use prima::Refusal;

use crate::Core;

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
    /// handed the record in.
    pub fn enter<'x>(
        &self,
        tx: &WriteTx<'x>,
        record: &Delivered<'x>,
    ) -> Result<Entered<'x>, Refusal> {
        todo!()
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
