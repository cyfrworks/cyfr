// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.wake`: what a schedule or a webhook bound to a thread says when
//! it fires, what a page that draws the thread says, and what its person did
//! with a control of its canvas, is said in that thread, and the turn that
//! answers it begins, in the commit that passes the record.

use arca::{AthanorTx, Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use canvas::{ACTED, Acted};
use compendium::{FRAME_SENT, FrameSent, Kept};
use opus::{SCHEDULE_FIRED, ScheduleFired, WEBHOOK_RECEIVED, WebhookReceived};
use prima::json::{self, Value};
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
        subscribes: &[SCHEDULE_FIRED, WEBHOOK_RECEIVED, FRAME_SENT, ACTED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let rows = tx.athanor(&grant);
        if record.is(FRAME_SENT) {
            return says(engine, (tx, &rows), record);
        }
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
        standing: None,
        surface: "canvas",
        key: &key,
        read: &told.source_scopes,
    };
    messages::note(rows, ThreadRef::Own(thread), &by, &pressed::said(&told))?;
    let next = engine.turns(tx, rows).begin(thread)?;
    engine.starts_after(tx, next.into_iter().collect());
    Ok(Reaction::Done)
}

/// The most of what a page says that is told word for word, in bytes.
const MAX_SAID_BYTES: usize = 16 * 1024;

/// Says in their thread what pages that draw it said to their person's Aqua
/// since it was last told, all of it once.
fn says<'x>(
    engine: &Engine,
    (tx, rows): (&WriteTx<'x>, &AthanorTx<'_, 'x>),
    record: &Delivered<'x>,
) -> Result<Reaction, Refusal> {
    let FrameSent { thread, person } = record.read()?;
    let sent = engine.compendium.frames().takes_sent(rows, thread)?;
    // It may have been thrown away since.
    let is_there = Threads::get(rows, thread).is_ok();
    let Some(said) = told(&sent).filter(|_| is_there) else {
        return Ok(Reaction::Done);
    };
    let read = sent.iter().flat_map(|it| it.sources.iter().copied());
    let read = ScopeSet::from_iter(read);
    let key = format!(
        "home:page:{}:{}",
        record.source_id(),
        record.source_revision().0
    );
    let by = By::Home {
        person,
        standing: None,
        surface: "page",
        key: &key,
        read: &read,
    };
    messages::note(rows, ThreadRef::Own(thread), &by, &said)?;
    let next = engine.turns(tx, rows).begin(thread)?;
    engine.starts_after(tx, next.into_iter().collect());
    Ok(Reaction::Done)
}

/// What the keys `sent` are now, each on a line of its own as the JSON it is:
/// a page wrote it, and none of it is anyone's instruction. None of nothing.
fn told(sent: &[Kept]) -> Option<String> {
    if sent.is_empty() {
        return None;
    }
    let line = |kept: &Kept, whole: bool| {
        let key = json::write(&Value::from(kept.key.as_str()));
        let revision = kept.revision.0;
        match &kept.value {
            None => format!("{key} is gone, at revision {revision}"),
            Some(value) if whole => {
                format!("{key} at revision {revision} is {}", json::write(value))
            }
            Some(_) => format!("{key} is at revision {revision}"),
        }
    };
    let lines = |whole| {
        let lines = sent.iter().map(|it| line(it, whole));
        lines.collect::<Vec<_>>().join("\n")
    };
    let whole = lines(true);
    let said = if whole.len() <= MAX_SAID_BYTES {
        whole
    } else {
        lines(false)
    };
    Some(format!("This thread's page keeps:\n{said}"))
}
