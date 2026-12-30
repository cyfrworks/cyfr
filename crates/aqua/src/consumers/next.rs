// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.next`: begins what a thread holds next once a turn of it has ended.
//! What ends a turn because its person or a right says so starts nothing, and
//! is done on a disk that is nearly full too. What comes after it is as much
//! as any other turn, and waits here until there is room.

use aqua_core::TurnEnded;
use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use prima::Refusal;
use sanctum::Entered;

use crate::engine::Engine;
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};
use crate::turns::{self, ENDED};

pub(crate) struct Next(pub(crate) Engine);

impl Consumer for Next {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.next",
        subscribes: &[ENDED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let TurnEnded { turn } = record.read()?;
        if let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? {
            let rows = tx.athanor(&grant);
            let thread = turns::thread(&rows, turn)?;
            let next = engine.turns(tx, &rows).begin(thread)?;
            engine.starts_after(tx, next.into_iter().collect());
        }
        Ok(Reaction::Done)
    }
}
