// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.wake`: what a schedule or a webhook bound to a thread says when it
//! fires, and what its person did with a control of its canvas, is said in
//! that thread, and the turn that answers it begins, in the commit that passes
//! the record.

use arca::{AthanorTx, Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use canvas::{ACTED, Acted};
use opus::{SCHEDULE_FIRED, ScheduleFired, WEBHOOK_RECEIVED, WebhookReceived};
use prima::{Class, Refusal, ScopeSet, ThreadRef};
use sanctum::Entered;

use super::pressed;
use crate::engine::Engine;
use crate::messages::{self, By};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};
use crate::threads;

pub(crate) struct Wake(pub(crate) Engine);

impl Consumer for Wake {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.wake",
        subscribes: &[SCHEDULE_FIRED, WEBHOOK_RECEIVED, ACTED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "What a schedule, a webhook or a control on a canvas said is not in its thread.",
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
        let (standing, thread, surface, note) = if record.is(SCHEDULE_FIRED) {
            let ScheduleFired {
                schedule, thread, ..
            } = record.read()?;
            let note = engine.opus.schedules().note(&rows, schedule)?;
            (schedule, thread, "schedule", note)
        } else {
            let WebhookReceived { webhook, thread } = record.read()?;
            let note = engine.opus.webhooks().note(&rows, webhook)?;
            (webhook, thread, "webhook", note)
        };
        // What fired acts for its person still, or it begins nothing: a
        // standing that was suspended since starts no turn.
        let live = match engine.sanctum.standings().hold(tx, standing) {
            Ok(live) => live,
            Err(why) if why.class == Class::Unauthenticated => return Ok(Reaction::Done),
            Err(why) => return Err(why),
        };
        // It may have been changed, and its thread thrown away, since.
        let (Some(note), Some(_)) = (note, threads::find(&rows, thread)?) else {
            return Ok(Reaction::Done);
        };
        let key = format!(
            "home:{surface}:{}:{}",
            record.source_id(),
            record.source_revision().0
        );
        // What it says is its person's own words, written from nothing else.
        let by = By::Home {
            person: live.person(),
            standing: Some(standing),
            surface,
            key: &key,
            read: &ScopeSet::new(),
            asked: Some(record.seq()),
        };
        messages::note(&rows, ThreadRef::Own(thread), &by, &note.note)?;
        let next = engine.turns(tx, &rows).begins_next(thread)?;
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
    let (Some(told), Some(_)) = (told, threads::find(rows, thread)?) else {
        return Ok(Reaction::Done);
    };
    let key = format!("home:canvas:{thread}:{}", revision.0);
    let by = By::Home {
        person: told.person,
        standing: None,
        surface: "canvas",
        key: &key,
        read: &told.source_scopes,
        asked: Some(record.seq()),
    };
    messages::note(rows, ThreadRef::Own(thread), &by, &pressed::said(&told))?;
    let next = engine.turns(tx, rows).begins_next(thread)?;
    engine.starts_after(tx, next.into_iter().collect());
    Ok(Reaction::Done)
}
