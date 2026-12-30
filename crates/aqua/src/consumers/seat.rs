// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.seat`: ends the turns of whoever lost their seat that were asked
//! beside that thread by then. What they remember of it needs no deleting: without
//! a seat nothing of the thread is read.

use aqua_core::StopReason;
use arca::{Consumer, ConsumerSpec, Delivered, Reaction, Value, WriteTx};
use prima::{Class, Refusal};
use sanctum::{Execution, SEAT_CHANGED, SeatChanged};

use crate::engine::Engine;
use crate::tables::{AquaTables, CURSORS, GIVEN_UP, LIVE_BESIDE, LiveRow, TurnRow};

pub(crate) struct Seats(pub(crate) Engine);

impl Consumer for Seats {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.seat",
        subscribes: &[SEAT_CHANGED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "Turns beside a thread that their person left were not stopped by this.",
    };
    /// It ends what someone began beside a thread they read no more.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let SeatChanged {
            thread,
            person,
            seated,
        } = record.read()?;
        if seated {
            return Ok(Reaction::Done);
        }
        let (of, beside) = (person.to_string(), thread.to_string());
        let asked = [
            ("person", Value::Text(&of)),
            ("beside", Value::Text(&beside)),
        ];
        let going: Vec<LiveRow> = tx.home::<AquaTables>().many(LIVE_BESIDE, asked)?;
        for live in going {
            // Each is entered as the turn itself, by the fence it has: a
            // record of a shared thread opens nobody's own rows. It is only
            // ended, whether or not it might go on.
            let claim = Execution::Turn {
                turn: live.turn,
                fence: live.fence,
            };
            let grant = match engine.sanctum.looks_after(tx, live.person, claim) {
                Ok(grant) => grant,
                // It ended, or its person is let in no more.
                Err(why) if matches!(why.class, Class::Stale | Class::Unauthenticated) => continue,
                Err(why) => return Err(why),
            };
            let rows = tx.athanor(&grant);
            // They may sit there again, and what they asked since goes on.
            let is_it = |turn: &TurnRow| turn.id == live.turn;
            engine
                .turns(tx, &rows)
                .end_where(StopReason::SeatLost, record.seq(), is_it)?;
        }
        Ok(Reaction::Done)
    }
}
