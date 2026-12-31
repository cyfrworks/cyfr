// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.work`: tells a turn what the work it waited for came to. A run
//! that ended while nobody carried its turn has the turn carried on, and a
//! build that ended is said in the thread of the turn that ordered it.
//!
//! A program's session that ends is heard by whoever carries its turn, from
//! the program itself. A turn nobody carries waits for its person at a card,
//! which the end of a session does not answer, or is the next opening's to
//! take over.

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use compendium::{BUILD_ENDED, BuildEnded};
use opus::{RUN_ENDS, RunEnded};
use prima::{Actor, Refusal, ThreadRef};
use sanctum::Entered;

use crate::engine::Engine;
use crate::messages::{self, By};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

pub(crate) struct Work(pub(crate) Engine);

impl Consumer for Work {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.work",
        subscribes: &[RUN_ENDS, BUILD_ENDED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "A turn was not told that a run or a build it waited for ended.",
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
        } else {
            let BuildEnded {
                entry,
                by,
                built,
                drew_on,
                ..
            } = record.read()?;
            let Actor::Turn { id, person } = by else {
                return Ok(Reaction::Done);
            };
            let Some(ordered) = turns.find(id)? else {
                return Ok(Reaction::Done);
            };
            // It is said as what began that turn was: to somebody who is
            // there, in CYFR or in a chat, or for a schedule or a webhook. The
            // turn that answers it goes on under the same, and what a chat had
            // built is said to that chat.
            let began = turns.question(&ordered)?;
            let unwatched = began.filter(|_| !ordered.state.watched);
            let surface = match &unwatched {
                Some(began) if began.surface == "webhook" => "webhook",
                Some(_) => "schedule",
                None => "turn",
            };
            let thread = ThreadRef::Own(ordered.thread);
            let key = format!("home:build:{}", record.source_id());
            // Whoever answers it has read what the turn that ordered it did, and
            // what the build was made from: that turn may have ended before it
            // was told.
            let mut read = ordered.state.read_scopes.clone();
            read.absorb(&drew_on);
            let by = By::Home {
                person,
                via: ordered.via,
                surface,
                key: &key,
                read: &read,
                zone: None,
                fired: None,
                asked: Some(ordered.record),
            };
            let came = if built {
                "is built"
            } else {
                "could not be built"
            };
            messages::note(&rows, thread, &by, &format!("{entry} {came}."))?;
            turns.begins_next(ordered.thread)?.into_iter().collect()
        };
        engine.starts_after(tx, next);
        Ok(Reaction::Done)
    }
}
