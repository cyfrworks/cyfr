// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Schedules: what starts something at its time.

use arca::{Lane, OutboxRecord, Record, RecordKind, Row, ScopedRead, ScopedTx, Value, WallTime};
use prima::op::Effect;
use prima::{Class, Reason, Refusal, Revision, StandingId, ThreadId};
use sanctum::authority::StandingKind;
use sanctum::{Admitted, Ceiling, Repeat};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::Opus;
use crate::core::fire::{self, Cron, Due};
use crate::ops::schedule::{self, Note, Started, Starts, Trigger, TriggerState, When};
use crate::ops::{
    ScheduleDelete, ScheduleDeleteAnswer, ScheduleList, ScheduleListAnswer, ScheduleSet,
    ScheduleSetAnswer,
};
use crate::runs::{Begun, Origin};
use crate::tables::{
    ADD_SCHEDULE, FIRST_DUE, LAST_DELIVERY, LAST_FIRE, OpusTables, SCHEDULE, SCHEDULE_CALLED,
    SCHEDULES, SET_SCHEDULE,
};
use crate::triggers::{self, Acts, First, Kind, Last, NOT_FOUND, Named, keyed, stored, text};
use crate::{feeds, webhooks};

/// Owed when a schedule that starts a note is due, in its athanor's scope.
/// One that starts a reagent has its run in the commit that fires it.
pub const SCHEDULE_FIRED: RecordKind = RecordKind::new("opus.schedule.fired");

/// What a `SCHEDULE_FIRED` record says. What the note is, its owner reads by
/// `Schedules::note`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleFired {
    pub schedule: StandingId,
    /// The time it was due, in Unix milliseconds.
    pub due_at: u64,
    /// Where the note goes.
    pub thread: ThreadId,
}

const NO_TIME: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("schedule_unreadable"),
    "A schedule is five fields: minute, hour, day, month and day of the week.",
);
const NEVER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("schedule_never"),
    "There is no such time ahead.",
);

/// The most triggers one answer lists.
const AT_ONCE: usize = 50;

fn due(when: &When) -> Option<Due> {
    match when {
        When::Cron(cron) => Cron::read(&cron.expression, cron.zone).map(Due::Cron),
        When::At(at) => Some(Due::At(*at)),
    }
}

/// A schedule as its athanor's rows have it.
pub(crate) struct Schedule {
    id: StandingId,
    title: String,
    when: When,
    due: Due,
    pub(crate) starts: Starts,
    /// When it is next due. None for one that is paused or over.
    next: Option<u64>,
}

impl Schedule {
    /// The first time it names after `now`.
    pub(crate) fn after(&self, now: u64) -> Option<u64> {
        fire::next(&self.due, now)
    }
}

impl Record for Schedule {
    fn read(row: &Row<'_>) -> Result<Self, arca::StoreError> {
        let when: When = triggers::parsed(row, "due")?;
        Ok(Self {
            id: triggers::standing(row)?,
            title: row.text("title")?.to_owned(),
            due: due(&when).ok_or(triggers::CORRUPT)?,
            when,
            starts: triggers::parsed(row, "starts")?,
            next: triggers::number(row, "due_at")?,
        })
    }
}

pub(crate) fn find(
    rows: &impl ScopedRead,
    id: StandingId,
) -> Result<Option<Schedule>, arca::StoreError> {
    let id = id.to_string();
    rows.one(SCHEDULE, [("standing_id", Value::Text(&id))])
}

/// Fires the schedule of `acts` at `due_at`, and has it be due next at the
/// first time after now: what it missed meanwhile is this one fire.
pub(crate) fn fire(acts: &Acts<'_, '_>, due_at: u64) -> Result<Option<Begun>, Refusal> {
    let (rows, id) = (&acts.rows, acts.id);
    let schedule = find(rows, id)?;
    let next = schedule.as_ref().and_then(|it| it.after(rows.now().0));
    triggers::due_at(rows, id, Kind::Schedule, next)?;
    if acts.fired(due_at)? {
        return Ok(None);
    }
    let Some(schedule) = schedule else {
        return Ok(None);
    };
    let begun = match &schedule.starts {
        Starts::Reagent(reagent) => acts.begins(
            Origin::Schedule,
            &reagent.entry,
            &reagent.function,
            reagent.input.value(),
        )?,
        Starts::Thread(note) => {
            let fired = ScheduleFired {
                schedule: id,
                due_at,
                thread: note.thread,
            };
            rows.emit(OutboxRecord {
                kind: SCHEDULE_FIRED,
                source_id: format!("{id}/{due_at}"),
                source_revision: Revision(1),
                payload: json!(fired),
            })?;
            None
        }
    };
    acts.fires(due_at, begun.as_ref().map(|begun| begun.id))?;
    Ok(begun)
}

/// The last time `id` started something: a fire, or a delivery of a webhook.
fn last(
    rows: &impl ScopedRead,
    id: StandingId,
    kind: schedule::Kind,
) -> Result<Option<schedule::Last>, Refusal> {
    let id = id.to_string();
    let query = match kind {
        schedule::Kind::Webhook => LAST_DELIVERY,
        schedule::Kind::Schedule | schedule::Kind::Feed => LAST_FIRE,
    };
    let last: Option<Last> = rows.one(query, [("standing_id", Value::Text(&id))])?;
    Ok(last.map(|last| schedule::Last {
        at: last.at,
        run: last.run,
    }))
}

/// What a trigger starts, and nothing of what that is given.
fn started(starts: &Starts) -> Started {
    match starts {
        Starts::Reagent(reagent) => Started::Reagent(reagent.entry.clone()),
        Starts::Thread(note) => Started::Thread(note.thread),
    }
}

/// Where a trigger stands: it starts something, or is paused, or never will
/// again.
fn state(starts_something: bool, is_over: bool) -> TriggerState {
    match (starts_something, is_over) {
        (true, _) => TriggerState::Active,
        (false, false) => TriggerState::Paused,
        (false, true) => TriggerState::Over,
    }
}

/// The triggers of `kind` after `after`, at most `most` of them.
fn listed(
    rows: &impl ScopedRead,
    kind: schedule::Kind,
    after: &str,
    most: usize,
) -> Result<Vec<Trigger>, Refusal> {
    let which = || [("after", Value::Text(after)), ("most", stored(most as u64))];
    let bare = |trigger, title, starts, state| Trigger {
        trigger,
        kind,
        title,
        state,
        starts,
        when: None,
        every_minutes: None,
        path: None,
        next: None,
        last: None,
    };
    let mut found: Vec<Trigger> = match kind {
        schedule::Kind::Schedule => {
            let schedules: Vec<Schedule> = rows.many(SCHEDULES, which())?;
            let now = rows.now().0;
            let shown = |it: Schedule| {
                let state = state(it.next.is_some(), it.after(now).is_none());
                Trigger {
                    next: it.next,
                    when: Some(it.when),
                    ..bare(it.id, it.title, started(&it.starts), state)
                }
            };
            schedules.into_iter().map(shown).collect()
        }
        schedule::Kind::Webhook => {
            let webhooks = webhooks::many(rows, which())?.into_iter();
            let shown = |it: webhooks::Webhook| Trigger {
                path: Some(webhooks::path(&it.slug)),
                ..bare(
                    it.id,
                    it.title,
                    started(&it.starts),
                    state(it.is_reached, false),
                )
            };
            webhooks.map(shown).collect()
        }
        schedule::Kind::Feed => {
            let feeds = feeds::many(rows, which())?.into_iter();
            let shown = |it: feeds::Feed| Trigger {
                every_minutes: Some(it.binding.minutes),
                next: it.next,
                ..bare(
                    it.id,
                    it.binding.label,
                    Started::Reagent(it.version),
                    state(it.next.is_some(), false),
                )
            };
            feeds.map(shown).collect()
        }
    };
    for trigger in &mut found {
        trigger.last = last(rows, trigger.trigger, kind)?;
    }
    Ok(found)
}

pub struct Schedules<'o> {
    pub(crate) opus: &'o Opus,
}

impl Schedules<'_> {
    /// When the first schedule or feed of the home is due, whoever's it is:
    /// a home that sleeps is woken by then.
    pub async fn next_due(&self) -> Result<Option<WallTime>, Refusal> {
        let first = self.opus.sanctum.store().read(|tx| {
            let first = tx.home::<OpusTables>().one::<First>(FIRST_DUE, ());
            first.map_err(Refusal::from)
        });
        let first = first.await?.and_then(|first| first.0);
        Ok(first.map(WallTime))
    }

    /// What the note of a schedule that fired says, for whoever consumes
    /// `SCHEDULE_FIRED`, in the rows of the athanor its record is of. None
    /// once the schedule is gone, or starts something else.
    pub fn note(
        &self,
        rows: &impl ScopedRead,
        schedule: StandingId,
    ) -> Result<Option<Note>, Refusal> {
        triggers::note(rows, schedule)
    }

    pub(crate) async fn set(
        &self,
        op: Admitted<ScheduleSet>,
    ) -> Result<ScheduleSetAnswer, Refusal> {
        let due = due(&op.args().when).ok_or(NO_TIME)?;
        let opus = self.opus.clone();
        let set = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let (grant, args) = (op.enter(tx)?, op.args());
            let rows = tx.athanor(&grant);
            triggers::reagent(&opus, &rows, &args.starts)?;
            let entry = match &args.starts {
                Starts::Reagent(reagent) => Some(reagent.entry.unversioned().to_string()),
                Starts::Thread(_) => None,
            };
            let (when, starts) = (
                triggers::written(&args.when)?,
                triggers::written(&args.starts)?,
            );
            let said = [
                ("title", Value::Text(&args.title)),
                ("due", Value::Text(&when)),
                ("starts", Value::Text(&starts)),
                ("entry", text(&entry)),
            ];
            let next = fire::next(&due, rows.now().0);
            let before = args.schedule.map(|id| find(&rows, id)?.ok_or(NOT_FOUND));
            let before = before.transpose()?;
            // One that is over may be called something else, and one is not
            // set for a time that has passed.
            if next.is_none() && before.as_ref().is_none_or(|it| it.when != args.when) {
                return Err(NEVER);
            }
            let id = match before {
                Some(before) => {
                    let id = before.id.to_string();
                    let [title, due, starts, entry] = said;
                    let now = [title, due, starts, entry, ("standing_id", Value::Text(&id))];
                    ScopedTx::run(&rows, SET_SCHEDULE, now)?;
                    before.id
                }
                None => {
                    let id = opus.sanctum.standings().mint(
                        tx,
                        &grant,
                        ceiling(StandingKind::Schedule),
                    )?;
                    let (named, key) = (id.to_string(), op.key().map(keyed));
                    let [title, due, starts, entry] = said;
                    let first = [
                        title,
                        due,
                        starts,
                        entry,
                        ("standing_id", Value::Text(&named)),
                        ("call_key", text(&key)),
                    ];
                    ScopedTx::run(&rows, ADD_SCHEDULE, first)?;
                    id
                }
            };
            if args.paused.unwrap_or_default() {
                triggers::pause(&opus, tx, &grant, id)?;
                return Ok(ScheduleSetAnswer::Set {
                    schedule: id,
                    next: None,
                });
            }
            triggers::resume(&opus, tx, &grant, id)?;
            triggers::due_at(&rows, id, Kind::Schedule, next)?;
            Ok(ScheduleSetAnswer::Set { schedule: id, next })
        });
        set.await
    }

    /// The schedule the first call made, or changed, as it stands now.
    pub(crate) async fn was_set(
        &self,
        op: Repeat<ScheduleSet>,
    ) -> Result<ScheduleSetAnswer, Refusal> {
        const GONE: Refusal = Repeat::<ScheduleSet>::unanswerable();
        let found = self.opus.sanctum.store().read(move |tx| {
            let rows = op.read(tx)?;
            let id = match op.args().schedule {
                Some(id) => id,
                None => {
                    let key = keyed(op.key());
                    let called = [("call_key", Value::Text(&key))];
                    let made: Option<Named> = rows.one(SCHEDULE_CALLED, called)?;
                    made.ok_or(GONE)?.0
                }
            };
            let found = find(&rows, id)?.ok_or(GONE)?;
            Ok(ScheduleSetAnswer::Set {
                schedule: id,
                next: found.next,
            })
        });
        found.await
    }

    pub(crate) async fn list(
        &self,
        op: Admitted<ScheduleList>,
    ) -> Result<ScheduleListAnswer, Refusal> {
        let listed = self.opus.sanctum.store().read(move |tx| {
            let (rows, args) = (tx.athanor(&op.enter(tx)?), op.args());
            let after = args.after.map(|id| id.to_string()).unwrap_or_default();
            let all = [
                schedule::Kind::Schedule,
                schedule::Kind::Webhook,
                schedule::Kind::Feed,
            ];
            let mut triggers = Vec::new();
            for kind in all {
                if args.kind.is_none_or(|only| only == kind) {
                    triggers.extend(listed(&rows, kind, &after, AT_ONCE + 1)?);
                }
            }
            triggers.sort_by_key(|it| it.trigger);
            let more = triggers.len() > AT_ONCE;
            triggers.truncate(AT_ONCE);
            let next = triggers.last().filter(|_| more).map(|it| it.trigger);
            Ok(ScheduleListAnswer::Triggers { triggers, next })
        });
        listed.await
    }

    /// Ends a trigger for good, whatever starts it, and stops what it
    /// started that still runs.
    pub(crate) async fn delete(
        &self,
        op: Admitted<ScheduleDelete>,
    ) -> Result<ScheduleDeleteAnswer, Refusal> {
        let opus = self.opus.clone();
        let ended = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let grant = op.enter(tx)?;
            let (rows, trigger) = (tx.athanor(&grant), op.args().trigger);
            if !triggers::forget(&rows, trigger)? {
                return Err(NOT_FOUND);
            }
            opus.sanctum.standings().revoke(tx, &grant, trigger)?;
            triggers::stop(&rows, Some(trigger))?;
            Ok(ScheduleDeleteAnswer::Deleted { trigger })
        });
        ended.await
    }
}

/// The most a trigger's standing does: it calls no operation by name.
pub(crate) const fn ceiling(kind: StandingKind) -> Ceiling {
    let effects = Vec::<Effect>::new();
    Ceiling { kind, effects }
}
