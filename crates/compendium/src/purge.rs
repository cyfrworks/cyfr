// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Deleting what an erased scope left here, without looking at it.

use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, PurgeCap, Purged, Reaction, Value, WriteTx};
use prima::Refusal;
use sanctum::{ATHANOR_PURGING, SHARED_THREAD_PURGING, Sanctum};

use crate::Core;
use crate::tables::{CompendiumTables, DROP_ORDERS_OF, SERVES_NONE_OF};

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: u32 = 500;

/// Deletes the rows and the blobs of an athanor or of a shared thread. The
/// capability it is handed deletes and does nothing else, so nothing of
/// what it deletes is read, and nobody need sit there any more.
pub(crate) struct Purge(Arc<Sanctum>);

impl Purge {
    pub(crate) fn new(core: &Core) -> Self {
        Self(core.sanctum.clone())
    }
}

impl Consumer for Purge {
    type Domain = CompendiumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "compendium.purge",
        subscribes: &[ATHANOR_PURGING, SHARED_THREAD_PURGING],
        cursors: "compendium_outbox_cursors",
        parked: "compendium_parked",
    };
    /// It deletes what is being erased, which gives back what the disk has too
    /// little of.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        batch(tx, &self.0.reactions().purge(tx, record)?, BATCH)
    }
}

/// Deletes up to `most` rows of the scope `gone` names. The record comes
/// again until none is left. What its open frames were served and the builds
/// it had ordered are the home's to look up by themselves, and go with the
/// first of them.
fn batch<'x>(tx: &WriteTx<'x>, gone: &PurgeCap<'x>, most: u32) -> Result<Reaction, Refusal> {
    let scope = gone.scope().to_string();
    let of = [("files_scope", Value::Text(&scope))];
    let home = tx.home::<CompendiumTables>();
    home.run(SERVES_NONE_OF, of)?;
    home.run(DROP_ORDERS_OF, [("scope", Value::Text(&scope))])?;
    Ok(match tx.purge(gone).rows::<CompendiumTables>(most)? {
        Purged::More => Reaction::More,
        Purged::Done => Reaction::Done,
    })
}

#[cfg(test)]
mod tests;
