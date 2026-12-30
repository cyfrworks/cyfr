// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.standing`: stops the turns that had begun under a standing by when it
//! was suspended or revoked.

use aqua_core::StopReason;
use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use prima::Refusal;
use sanctum::{Entered, STANDING_CHANGED, StandingChange, StandingChanged};

use crate::engine::Engine;
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

pub(crate) struct Changes(pub(crate) Engine);

impl Consumer for Changes {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.standing",
        subscribes: &[STANDING_CHANGED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "Turns that went on by a right that is gone were not stopped by this.",
    };
    /// It ends what a right that is gone had going.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let StandingChanged {
            standing, change, ..
        } = record.read()?;
        // Whoever the home lets in no more has their rows opened by nothing:
        // what they had going ends with whoever carried it.
        let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let rows = tx.athanor(&grant);
        let turns = engine.turns(tx, &rows);
        if let Some(standing) = standing {
            turns.loses(standing)?;
        }
        if change == StandingChange::Reenabled {
            return Ok(Reaction::Done);
        }
        // Their own place in the home is what every turn of theirs is under.
        let under =
            |turn: &crate::tables::TurnRow| standing.is_none() || turn.standing() == standing;
        turns.end_where(StopReason::StandingEnded, record.seq(), under)?;
        Ok(Reaction::Done)
    }
}
