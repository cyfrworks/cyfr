// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `canvas.purge`: deletes everything Canvas holds of an athanor or a shared
//! thread that is being erased. It reads none of it, and needs nobody's seat.
//! What an erased person put on a shared canvas is that thread's, and stays.

use std::sync::Arc;

use arca::{Consumer, ConsumerSpec, Delivered, Purged, Reaction, WriteTx};
use prima::Refusal;
use sanctum::{ATHANOR_PURGING, SHARED_THREAD_PURGING, Sanctum};

use crate::tables::{CURSORS, CanvasTables, GIVEN_UP};

/// How many rows one transaction deletes at most.
const BATCH: u32 = 500;

pub(crate) struct Purge(pub(crate) Arc<Sanctum>);

impl Consumer for Purge {
    type Domain = CanvasTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "canvas.purge",
        subscribes: &[ATHANOR_PURGING, SHARED_THREAD_PURGING],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "The canvases of something that is being erased are still stored.",
    };
    /// It deletes what is being erased, which gives back what the disk has
    /// too little of.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let gone = self.0.reactions().purge(tx, record)?;
        Ok(match tx.purge(&gone).rows::<CanvasTables>(BATCH)? {
            Purged::More => Reaction::More,
            Purged::Done => Reaction::Done,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_keeps_its_place_in_these_tables() {
        arca::testkit::check_consumer::<Purge>();
    }
}
