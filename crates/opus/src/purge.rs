// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Deleting what an erased scope left here, without looking at it.

use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, PurgeCap, Purged, Reaction, Value, WriteTx};
use prima::Refusal;
use sanctum::{ATHANOR_PURGING, SHARED_THREAD_PURGING, Sanctum};

use crate::tables::{
    CURSORS, DROP_ATTACHED_OF, DROP_DUE_OF, DROP_LIVE_OF, DROP_SLUGS_OF, DROP_SWEEPS_OF,
    DROP_TOOL_ASKS_OF, DROP_USAGE_DAYS_OF, GIVEN_UP, OpusTables,
};

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: u32 = 500;

/// Deletes the rows and the blobs of an athanor or of a shared thread. The
/// capability it is handed deletes and does nothing else, so nothing of
/// what it deletes is read, and nobody need sit there any more.
pub(crate) struct Purge(pub(crate) Arc<Sanctum>);

impl Consumer for Purge {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.purge",
        subscribes: &[ATHANOR_PURGING, SHARED_THREAD_PURGING],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        batch(tx, &self.0.reactions().purge(tx, record)?, BATCH)
    }
}

/// Deletes up to `most` rows of the scope `gone` names. The record comes
/// again until none is left. What the home's own lists have of it goes with
/// the first of them.
pub(crate) fn batch<'x>(
    tx: &WriteTx<'x>,
    gone: &PurgeCap<'x>,
    most: u32,
) -> Result<Reaction, Refusal> {
    let scope = gone.scope().to_string();
    let home = tx.home::<OpusTables>();
    for lists in [
        DROP_LIVE_OF,
        DROP_DUE_OF,
        DROP_SLUGS_OF,
        DROP_ATTACHED_OF,
        DROP_TOOL_ASKS_OF,
        DROP_USAGE_DAYS_OF,
        DROP_SWEEPS_OF,
    ] {
        home.run(lists, [("scope", Value::Text(&scope))])?;
    }
    Ok(match tx.purge(gone).rows::<OpusTables>(most)? {
        Purged::More => Reaction::More,
        Purged::Done => Reaction::Done,
    })
}
