// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.wake`: what a schedule or a webhook bound to a thread says when
//! it fires is said in that thread, and the turn that answers it begins,
//! in the commit that passes the record.

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use opus::{SCHEDULE_FIRED, ScheduleFired, WEBHOOK_RECEIVED, WebhookReceived};
use prima::{Class, Refusal, ScopeSet, ThreadRef};
use sanctum::Entered;

use crate::engine::Engine;
use crate::messages::{self, By};
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};
use crate::threads::Threads;

pub(crate) struct Wake(pub(crate) Engine);

impl Consumer for Wake {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.wake",
        subscribes: &[SCHEDULE_FIRED, WEBHOOK_RECEIVED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let rows = tx.athanor(&grant);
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
            Err(why) if matches!(why.class, Class::Unavailable | Class::Timeout) => {
                return Err(why);
            }
            Err(_) => return Ok(Reaction::Done),
        };
        // It may have been changed, and its thread thrown away, since.
        let Some(note) = note.filter(|_| Threads::get(&rows, thread).is_ok()) else {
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
        };
        messages::note(&rows, ThreadRef::Own(thread), &by, &note.note)?;
        let next = engine.turns(tx, &rows).begin(thread)?;
        engine.starts_after(tx, next.into_iter().collect());
        Ok(Reaction::Done)
    }
}
