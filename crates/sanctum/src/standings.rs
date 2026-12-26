// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What acts for a person who is not there: a schedule, a webhook, a feed, a
//! key or a channel. Others keep its id and never a right.

use std::sync::Arc;

use arca::{Access, AthanorGrant, WriteTx};
use prima::op::Effect;
use prima::{PersonId, Refusal, Stage, StandingId};

use crate::Core;
use crate::authority::{self, StandingKind};
use crate::cards::Confirmed;
use crate::gate::{Found, NOBODY};
use crate::live::{Live, whose};
use crate::tables::Rows;

/// The most a standing does, whatever its person may: its kind's own
/// ceiling, and of that what this one was made with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ceiling {
    pub kind: StandingKind,
    /// The effects it may have.
    pub effects: Vec<Effect>,
}

/// A standing that is live in this transaction.
#[must_use]
pub struct StandingLive<'x> {
    person: PersonId,
    ceiling: Ceiling,
    grant: AthanorGrant<'x>,
}

impl<'x> StandingLive<'x> {
    pub fn person(&self) -> PersonId {
        self.person
    }

    /// What it may do at most. What it does is that and what its person
    /// may, and never more than either.
    pub fn ceiling(&self) -> &Ceiling {
        &self.ceiling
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

    /// Makes a standing of `owner`'s, under `ceiling`. Whoever keeps a
    /// schedule, a webhook or a feed keeps the id it answers, and no right.
    pub fn mint<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        ceiling: Ceiling,
    ) -> Result<StandingId, Refusal> {
        todo!()
    }

    /// Its person pauses it. Nothing acts by it until they give it back.
    pub fn suspend<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        id: StandingId,
    ) -> Result<(), Refusal> {
        todo!()
    }

    /// Its person gives it back. One that a restore suspended is given back
    /// only with `signed`: the signature the call that asks for it used up
    /// in this transaction.
    pub fn reenable<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        id: StandingId,
        signed: Option<Confirmed>,
    ) -> Result<(), Refusal> {
        todo!()
    }

    /// Ends it for good.
    pub fn revoke<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        id: StandingId,
    ) -> Result<(), Refusal> {
        todo!()
    }

    /// Joins the caller's transaction: live now, or refused. Whoever claims
    /// a schedule's fire, a delivery or a feed's item does so in the
    /// transaction this is asked in, and so starts nothing for a standing
    /// that has ended. The standing, its person and their athanor are all
    /// read here.
    pub fn hold<'x>(&self, tx: &WriteTx<'x>, id: StandingId) -> Result<StandingLive<'x>, Refusal> {
        let core = &self.core;
        let (found, ceiling) = core.judge.hold(&core.rows(tx), id)?;
        let grant = AthanorGrant::mint(&core.cap, tx, found.athanor, Access::Own, found.standing);
        Ok(StandingLive {
            person: found.person,
            ceiling,
            grant,
        })
    }
}

/// What is decided of what acts for a person who is not there.
pub(crate) trait Acting: Send + Sync {
    /// The standing `id`, if it acts as `rows` have it: whose it is, as
    /// found now, and the most it does (`Standings::hold`).
    fn hold(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, Ceiling), Refusal>;
}

impl Acting for Live {
    /// Every standing this home makes is a paired chat, and does what a
    /// chat's ceiling lets it.
    fn hold(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        const NOT_LIVE: Refusal = NOBODY.at(Stage::Whose);
        let row = rows.standing(id)?.ok_or(NOT_LIVE)?;
        let athanor = rows.athanor(row.athanor)?.ok_or(NOT_LIVE)?;
        let found = whose(rows, athanor.person, Some(id))?;
        let kind = StandingKind::Channel;
        let effects = authority::tables().effects(kind);
        Ok((found, Ceiling { kind, effects }))
    }
}
