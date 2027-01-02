// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.fill`: gives each athanor what the release ships of Aqua, as it is
//! made and, where any of it is new, at each opening of the home. The rows and
//! this consumer's place are one commit.

use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use prima::Refusal;
use sanctum::{
    ATHANOR_FOLLOW, ATHANOR_MADE, Bringing, Entered, Followed, Following, Sanctum, Unfollowed,
};

use crate::Aqua;
use crate::crew::Crew;
use crate::seed::Shipped;
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

impl Aqua {
    /// Has every athanor that is owed one of `owed` follow what the release
    /// ships of Aqua, each in a commit of its own, and answers what came of it
    /// once `aqua.fill` has passed them all. It runs before the consumer itself
    /// is started, which goes on from there. A home that is given no release
    /// has nothing to follow.
    pub async fn brings(&self, owed: &Following) -> Result<Followed, Unfollowed> {
        if self.shipped.is_none() {
            return Ok(Followed::default());
        }
        let store = self.engine.store();
        let fill = Arc::new(Fill::new(&self.engine.sanctum, self.shipped.clone()));
        owed.passed_by(Fill::SPEC.name, &fill.came, || store.deliver(&fill))
            .await
    }
}

pub(crate) struct Fill {
    sanctum: Arc<Sanctum>,
    /// None in a home that is given no release. It passes what it is owed: the
    /// first opening with one owes it to every athanor.
    shipped: Option<Arc<Shipped>>,
    /// What came of the release in each athanor that follows it.
    came: Arc<Bringing>,
}

impl Fill {
    pub(crate) fn new(sanctum: &Arc<Sanctum>, shipped: Option<Arc<Shipped>>) -> Self {
        Self {
            sanctum: sanctum.clone(),
            shipped,
            came: Arc::default(),
        }
    }

    fn fills<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<(), Refusal> {
        let Some(shipped) = &self.shipped else {
            return Ok(());
        };
        let entered = self.sanctum.reactions().enter(tx, record)?;
        let Entered::Athanor(grant) = entered else {
            return Ok(());
        };
        Crew::seed(&tx.athanor(&grant), shipped)?;
        if record.is(ATHANOR_FOLLOW) {
            self.came.brings(tx, grant.athanor());
        }
        Ok(())
    }
}

impl Consumer for Fill {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.fill",
        subscribes: &[ATHANOR_MADE, ATHANOR_FOLLOW],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "An athanor may lack what this release brings of Aqua until CYFR is started again.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        self.fills(tx, record).inspect_err(|why| {
            if record.is(ATHANOR_FOLLOW) {
                self.came.fails(record.seq(), why);
            }
        })?;
        Ok(Reaction::Done)
    }
}
