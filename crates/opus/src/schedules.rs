// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Schedules: what starts something at its time, every time, though what it
//! started before still goes on.

use arca::{
    AthanorTx, Head, Lane, OutboxRecord, Record, RecordKind, Row, ScopedRead, ScopedTx, Value,
    WallTime,
};
use prima::json;
use prima::{Class, Reason, Refusal, Revision, RunId, ScopeSet, StandingId};
use sanctum::asking::{About, Leave};
use sanctum::authority::StandingKind;
use sanctum::cards::Fact;
use sanctum::{Admitted, Repeat};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::core::fire::{self, Due};
use crate::files::has_read;
use crate::ops::schedule::{self, Cron, Note, ScheduleState, Started, Starts, When};
use crate::ops::{
    ScheduleDelete, ScheduleDeleteAnswer, ScheduleList, ScheduleListAnswer, ScheduleSet,
    ScheduleSetAnswer, ScheduleSetArgs,
};
use crate::rows::{read_scopes, write_scopes};
use crate::runs::{Begun, Origin, RunEnd};
use crate::tables::{
    ADD_OCCURRENCE, ADD_SCHEDULE, FIRST_DUE, OpusTables, PAST_OCCURRENCES, SCHEDULE,
    SCHEDULE_CALLED, SCHEDULE_CAME_DUE, SCHEDULE_FAILED, SCHEDULE_MOVED, SCHEDULES, SET_SCHEDULE,
    STANDINGS,
};
use crate::triggers::{self, Acts, First, Kind, Last, Named, Stands, keyed, text};
use crate::{Opus, canvas};

/// Owed when a schedule that starts a note is due, in its athanor's scope.
/// One that starts a reagent has its run in the commit that fires it.
pub const SCHEDULE_FIRED: RecordKind = RecordKind::new("opus.schedule.fired");

/// Rises with whatever is shown of a schedule: that there is one or is not,
/// when it is due, and what came of it.
pub(crate) const SCHEDULE_CHANGED: Head = Head::new("opus.schedule.changed");

/// How many of the times schedules of one person came due are kept.
pub(crate) const OCCURRENCES_KEPT: u64 = 100;

/// What a `SCHEDULE_FIRED` record says. What the note is and where it goes, its
/// owner takes by `Opus::take_note`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduleFired {
    pub schedule: StandingId,
    /// The time it was due, in Unix milliseconds.
    pub due_at: u64,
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
    pub(crate) id: StandingId,
    pub(crate) title: String,
    pub(crate) when: When,
    pub(crate) due: Due,
    pub(crate) starts: Starts,
    /// When it is next due. None for one that is paused or over.
    pub(crate) next: Option<u64>,
    pub(crate) last: Option<Last>,
    /// What it was written from: every scope that a turn which set it had
    /// read, for as long as anything of that stands.
    pub(crate) drew_on: ScopeSet,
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
            drew_on: read_scopes(row.text("source_scopes")?)?,
        })
    }
}

impl Schedule {
    /// What a turn's person is asked before it is ended.
    fn ending(&self) -> Result<About, arca::StoreError> {
        let of = (self.id, self.id.to_string());
        let set = (&self.title, &self.when, &self.starts);
        triggers::ending(of, &self.title, triggers::named(&self.starts), set)
    }

    /// Whether it is as `args` say already, as it `stands`.
    fn is_so(&self, args: &ScheduleSetArgs, stands: Stands) -> bool {
        let so = match args.paused.unwrap_or_default() {
            true => Stands::Paused,
            false => Stands::Decided,
        };
        self.title == args.title
            && self.when == args.when
            && self.starts == args.starts
            && stands == so
    }

    /// When it is next due, as it `stands`.
    fn next(&self, stands: Stands) -> Option<u64> {
        self.next.filter(|_| stands == Stands::Decided)
    }

    /// Whether it starts nothing until its person says so, as it `stands`.
    fn is_still(&self, stands: Stands) -> bool {
        stands != Stands::GivenBack && self.next(stands).is_none()
    }

    /// What it was written from that stays once it is as `args` say, which is
    /// all of it for as long as they leave anything of it as it was: a note said
    /// elsewhere is the same note, and so is what another reagent is given.
    fn stays(&self, args: &ScheduleSetArgs) -> ScopeSet {
        let starts = match (&self.starts, &args.starts) {
            (Starts::Thread(had), Starts::Thread(has)) => {
                had.note == has.note || had.thread == has.thread
            }
            (Starts::Reagent(had), Starts::Reagent(has)) => {
                had.input == has.input || had.entry == has.entry || had.function == has.function
            }
            (Starts::Thread(_), Starts::Reagent(_)) | (Starts::Reagent(_), Starts::Thread(_)) => {
                false
            }
        };
        if starts || self.title == args.title || self.when == args.when {
            self.drew_on.clone()
        } else {
            ScopeSet::new()
        }
    }
}

/// When something starts, as a card says it.
fn said(when: &When) -> String {
    match when {
        When::Cron(Cron { expression, zone }) => {
            let ahead = if *zone < 0 { '-' } else { '+' };
            let (hours, minutes) = (zone.abs() / 60, zone.abs() % 60);
            format!("{expression} at UTC{ahead}{hours:02}:{minutes:02}")
        }
        When::At(at) => fire::utc(*at),
    }
}

/// What a turn's person is asked before a schedule is as `args` say, in the
/// place of what it was `before`: all that would run while they are away. An
/// answer for good is for what is started, and of one there is for that one.
fn setting(
    args: &ScheduleSetArgs,
    before: Option<(&Schedule, Stands)>,
) -> Result<About, arca::StoreError> {
    let (starts, entry) = match &args.starts {
        Starts::Reagent(reagent) => {
            let entry = reagent.entry.unversioned();
            (entry.to_string(), Some(entry))
        }
        Starts::Thread(note) => (format!("a note in {}", note.thread), None),
    };
    let on = match before {
        Some((before, _)) => format!("{}, starting {starts}", before.id),
        None => starts,
    };
    let mut facts = Vec::new();
    if let Some((before, stands)) = before {
        facts.push(Fact::written("Changes", &before.title));
        facts.push(Fact::written("Starts now", triggers::named(&before.starts)));
        facts.push(Fact::written("Runs now", said(&before.when)));
        if before.is_still(stands) {
            facts.push(Fact::said("Is now", "Paused, or over"));
        }
    }
    facts.push(Fact::written("Called", &args.title));
    facts.push(Fact::written("When", said(&args.when)));
    facts.push(Fact::written("Starts", triggers::named(&args.starts)));
    facts.extend(match &args.starts {
        Starts::Reagent(reagent) => Fact::pieces("With", &json::write(reagent.input.value())),
        Starts::Thread(note) => Fact::pieces("Says", &note.note),
    });
    let is_paused = args.paused.unwrap_or_default();
    if is_paused {
        facts.push(Fact::said("Paused", "It starts nothing until it goes on"));
    }
    let was = before.map(|(it, stands)| {
        let is_still = it.is_still(stands);
        (it.id, &it.title, &it.when, &it.starts, is_still)
    });
    let so = (&args.title, &args.when, &args.starts, is_paused);
    triggers::about(on, entry, (was, so), facts)
}

pub(crate) fn find(
    rows: &impl ScopedRead,
    id: StandingId,
) -> Result<Option<Schedule>, arca::StoreError> {
    let id = id.to_string();
    rows.one(SCHEDULE, [("standing_id", Value::Text(&id))])
}

/// A schedule and all that is shown of how it went.
pub(crate) struct Standing {
    pub(crate) schedule: Schedule,
    pub(crate) status: &'static str,
    pub(crate) last_at: Option<u64>,
    /// How often it came due, and how often that failed.
    pub(crate) runs: u64,
    pub(crate) errors: u64,
    pub(crate) revision: u64,
}

struct Counted(Schedule, [u64; 3]);

impl Record for Counted {
    fn read(row: &Row<'_>) -> Result<Self, arca::StoreError> {
        let count = |name| triggers::number(row, name)?.ok_or(triggers::CORRUPT);
        Ok(Self(
            Schedule::read(row)?,
            [
                count("run_count")?,
                count("error_count")?,
                count("revision")?,
            ],
        ))
    }
}

/// Every schedule of an athanor, as it stands.
pub(crate) fn standings(rows: &impl ScopedRead) -> Result<Vec<Standing>, Refusal> {
    let found: Vec<Counted> = rows.many(STANDINGS, ())?;
    let now = rows.now().0;
    let stands = found.into_iter().map(|Counted(schedule, counts)| {
        let [runs, errors, revision] = counts;
        Ok(Standing {
            status: match state(rows, &schedule, now)? {
                ScheduleState::Active => "active",
                ScheduleState::Paused => "paused",
                ScheduleState::Over => "over",
            },
            last_at: schedule.last.as_ref().map(|last| last.at),
            schedule,
            runs,
            errors,
            revision,
        })
    });
    stands.collect()
}

/// Whether a schedule goes on at `now`, waits for its person, or has no time
/// ahead.
fn state(
    rows: &impl ScopedRead,
    schedule: &Schedule,
    now: u64,
) -> Result<ScheduleState, arca::StoreError> {
    Ok(if schedule.next.is_some() {
        ScheduleState::Active
    } else if triggers::later(rows, schedule.id, &schedule.due, now)?.is_none() {
        ScheduleState::Over
    } else {
        ScheduleState::Paused
    })
}

/// The time as a schedule's `revision` counts it.
fn moment(rows: &impl ScopedRead) -> Value<'static> {
    triggers::stored(rows.now().0.saturating_mul(1_000))
}

/// Writes down that what is shown of the schedule `id` is another now, if
/// that is a schedule.
pub(crate) fn moved(rows: &AthanorTx<'_, '_>, id: StandingId) -> Result<(), arca::StoreError> {
    let id = id.to_string();
    let now = [("now", moment(rows)), ("standing_id", Value::Text(&id))];
    ScopedTx::run(rows, SCHEDULE_MOVED, now)?;
    rows.signal(SCHEDULE_CHANGED);
    Ok(())
}

/// Counts `end` of `run` as a failure of the schedule that started it, if it
/// is one and one did.
pub(crate) fn ended(
    rows: &AthanorTx<'_, '_>,
    run: RunId,
    end: &RunEnd,
) -> Result<(), arca::StoreError> {
    if canvas::is_failure(end) {
        let run = run.to_string();
        let failed = [("now", moment(rows)), ("run_id", Value::Text(&run))];
        ScopedTx::run(rows, SCHEDULE_FAILED, failed)?;
        rows.signal(SCHEDULE_CHANGED);
    }
    Ok(())
}

/// Writes down that `id` came due at `due_at` and what came of it: the run it
/// started, or why it started nothing. One that starts a note has neither.
fn came_due(
    rows: &AthanorTx<'_, '_>,
    id: StandingId,
    due_at: u64,
    came: Result<Option<RunId>, &Refusal>,
) -> Result<(), arca::StoreError> {
    let (id, run) = (
        id.to_string(),
        came.ok().flatten().map(|run| run.to_string()),
    );
    let refused = came.err().map(|why| why.class);
    let at = triggers::stored(rows.now().0);
    let now = [
        ("last_at", at),
        ("last_run", text(&run)),
        ("failed", triggers::stored(refused.is_some().into())),
        ("now", moment(rows)),
        ("standing_id", Value::Text(&id)),
    ];
    ScopedTx::run(rows, SCHEDULE_CAME_DUE, now)?;
    let refused = refused.map(|class| triggers::written(&class)).transpose()?;
    let occurrence = [
        ("standing_id", Value::Text(&id)),
        ("due_at", triggers::stored(due_at)),
        ("fired_at", at),
        ("run_id", text(&run)),
        ("refused", text(&refused)),
    ];
    ScopedTx::run(rows, ADD_OCCURRENCE, occurrence)?;
    let kept = [("most", triggers::stored(OCCURRENCES_KEPT))];
    ScopedTx::run(rows, PAST_OCCURRENCES, kept)?;
    rows.signal(SCHEDULE_CHANGED);
    Ok(())
}

/// Has the schedule `id` say a note, which was written from what `drew_on`
/// names, as it fires for `due_at` by the revision `by` of its standing.
pub(crate) fn says(
    rows: &AthanorTx<'_, '_>,
    (id, by): (StandingId, Revision),
    due_at: u64,
    (note, drew_on): (&Note, &ScopeSet),
) -> Result<(), Refusal> {
    let fired = ScheduleFired {
        schedule: id,
        due_at,
    };
    let record = OutboxRecord {
        kind: SCHEDULE_FIRED,
        source_id: format!("{id}/{due_at}"),
        source_revision: Revision(1),
        payload: json!(fired),
    };
    triggers::says(rows, (id, by), (note, drew_on), record)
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
    let came = match &schedule.starts {
        Starts::Reagent(reagent) => acts
            .begins_in_time(
                Origin::Schedule,
                &reagent.entry,
                &reagent.function,
                reagent.input.value(),
                &schedule.drew_on,
            )?
            .map(Some),
        Starts::Thread(note) => {
            let said = (note, &schedule.drew_on);
            says(rows, (id, acts.live.revision()), due_at, said)?;
            Ok(None)
        }
    };
    acts.fires(&schedule.when, &schedule.due, due_at)?;
    let run = came.as_ref().map(|begun| begun.as_ref().map(|it| it.id));
    came_due(rows, id, due_at, run)?;
    Ok(came.ok().flatten())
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

    /// Sets a schedule, a new one or one there is. What is so already stays as
    /// it is, with the time it next starts at, though that has come. The
    /// person of a turn is asked before anything changes.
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
            let before = args.schedule.map(|id| {
                find(&rows, id)?.ok_or(NOT_FOUND)?;
                let stands = triggers::stands_now(&opus, tx, &grant, id)?;
                Ok::<_, Refusal>((find(&rows, id)?.ok_or(NOT_FOUND)?, stands))
            });
            let before = before.transpose()?;
            if let Some((before, _)) = &before {
                has_read(&op, &before.drew_on);
            }
            if let Some((it, stands)) = before.as_ref().filter(|(it, now)| it.is_so(args, *now)) {
                let (schedule, next) = (it.id, it.next(*stands));
                return Ok(ScheduleSetAnswer::Set { schedule, next });
            }
            let now = rows.now().0;
            let next = match args.schedule {
                Some(id) => triggers::later(&rows, id, &due, now)?,
                None => fire::next(&due, now),
            };
            // One that is over may be called something else, and one is not
            // set for a time that has passed.
            if next.is_none() && before.as_ref().is_none_or(|(it, _)| it.when != args.when) {
                return Err(NEVER);
            }
            if before.is_none() {
                triggers::has_room(&rows)?;
            }
            let about = setting(args, before.as_ref().map(|(it, stands)| (it, *stands)))?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(ScheduleSetAnswer::Asked { card });
            }
            // A turn may have read on since it was admitted.
            let mut drew_on = op.read_scopes(tx)?;
            if let Some((before, _)) = &before {
                drew_on.absorb(&before.stays(args));
            }
            let sources = write_scopes(&drew_on)?;
            let sources = ("source_scopes", Value::Text(&sources));
            let id = match before {
                Some((before, _)) => {
                    let id = before.id.to_string();
                    let id = ("standing_id", Value::Text(&id));
                    let [title, due, starts, entry] = said;
                    let now = [title, due, starts, entry, sources, id];
                    ScopedTx::run(&rows, SET_SCHEDULE, now)?;
                    before.id
                }
                None => {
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
                        sources,
                        ("standing_id", Value::Text(&named)),
                        ("call_key", text(&key)),
                        ("last_at", Value::Null),
                        ("last_run", Value::Null),
                        ("run_count", triggers::stored(0)),
                        ("error_count", triggers::stored(0)),
                        ("revision", moment(&rows)),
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
            let by = triggers::given_back(&opus, tx, &grant, id)?;
            triggers::due_at(&rows, (id, by), Kind::Schedule, next)?;
            Ok(ScheduleSetAnswer::Set { schedule: id, next })
        });
        set.await
    }

    /// The schedule the first call made, or changed, as it stands now. One of
    /// a turn's that is not as it said may have had its person asked, and have
    /// changed nothing: nobody can say.
    pub(crate) async fn was_set(
        &self,
        op: Repeat<ScheduleSet>,
    ) -> Result<ScheduleSetAnswer, Refusal> {
        const GONE: Refusal = Repeat::<ScheduleSet>::unanswerable();
        let opus = self.opus.clone();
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
            // As it is now, which another may have written since.
            found.drew_on.iter().for_each(|scope| op.drew_on(*scope));
            let stands = triggers::stands(&opus, tx, &rows, id)?;
            if op.is_by_a_turn() && !found.is_so(op.args(), stands) {
                return Err(GONE);
            }
            Ok(ScheduleSetAnswer::Set {
                schedule: id,
                next: found.next(stands),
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
            // That there is more says that the next one is there too.
            let found: Vec<Schedule> = found;
            found.iter().for_each(|it| has_read(&op, &it.drew_on));
            let (found, more) = triggers::page(found);
            let now = rows.now().0;
            let shown = |it: Schedule| {
                Ok(schedule::Schedule {
                    schedule: it.id,
                    state: state(&rows, &it, now)?,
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
            has_read(&op, &found.drew_on);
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

#[cfg(test)]
mod tests {
    use prima::json::Document;
    use prima::{ScopeId, SharedThreadId, ThreadId};

    use super::*;
    use crate::ops::schedule::Reagent;

    /// A schedule keeps what it is from while anything stands that a turn may
    /// have written, however much is said anew beside that.
    #[test]
    fn what_is_left_of_a_schedule_is_from_what_that_was_written_from() {
        let at = |at: u64| When::At(at);
        let notes = |thread: u8, note: &str| {
            Starts::Thread(Note {
                note: note.to_owned(),
                thread: ThreadId::mint(1, [thread; 10]),
            })
        };
        let runs = |entry: &str, function: &str, input: &str| {
            Starts::Reagent(Reagent {
                entry: prima::EntryRef::parse(entry).unwrap(),
                function: function.to_owned(),
                input: Document::parse(input).unwrap(),
            })
        };
        let studio = ScopeSet::from_iter([ScopeId::Shared(SharedThreadId::mint(1, [7; 10]))]);
        let had = |starts: Starts| Schedule {
            id: StandingId::mint(1, [1; 10]),
            title: "Tuesday".to_owned(),
            when: at(1),
            due: triggers::due(&at(1)).unwrap(),
            starts,
            next: None,
            last: None,
            drew_on: studio.clone(),
        };
        let says = |title: &str, when: When, starts: Starts| ScheduleSetArgs {
            schedule: None,
            title: title.to_owned(),
            when,
            starts,
            paused: None,
        };
        let (note, run) = (
            notes(1, "It is on."),
            runs("r:local.a", "api#go", "{\"n\":1}"),
        );
        for (had, args, stays) in [
            (
                had(note.clone()),
                says("Tuesday", at(2), notes(2, "Mine")),
                true,
            ),
            (
                had(note.clone()),
                says("Mine", at(1), notes(2, "Mine")),
                true,
            ),
            (
                had(note.clone()),
                says("Mine", at(2), notes(2, "It is on.")),
                true,
            ),
            (
                had(note.clone()),
                says("Mine", at(2), notes(1, "Mine")),
                true,
            ),
            (
                had(note.clone()),
                says("Mine", at(2), notes(2, "Mine")),
                false,
            ),
            (had(note), says("Mine", at(2), run.clone()), false),
            (
                had(run.clone()),
                says("Mine", at(2), runs("r:local.b", "api#do", "{\"n\":1}")),
                true,
            ),
            (
                had(run.clone()),
                says("Mine", at(2), runs("r:local.a", "api#do", "{}")),
                true,
            ),
            (
                had(run.clone()),
                says("Mine", at(2), runs("r:local.b", "api#go", "{}")),
                true,
            ),
            (
                had(run),
                says("Mine", at(2), runs("r:local.b", "api#do", "{}")),
                false,
            ),
        ] {
            let expected = if stays {
                studio.clone()
            } else {
                ScopeSet::new()
            };
            assert_eq!(
                had.stays(&args),
                expected,
                "{:?} {:?}",
                args.title,
                args.when
            );
        }
    }
}
