// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.work`: tells a turn what the work it waited for came to. A run
//! that ended while nobody carried its turn has the turn carried on, a
//! program whose session ended ends the turn it thought for, and a build
//! that ended is said in the thread of the turn that ordered it.

use aqua_core::StopReason;
use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use compendium::{BUILD_ENDED, BuildEnded};
use opus::{RUN_ENDS, RunEnded, SESSION_ENDS};
use prima::{Actor, Refusal, ThreadRef};
use sanctum::{Entered, ProgramSessionEnded};

use crate::engine::Engine;
use crate::hand::Doing;
use crate::messages::{self, By};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

pub(crate) struct Work(pub(crate) Engine);

impl Consumer for Work {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.work",
        subscribes: &[RUN_ENDS, SESSION_ENDS, BUILD_ENDED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let rows = tx.athanor(&grant);
        let turns = engine.turns(tx, &rows);
        let next: Vec<_> = if record.is(RUN_ENDS) {
            let RunEnded { run } = record.read()?;
            turns.run_ended(run)?.into_iter().collect()
        } else if record.is(SESSION_ENDS) {
            let ProgramSessionEnded { session, .. } = record.read()?;
            // One that is carried on hears it from the program itself.
            let hand = &engine.hand;
            turns.end_where(StopReason::Abandoned, |turn| {
                let thought = turn.brain_session.as_deref() == Some(&session);
                thought && !hand.has(Doing::Carrying(turn.id))
            })?
        } else {
            let BuildEnded {
                entry, by, built, ..
            } = record.read()?;
            let Actor::Turn { id, person } = by else {
                return Ok(Reaction::Done);
            };
            let Ok(ordered) = turns.turn(id) else {
                return Ok(Reaction::Done);
            };
            let thread = ThreadRef::Own(ordered.thread);
            let key = format!("home:build:{}", record.source_id());
            let by = By::Home {
                person,
                standing: None,
                surface: "turn",
                key: &key,
            };
            let came = if built {
                "is built"
            } else {
                "could not be built"
            };
            messages::note(&rows, thread, &by, &format!("{entry} {came}."))?;
            turns.begin(ordered.thread)?.into_iter().collect()
        };
        engine.starts_after(tx, next);
        Ok(Reaction::Done)
    }
}
