// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Schedules: what starts something at its time, every time, though what it
//! started before still goes on.

use arca::{Lane, OutboxRecord, Record, RecordKind, Row, ScopedRead, ScopedTx, Value, WallTime};
use prima::{Class, Reason, Refusal, Revision, StandingId, ThreadId};
use sanctum::asking::{About, Leave};
use sanctum::authority::StandingKind;
use sanctum::{Admitted, Repeat};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::Opus;
use crate::core::fire::{self, Due};
use crate::ops::schedule::{self, Note, ScheduleState, Started, Starts, When};
use crate::ops::{
    ScheduleDelete, ScheduleDeleteAnswer, ScheduleList, ScheduleListAnswer, ScheduleSet,
    ScheduleSetAnswer,
};
use crate::runs::{Begun, Origin};
use crate::tables::{
    ADD_SCHEDULE, FIRST_DUE, OpusTables, SCHEDULE, SCHEDULE_CALLED, SCHEDULE_STARTED, SCHEDULES,
    SET_SCHEDULE,
};
use crate::triggers::{self, Acts, First, Kind, Last, Named, Trigger, keyed, text};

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

const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("schedule_not_found"),
    "There is no such schedule here.",
);

/// A schedule as its athanor's rows have it.
pub(crate) struct Schedule {
    id: StandingId,
    title: String,
    when: When,
    pub(crate) due: Due,
    pub(crate) starts: Starts,
    /// When it is next due. None for one that is paused or over.
    next: Option<u64>,
    last: Option<Last>,
}

impl Record for Schedule {
    fn read(row: &Row<'_>) -> Result<Self, arca::StoreError> {
        let when: When = triggers::parsed(row, "due")?;
        Ok(Self {
            id: triggers::standing(row)?,
            title: row.text("title")?.to_owned(),
            due: triggers::due(&when).ok_or(triggers::CORRUPT)?,
            when,
            starts: triggers::parsed(row, "starts")?,
            next: triggers::number(row, "due_at")?,
            last: triggers::last(row)?,
        })
    }
}

impl Schedule {
    /// What a turn's person is asked before it is ended.
    fn ending(&self) -> Result<About, arca::StoreError> {
        let (when, starts) = (
            triggers::written(&self.when)?,
            triggers::written(&self.starts)?,
        );
        let trigger = Trigger {
            id: self.id,
            on: self.id.to_string(),
            called: &self.title,
            starts: triggers::named(&self.starts),
            set: &[&self.title, &when, &starts],
        };
        trigger.about()
    }
}

pub(crate) fn find(
    rows: &impl ScopedRead,
    id: StandingId,
) -> Result<Option<Schedule>, arca::StoreError> {
    let id = id.to_string();
    rows.one(SCHEDULE, [("standing_id", Value::Text(&id))])
}

/// Fires the schedule of `acts` for `due_at`, once. It fires each time it is
/// due, whether or not the run it started last still goes on: nothing is
/// passed over because two would run at once.
pub(crate) fn fire(acts: &Acts<'_, '_>, due_at: u64) -> Result<Option<Begun>, Refusal> {
    let (rows, id) = (&acts.rows, acts.id);
    let Some(schedule) = find(rows, id)? else {
        triggers::silence(rows, id)?;
        return Ok(None);
    };
    if acts.passes(Kind::Schedule, &schedule.due, due_at)? {
        return Ok(None);
    }
    acts.moves_on(Kind::Schedule, &schedule.due)?;
    let begun = match &schedule.starts {
        Starts::Reagent(reagent) => acts.begins_in_time(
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
    acts.fires(&schedule.when, &schedule.due, due_at)?;
    acts.started(SCHEDULE_STARTED, begun.as_ref().map(|begun| begun.id))?;
    Ok(begun)
}

/// What a schedule starts, and nothing of what that is given.
fn started(starts: &Starts) -> Started {
    match starts {
        Starts::Reagent(reagent) => Started::Reagent(reagent.entry.clone()),
        Starts::Thread(note) => Started::Thread(note.thread),
    }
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
        let due = triggers::due(&op.args().when).ok_or(NO_TIME)?;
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
            let now = rows.now().0;
            let next = match args.schedule {
                Some(id) => triggers::later(&rows, id, &due, now)?,
                None => fire::next(&due, now),
            };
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
                    triggers::has_room(&rows)?;
                    let id = opus
                        .sanctum
                        .standings()
                        .mint(tx, &grant, StandingKind::Schedule)?;
                    let (named, key) = (id.to_string(), op.key().map(keyed));
                    let [title, due, starts, entry] = said;
                    let first = [
                        title,
                        due,
                        starts,
                        entry,
                        ("standing_id", Value::Text(&named)),
                        ("call_key", text(&key)),
                        ("last_at", Value::Null),
                        ("last_run", Value::Null),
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
            // One that acts goes on. One that a restore suspended is refused:
            // that is signed for elsewhere.
            opus.sanctum.standings().reenable(tx, &grant, id, None)?;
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
            let rows = tx.athanor(&op.enter(tx)?);
            let after = op.args().after.map(|id| id.to_string());
            let found = triggers::after(&rows, SCHEDULES, &after.unwrap_or_default())?;
            let (found, more) = triggers::page(found);
            let now = rows.now().0;
            let shown = |it: Schedule| {
                let is_over = || triggers::later(&rows, it.id, &it.due, now);
                Ok(schedule::Schedule {
                    schedule: it.id,
                    state: match it.next {
                        Some(_) => ScheduleState::Active,
                        None if is_over()?.is_none() => ScheduleState::Over,
                        None => ScheduleState::Paused,
                    },
                    title: it.title,
                    starts: started(&it.starts),
                    when: it.when,
                    next: it.next,
                    last: it.last.map(|Last { at, run }| schedule::Last { at, run }),
                })
            };
            let schedules = found.into_iter().map(shown);
            let schedules: Vec<_> = schedules.collect::<Result<_, Refusal>>()?;
            let next = schedules.last().filter(|_| more).map(|it| it.schedule);
            Ok(ScheduleListAnswer::Schedules { schedules, next })
        });
        listed.await
    }

    /// Ends a schedule for good, and stops what it started that still runs.
    /// The person of a turn is asked first.
    pub(crate) async fn delete(
        &self,
        op: Admitted<ScheduleDelete>,
    ) -> Result<ScheduleDeleteAnswer, Refusal> {
        let opus = self.opus.clone();
        let ended = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let (grant, schedule) = (op.enter(tx)?, op.args().schedule);
            let found = find(&tx.athanor(&grant), schedule)?.ok_or(NOT_FOUND)?;
            let about = found.ending()?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(ScheduleDeleteAnswer::Asked { card });
            }
            triggers::end(&opus, tx, &grant, schedule)?;
            Ok(ScheduleDeleteAnswer::Deleted { schedule })
        });
        ended.await
    }
}
