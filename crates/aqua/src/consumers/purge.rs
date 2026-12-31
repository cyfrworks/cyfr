// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.purge`: deletes everything Aqua holds of an athanor or a shared
//! thread that is being erased. It reads none of it, and needs nobody's
//! seat: a thread nobody sits in any more is erased as any other.

use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, PurgeCap, Purged, Reaction, Value, WriteTx};
use prima::Refusal;
use sanctum::{ATHANOR_PURGING, SHARED_THREAD_PURGING, Sanctum};

use crate::tables::{AquaTables, CURSORS, DROP_LIVE_OF, GIVEN_UP};

/// How many rows one transaction deletes at most.
const BATCH: u32 = 500;

pub(crate) struct Purge(pub(crate) Arc<Sanctum>);

impl Consumer for Purge {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.purge",
        subscribes: &[ATHANOR_PURGING, SHARED_THREAD_PURGING],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "What Aqua keeps of something that is being erased is still stored.",
    };
    /// It deletes what is being erased, which gives back what the disk has
    /// too little of.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        batch(tx, &self.0.reactions().purge(tx, record)?, BATCH)
    }
}

pub(crate) fn batch<'x>(
    tx: &WriteTx<'x>,
    gone: &PurgeCap<'x>,
    most: u32,
) -> Result<Reaction, Refusal> {
    // The home's own list of turns that go on is of no scope, so it is
    // cleared by hand: none of an erased athanor goes on.
    let scope = gone.scope().to_string();
    let home = tx.home::<AquaTables>();
    home.run(DROP_LIVE_OF, [("scope", Value::Text(&scope))])?;
    Ok(match tx.purge(gone).rows::<AquaTables>(most)? {
        Purged::More => Reaction::More,
        Purged::Done => Reaction::Done,
    })
}
