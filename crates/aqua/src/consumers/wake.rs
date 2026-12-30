// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.wake`: what a schedule or a webhook bound to a thread says when it
//! fires, and what its person did with a control of its canvas, is said in
//! that thread, and the turn that answers it begins, in the commit that passes
//! the record.

use arca::{AthanorTx, Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use canvas::{ACTED, Acted};
use opus::ops::schedule::Note;
use opus::{SCHEDULE_FIRED, ScheduleFired, WEBHOOK_RECEIVED, WebhookReceived};
use prima::{Class, Refusal, ScopeSet, ThreadRef};
use sanctum::Entered;

use super::pressed;
use crate::engine::Engine;
use crate::messages::{self, By};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};
use crate::threads::Threads;

pub(crate) struct Wake(pub(crate) Engine);

impl Consumer for Wake {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.wake",
        subscribes: &[SCHEDULE_FIRED, WEBHOOK_RECEIVED, ACTED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let rows = tx.athanor(&grant);
        if record.is(ACTED) {
            return used(engine, (tx, &rows), record);
        }
        let (standing, surface) = if record.is(SCHEDULE_FIRED) {
            let ScheduleFired { schedule, .. } = record.read()?;
            (schedule, "schedule")
        } else {
            let WebhookReceived { webhook } = record.read()?;
            (webhook, "webhook")
        };
        let note = engine.opus.take_note(tx, &rows, record)?;
        // What fired acts for its person still, or it begins nothing. One that
        // was suspended since starts no turn, though it was given back: not
        // here, nor once the thread is free, where that is asked again.
        let live = match engine.sanctum.standings().hold(tx, standing) {
            Ok(live) => live,
            Err(why) if matches!(why.class, Class::Unavailable | Class::Timeout) => {
                return Err(why);
            }
            Err(_) => return Ok(Reaction::Done),
        };
        // It may have been paused, and its thread thrown away, since.
        let is_there = |(note, _): &(Note, ScopeSet)| Threads::get(&rows, note.thread).is_ok();
        let Some((note, drew_on)) = note.filter(is_there) else {
            return Ok(Reaction::Done);
        };
        let key = format!(
            "home:{surface}:{}:{}",
            record.source_id(),
            record.source_revision().0
        );
        // What it says is its person's own words, or those of a turn that set
        // it for them, which were written from all that had read.
        let by = By::Home {
            person: live.person(),
            via: Some((standing, Some(live.revision()))),
            surface,
            key: &key,
            read: &drew_on,
            asked: Some(record.seq()),
        };
        messages::note(&rows, ThreadRef::Own(note.thread), &by, &note.note)?;
        let next = engine.turns(tx, &rows).begin(note.thread)?;
        engine.starts_after(tx, next.into_iter().collect());
        Ok(Reaction::Done)
    }
}

/// Says in their thread what its person did with a control of its canvas, once
/// and in the words they had in front of them, whatever became of the control
/// since. Nobody else presses anything there, and what is pressed where others
/// read wakes nobody.
fn used<'x>(
    engine: &Engine,
    (tx, rows): (&WriteTx<'x>, &AthanorTx<'_, 'x>),
    record: &Delivered<'x>,
) -> Result<Reaction, Refusal> {
    let Acted { thread, revision } = record.read()?;
    let told = engine.canvas.take_told(rows, thread, revision)?;
    // It may have been thrown away since.
    let Some(told) = told.filter(|_| Threads::get(rows, thread).is_ok()) else {
        return Ok(Reaction::Done);
    };
    let key = format!("home:canvas:{thread}:{}", revision.0);
    let by = By::Home {
        person: told.person,
        via: None,
        surface: "canvas",
        key: &key,
        read: &told.source_scopes,
        asked: Some(record.seq()),
    };
    messages::note(rows, ThreadRef::Own(thread), &by, &pressed::said(&told))?;
    let next = engine.turns(tx, rows).begin(thread)?;
    engine.starts_after(tx, next.into_iter().collect());
    Ok(Reaction::Done)
}
