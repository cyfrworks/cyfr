// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.next`: begins what a thread holds next once a turn of it has ended or
//! what waited there lost its right, and all that waited of a person's once
//! their account is read again. What
//! ends a turn because its person or a right says so starts nothing, and is
//! done on a disk that is nearly full too. What comes after it is as much as
//! any other turn, and waits here until there is room.

use aqua_core::TurnEnded;
use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use prima::Refusal;
use sanctum::{Entered, PERSON_RESUMED, STANDING_CHANGED, StandingChange, StandingChanged};

use crate::engine::Engine;
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};
use crate::turns::{self, ENDED};

pub(crate) struct Next(pub(crate) Engine);

impl Consumer for Next {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.next",
        subscribes: &[ENDED, PERSON_RESUMED, STANDING_CHANGED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "What waits in a thread may not be answered before more is said there.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let rows = tx.athanor(&grant);
        let turns = engine.turns(tx, &rows);
        let next = if record.is(PERSON_RESUMED) {
            turns.resumes()?
        } else if record.is(STANDING_CHANGED) {
            let StandingChanged { change, .. } = record.read()?;
            match change {
                // What it asked waits no more, and what comes after may begin.
                StandingChange::Suspended | StandingChange::Revoked => turns.looks_again()?,
                StandingChange::Reenabled => Vec::new(),
            }
        } else {
            let TurnEnded { turn } = record.read()?;
            let next = turns.begins_next(turns::thread(&rows, turn)?)?;
            next.into_iter().collect()
        };
        engine.starts_after(tx, next);
        Ok(Reaction::Done)
    }
}
