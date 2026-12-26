// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares: one owner's leave for others to use one thing of theirs, and the
//! only way anything in one person's athanor is used by another.

use std::sync::Arc;

use arca::{Access, AthanorGrant, Tx, WriteTx};
use prima::{PersonId, Refusal, ShareId};

use crate::Core;
use crate::gate::Found;
use crate::live::Live;
use crate::tables::Rows;

/// A share that `person` may use in this transaction: the owner's athanor,
/// taken from the share's own row and from nothing a caller said.
#[must_use]
pub struct SharedUse<'x> {
    share: ShareId,
    owner: PersonId,
    user: PersonId,
    grant: AthanorGrant<'x>,
}

impl<'x> SharedUse<'x> {
    pub fn share(&self) -> ShareId {
        self.share
    }

    /// Whose it is, and on whose rights what it opens runs.
    pub fn owner(&self) -> PersonId {
        self.owner
    }

    /// Who uses it, for the record of the use.
    pub fn user(&self) -> PersonId {
        self.user
    }

    /// The owner's athanor, entered as a share of it.
    pub fn grant(&self) -> &AthanorGrant<'x> {
        &self.grant
    }
}

pub struct Shares {
    core: Arc<Core>,
}

impl Shares {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The share, if `person` is of its audience in `tx` and its owner
    /// still stands: the row, who it is shared with now and the owner's
    /// standing are all read here. One that is revoked, one of another
    /// audience and one that never was are refused alike.
    pub fn enter<'x>(
        &self,
        tx: &impl Tx<'x>,
        person: PersonId,
        share: ShareId,
    ) -> Result<SharedUse<'x>, Refusal> {
        let core = &self.core;
        let owner = core.judge.shared(&core.rows(tx), person, share)?;
        let grant = AthanorGrant::mint(&core.cap, tx, owner.athanor, Access::Share, owner.standing);
        Ok(SharedUse {
            share,
            owner: owner.person,
            user: person,
            grant,
        })
    }

    /// Counts one use against the share's caps for the day, in the
    /// transaction that commits to the use. One past a cap is refused.
    pub fn count<'x>(&self, tx: &WriteTx<'x>, used: &SharedUse<'x>) -> Result<(), Refusal> {
        todo!()
    }

    /// Ends every share of whatever `subject` names in the owner's athanor,
    /// with the frames open on them, in the commit that removes it.
    pub fn revoke_of<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        subject: &str,
    ) -> Result<(), Refusal> {
        todo!()
    }
}

/// What is decided of shares.
pub(crate) trait Sharing: Send + Sync {
    /// The owner of `share`, as found now, if `person` is of its audience
    /// as `rows` have it and its owner still stands (`Shares::enter`).
    fn shared(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        share: ShareId,
    ) -> Result<Found, Refusal>;
}

impl Sharing for Live {
    fn shared(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        share: ShareId,
    ) -> Result<Found, Refusal> {
        todo!()
    }
}
