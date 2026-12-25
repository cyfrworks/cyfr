// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What acts for a person who is not there: a schedule, a webhook, a feed, a
//! key or a channel. Others keep its id and never a right.

use std::sync::Arc;

use arca::{AthanorGrant, WriteTx};
use prima::{PersonId, Refusal, StandingId};

use crate::Core;

/// A standing that is live in this transaction.
#[must_use]
pub struct StandingLive<'x> {
    person: PersonId,
    grant: AthanorGrant<'x>,
}

impl<'x> StandingLive<'x> {
    pub fn person(&self) -> PersonId {
        self.person
    }

    /// Their athanor.
    pub fn grant(&self) -> &AthanorGrant<'x> {
        &self.grant
    }
}

pub struct Standings {
    core: Arc<Core>,
}

impl Standings {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Joins the caller's transaction: live now, or refused.
    pub fn hold<'x>(&self, tx: &WriteTx<'x>, id: StandingId) -> Result<StandingLive<'x>, Refusal> {
        todo!()
    }
}
