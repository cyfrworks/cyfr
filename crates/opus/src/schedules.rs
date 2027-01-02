// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Schedules: what starts something at its time, every time, though what it
//! started before still goes on.

use arca::{
    AthanorRead, AthanorTx, Head, Lane, OutboxRecord, Record, RecordKind, Row, ScopedRead,
    ScopedTx, Tx, Value, WallTime, WriteTx,
};
use prima::op::Operation;
use prima::words::in_words;
use prima::{Class, Reason, Refusal, Revision, RunId, ScopeSet, StandingId};
use sanctum::asking::{About, Leave};
use sanctum::authority::StandingKind;
use sanctum::cards::Fact;
use sanctum::{Admitted, Repeat};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::core::fire::{self, Due};
use crate::files::has_read;
use crate::ops::schedule::{
    self, CameTo, Cron, Note, ScheduleState, Started, StartedToday, Starts, When,
};
use crate::ops::{
    ScheduleDelete, ScheduleDeleteAnswer, ScheduleInspect, ScheduleInspectAnswer, ScheduleList,
    ScheduleListAnswer, SchedulePause, SchedulePauseAnswer, ScheduleResume, ScheduleResumeAnswer,
    ScheduleSet, ScheduleSetAnswer, ScheduleSetArgs,
};
use crate::rows::{read_scopes, view, write_scopes};
use crate::runs::{Begun, Origin, RunEnd, RunState};
use crate::tables::{
    ADD_OCCURRENCE, ADD_SCHEDULE, FIRST_DUE, OpusTables, PAST_OCCURRENCES, SCHEDULE,
    SCHEDULE_CALLED, SCHEDULE_CAME_DUE, SCHEDULE_FAILED, SCHEDULE_MOVED, SCHEDULE_TURNED,
    SCHEDULES, SET_SCHEDULE, STANDINGS,
};
use crate::triggers::{self, Acts, First, Kind, Last, Named, OVER, Stands, keyed, text};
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
    /// How far the clock it goes by is from UTC, in minutes. None for one that
    /// is due once.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zone: Option<i64>,
}

const NO_TIME: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("schedule_unreadable"),
    "A schedule has five fields: minute, hour, day, month and day of the week.",
);
const NEVER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("schedule_never"),
    "That time never comes.",
);

const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("schedule_not_found"),
    "There is no such schedule here.",
);

const OF_A_DAY: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_of_a_day"),
    "That thread is for one day only. Leave the thread out, and each note goes under Today.",
);
const CHANGED_SINCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("schedule_changed"),
    "The schedule was changed, paused or resumed in the meantime. Look at it again.",
);
const UNSEEN: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("schedule_unseen"),
    "A change has to say which schedule it is for, which revision it is based on, and whether \
     it was paused.",
);

/// A schedule as its athanor's rows have it.
pub(crate) struct Schedule {
    pub(crate) id: StandingId,
    pub(crate) title: String,
    pub(crate) when: When,
    pub(crate) due: Due,
    pub(crate) starts: Starts,
    /// The revision its person set it at.
    pub(crate) revision: u64,
    /// When its row has it due: none for one that is over, and nothing of one
    /// that is paused (`Schedule::next`).
    pub(crate) next: Option<u64>,
    pub(crate) last: Option<Last>,
    /// Whether it began a run then.
    has_begun: bool,
    /// What was noted then of why nothing began: empty where something did. None
    /// where no note of it is kept.
    noted: Option<String>,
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
            revision: triggers::number(row, "defined")?.ok_or(triggers::CORRUPT)?,
            next: triggers::number(row, "due_at")?,
            last: triggers::last(row)?,
            has_begun: triggers::number(row, "has_begun")? == Some(1),
            noted: crate::rows::optional(row, "noted")?,
            drew_on: read_scopes(row.text("source_scopes")?)?,
        })
    }
}

impl Schedule {
    /// The last time it came due and what came of that, with what the run had
    /// read, as a feed says it (`Feed::ran`).
    pub(crate) fn ran(
        &self,
        rows: &impl ScopedRead,
    ) -> Result<Option<(schedule::Last, ScopeSet)>, arca::StoreError> {
        let Some(Last { at, run }) = self.last else {
            return Ok(None);
        };
        let ran = run.map(|run| view(rows, run)).transpose()?.flatten();
        let read = ran.as_ref().map(|ran| ran.read_scopes.clone());
        let came_to = match ran.map(|ran| ran.state) {
            Some(RunState::Admitted | RunState::Running | RunState::Parked(_)) => CameTo::Running,
            Some(RunState::Ended(RunEnd::Completed(_))) => CameTo::Done,
            Some(RunState::Ended(RunEnd::Failed(_))) => CameTo::Failed,
            Some(RunState::Ended(RunEnd::Stopped)) => CameTo::Stopped,
            Some(RunState::Ended(RunEnd::Lapsed)) => CameTo::Lapsed,
            Some(RunState::Ended(RunEnd::Uncertain)) => CameTo::Uncertain,
            None if self.has_begun => CameTo::Gone,
            // What it starts now may be another thing than what it did then.
            None => match self.noted.as_deref() {
                Some("") => CameTo::Done,
                Some(_) => CameTo::Unstarted,
                None => CameTo::Gone,
            },
        };
        let last = schedule::Last { at, run, came_to };
        Ok(Some((last, read.unwrap_or_default())))
    }

    /// What a turn's person is asked before it is ended.
    fn ending(&self, opus: &Opus, rows: &AthanorRead<'_, '_>) -> Result<About, arca::StoreError> {
        let of = self.itself();
        let set = (&self.title, &self.when, &self.starts);
        let starts = triggers::named(opus, rows, &self.starts);
        triggers::ending(of, ("Name", &self.title), &starts, set)
    }

    /// The same before it is paused in `tx`.
    pub(crate) fn pausing(
        &self,
        opus: &Opus,
        tx: &WriteTx<'_>,
        rows: &AthanorRead<'_, '_>,
    ) -> Result<About, Refusal> {
        let starts = triggers::named(opus, rows, &self.starts);
        let mut facts = Fact::whole("Name", &self.title);
        facts.extend(Fact::whole("Starts", &starts));
        triggers::turning(opus, tx, self.itself(), self.revision, facts)
    }

    /// This schedule and no other, and what it is called.
    fn itself(&self) -> (StandingId, (String, Option<String>)) {
        let called = triggers::titled(&self.title, self.id);
        (self.id, (self.id.to_string(), Some(called)))
    }

    /// The same before it goes on: all that it then does.
    pub(crate) fn resuming(
        &self,
        opus: &Opus,
        tx: &WriteTx<'_>,
        rows: &AthanorRead<'_, '_>,
    ) -> Result<About, Refusal> {
        let starts = triggers::named(opus, rows, &self.starts);
        let facts = does(&self.title, &self.when, (&self.starts, &starts));
        triggers::turning(opus, tx, self.itself(), self.revision, facts)
    }

    /// Keeps that it stands as it does now, paused or going on, from what
    /// `drew_on` names as well.
    fn turned(
        &self,
        rows: &AthanorTx<'_, '_>,
        mut drew_on: ScopeSet,
    ) -> Result<(), arca::StoreError> {
        drew_on.absorb(&self.drew_on);
        let (sources, id) = (write_scopes(&drew_on)?, self.id.to_string());
        let now = [
            ("source_scopes", Value::Text(&sources)),
            ("standing_id", Value::Text(&id)),
        ];
        ScopedTx::run(rows, SCHEDULE_TURNED, now)?;
        Ok(())
    }

    /// Whether it is as `args` say already.
    fn is_so(&self, args: &ScheduleSetArgs) -> bool {
        self.title == args.title && self.when == args.when && self.starts == args.starts
    }

    /// When it is next due, as it `stands`.
    fn next(&self, stands: Stands) -> Option<u64> {
        self.next.filter(|_| stands == Stands::Decided)
    }
}

/// Refuses what `call` would have started where that cannot be. Whether it has
/// that function, or runs at all, says of the entry.
fn startable<O: Operation>(
    call: &Admitted<O>,
    opus: &Opus,
    rows: &impl ScopedRead,
    starts: &Starts,
) -> Result<(), Refusal> {
    if let Starts::Reagent(reagent) = starts {
        has_read(
            call,
            &opus.compendium.entries().drew_on(rows, &reagent.entry)?,
        );
    }
    triggers::reagent(rows, starts)?;
    Ok(())
}

/// When something starts, as a card says it: a line of five fields in words
/// too, where few of them say it.
pub(crate) fn said(when: &When) -> String {
    match when {
        When::Cron(Cron { expression, zone }) => {
            let zone = fire::zone_said(*zone);
            match fire::often(expression) {
                Some(often) => format!("{often}, {zone} ({expression})"),
                None => format!("{expression} at {zone}"),
            }
        }
        When::At(at) => fire::utc(*at),
    }
}

/// All that a schedule called `title` does, as a card shows it: what it starts
/// is `named` so.
fn does(title: &str, when: &When, (starts, named): (&Starts, &str)) -> Vec<Fact> {
    let mut facts = Fact::whole("Name", title);
    facts.push(Fact::written("When", said(when)));
    facts.extend(Fact::whole("Starts", named));
    facts.extend(match starts {
        Starts::Reagent(reagent) => Fact::whole("Input", &in_words(reagent.input.value())),
        Starts::Thread(note) => Fact::whole("Says", &note.note),
    });
    facts
}

/// What a turn's person is asked before a schedule is as `args` say, in the
/// place of what it was `before`: all that would run while they are away. An
/// answer for good is for what is started, and of one there is for that one.
fn setting(
    (opus, rows): (&Opus, &AthanorRead<'_, '_>),
    args: &ScheduleSetArgs,
    before: Option<(&Schedule, ScheduleState)>,
) -> Result<About, arca::StoreError> {
    let named = |starts: &Starts| triggers::named(opus, rows, starts);
    // By their ids, and by what each of them is called.
    let (starts, called, entry) = match &args.starts {
        Starts::Reagent(reagent) => {
            let entry = reagent.entry.unversioned();
            (entry.to_string(), entry.to_string(), Some(entry))
        }
        Starts::Thread(note) => {
            let place = triggers::place(&*opus.readers, rows, note.thread);
            let of = [triggers::noted_in(note.thread), place].map(|it| format!("a note in {it}"));
            let [starts, called] = of;
            (starts, called, None)
        }
    };
    let (on, called) = match before {
        Some((before, _)) => {
            let itself = [
                before.id.to_string(),
                triggers::titled(&before.title, before.id),
            ];
            let [on, title] = itself;
            (
                format!("{on}, starting {starts}"),
                format!("{title}, starting {called}"),
            )
        }
        None => (starts, called),
    };
    let mut facts = Vec::new();
    if let Some((before, state)) = before {
        facts.extend(Fact::whole("Changes the schedule", &before.title));
        facts.extend(Fact::whole("Until now: starts", &named(&before.starts)));
        facts.push(Fact::written("Until now: when", said(&before.when)));
        match state {
            ScheduleState::Active => {}
            ScheduleState::Paused => {
                facts.push(Fact::said("Until now: state", "Paused, and stays paused"))
            }
            ScheduleState::Over => {
                facts.push(Fact::said("Until now: state", "Over: its time had passed"))
            }
        }
    }
    facts.extend(does(
        &args.title,
        &args.when,
        (&args.starts, &named(&args.starts)),
    ));
    let was = before.map(|(it, state)| (it.id, &it.title, &it.when, &it.starts, state));
    let so = (&args.title, &args.when, &args.starts);
    triggers::about((on, Some(called)), entry, (was, so), facts)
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

/// Every schedule of an athanor, as it stands in `tx`, whose rows of it are
/// `rows`.
pub(crate) fn standings<'x>(
    opus: &Opus,
    tx: &impl Tx<'x>,
    rows: &impl ScopedRead,
) -> Result<Vec<Standing>, Refusal> {
    let found: Vec<Counted> = rows.many(STANDINGS, ())?;
    let stands = found.into_iter().map(|Counted(mut schedule, counts)| {
        let [runs, errors, revision] = counts;
        let stands = triggers::stands(opus, tx, rows, schedule.id)?;
        schedule.next = schedule.next(stands);
        Ok(Standing {
            status: match state(&schedule, stands) {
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

/// Whether a schedule that `stands` so goes on, waits for its person, though
/// its time has passed, or has no time ahead.
fn state(schedule: &Schedule, stands: Stands) -> ScheduleState {
    match stands {
        Stands::Paused => ScheduleState::Paused,
        // It had a time ahead as it was given back, and is due at that, though
        // it has passed since.
        Stands::GivenBack => ScheduleState::Active,
        Stands::Decided if schedule.next.is_some() => ScheduleState::Active,
        Stands::Decided => ScheduleState::Over,
    }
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
/// names, as it fires for `due_at`, one of the times `when` names, by the
/// revision `by` of its standing.
pub(crate) fn says(
    rows: &AthanorTx<'_, '_>,
    (id, by): (StandingId, Revision),
    (due_at, when): (u64, &When),
    (note, drew_on): (&Note, &ScopeSet),
) -> Result<(), Refusal> {
    let fired = ScheduleFired {
        schedule: id,
        due_at,
        zone: match when {
            When::Cron(cron) => Some(cron.zone),
            When::At(_) => None,
        },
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
            says(
                rows,
                (id, acts.live.revision()),
                (due_at, &schedule.when),
                said,
            )?;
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
        Starts::Thread(note) => note
            .thread
            .map_or(Started::Today(StartedToday {}), Started::Thread),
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
    /// it is. One that is changed goes on or stays paused as it did, and is due
    /// when it was unless its time is what changes: also one whose time has
    /// come, and that nobody has started yet. What its person saw of it, its
    /// revision and whether it was paused, is still so or nothing changes. The
    /// person of a turn is asked before anything does.
    pub(crate) async fn set(
        &self,
        op: Admitted<ScheduleSet>,
    ) -> Result<ScheduleSetAnswer, Refusal> {
        let due = triggers::due(&op.args().when).ok_or(NO_TIME)?;
        let opus = self.opus.clone();
        let set = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let (grant, args) = (op.enter(tx)?, op.args());
            let rows = tx.athanor(&grant);
            startable(&op, &opus, &rows, &args.starts)?;
            let entry = match &args.starts {
                Starts::Reagent(reagent) => Some(reagent.entry.unversioned().to_string()),
                Starts::Thread(_) => None,
            };
            let (when, starts) = (
                triggers::written(&args.when)?,
                triggers::written(&args.starts)?,
            );
            let seen = args.seen.zip(args.seen_paused);
            if [args.seen.is_some(), args.seen_paused.is_some()] != [args.schedule.is_some(); 2] {
                return Err(UNSEEN);
            }
            let before = args.schedule.map(|id| {
                find(&rows, id)?.ok_or(NOT_FOUND)?;
                let stands = triggers::stands_now(&opus, tx, &grant, id)?;
                Ok::<_, Refusal>((find(&rows, id)?.ok_or(NOT_FOUND)?, stands))
            });
            let before = before.transpose()?;
            if let Some((before, _)) = &before {
                has_read(&op, &before.drew_on);
            }
            if let Some((it, stands)) = before.as_ref().filter(|(it, _)| it.is_so(args)) {
                return Ok(ScheduleSetAnswer::Set {
                    schedule: it.id,
                    revision: it.revision,
                    next: it.next(*stands),
                });
            }
            let is = |(it, stands): &(Schedule, Stands)| (it.revision, *stands == Stands::Paused);
            if before.as_ref().map(is) != seen {
                return Err(CHANGED_SINCE);
            }
            let now = rows.now().0;
            let next = match &before {
                Some((it, stands)) if it.when == args.when => it.next(*stands),
                Some((it, _)) => Some(triggers::later(&rows, it.id, &due, now)?.ok_or(NEVER)?),
                None => Some(fire::next(&due, now).ok_or(NEVER)?),
            };
            if before.is_none() {
                triggers::has_room(&rows)?;
            }
            let was = before.as_ref().map(|(it, stands)| (it, state(it, *stands)));
            let own = tx.read_athanor(&grant);
            let is_as_it_was = before
                .as_ref()
                .is_some_and(|(it, _)| it.starts == args.starts);
            if !is_as_it_was && triggers::is_of_a_day(&opus, &own, &args.starts) {
                return Err(OF_A_DAY);
            }
            let about = setting((&opus, &own), args, was)?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(ScheduleSetAnswer::Asked { card });
            }
            // A turn may have read on since it was admitted.
            let mut drew_on = op.read_scopes(tx)?;
            if let Some((before, _)) = &before {
                drew_on.absorb(&before.drew_on);
            }
            let sources = write_scopes(&drew_on)?;
            let sources = ("source_scopes", Value::Text(&sources));
            let said = [
                ("title", Value::Text(&args.title)),
                ("due", Value::Text(&when)),
                ("starts", Value::Text(&starts)),
                ("entry", text(&entry)),
            ];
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
            let acts = opus.sanctum.standings().acting(tx, id)?;
            match acts {
                Some(by) => triggers::due_at(&rows, (id, by), Kind::Schedule, next)?,
                None => moved(&rows, id)?,
            }
            Ok(ScheduleSetAnswer::Set {
                schedule: id,
                revision: triggers::defined(&rows, id)?,
                next: next.filter(|_| acts.is_some()),
            })
        });
        set.await
    }

    /// Has a schedule start nothing until it is resumed: nothing more is asked
    /// of it than that it is as its person saw it. The person of a turn is
    /// asked first.
    pub(crate) async fn pause(
        &self,
        op: Admitted<SchedulePause>,
    ) -> Result<SchedulePauseAnswer, Refusal> {
        let opus = self.opus.clone();
        let paused = self.opus.sanctum.store().write(op.lane(), move |tx| {
            let (grant, args) = (op.enter(tx)?, op.args());
            let rows = tx.athanor(&grant);
            let it = find(&rows, args.schedule)?.ok_or(NOT_FOUND)?;
            has_read(&op, &it.drew_on);
            if it.revision != args.seen {
                return Err(CHANGED_SINCE);
            }
            let paused = SchedulePauseAnswer::Paused { schedule: it.id };
            if triggers::stands(&opus, tx, &rows, it.id)? == Stands::Paused {
                return Ok(paused);
            }
            let about = it.pausing(&opus, tx, &tx.read_athanor(&grant))?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(SchedulePauseAnswer::Asked { card });
            }
            it.turned(&rows, op.read_scopes(tx)?)?;
            triggers::pause(&opus, tx, &grant, it.id)?;
            Ok(paused)
        });
        paused.await
    }

    /// Has one that is paused go on, from the next time it names after now.
    /// The person of a turn is asked first.
    pub(crate) async fn resume(
        &self,
        op: Admitted<ScheduleResume>,
    ) -> Result<ScheduleResumeAnswer, Refusal> {
        let opus = self.opus.clone();
        let resumed = self.opus.sanctum.store().write(op.lane(), move |tx| {
            let (grant, args) = (op.enter(tx)?, op.args());
            let (rows, id) = (tx.athanor(&grant), args.schedule);
            find(&rows, id)?.ok_or(NOT_FOUND)?;
            let stands = triggers::stands_now(&opus, tx, &grant, id)?;
            let it = find(&rows, id)?.ok_or(NOT_FOUND)?;
            has_read(&op, &it.drew_on);
            if it.revision != args.seen {
                return Err(CHANGED_SINCE);
            }
            if stands != Stands::Paused {
                let next = it.next(stands);
                return Ok(ScheduleResumeAnswer::Resumed { schedule: id, next });
            }
            startable(&op, &opus, &rows, &it.starts)?;
            if triggers::later(&rows, id, &it.due, rows.now().0)?.is_none() {
                return Err(OVER);
            }
            let about = it.resuming(&opus, tx, &tx.read_athanor(&grant))?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(ScheduleResumeAnswer::Asked { card });
            }
            it.turned(&rows, op.read_scopes(tx)?)?;
            let by = triggers::given_back(&opus, tx, &grant, id)?;
            let next = triggers::later(&rows, id, &it.due, rows.now().0)?;
            triggers::due_at(&rows, (id, by), Kind::Schedule, next)?;
            Ok(ScheduleResumeAnswer::Resumed { schedule: id, next })
        });
        resumed.await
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
            if op.is_by_a_turn() && !found.is_so(op.args()) {
                return Err(GONE);
            }
            Ok(ScheduleSetAnswer::Set {
                schedule: id,
                revision: found.revision,
                next: found.next(stands),
            })
        });
        found.await
    }

    pub(crate) async fn list(
        &self,
        op: Admitted<ScheduleList>,
    ) -> Result<ScheduleListAnswer, Refusal> {
        let opus = self.opus.clone();
        let listed = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let after = op.args().after.map(|id| id.to_string());
            let found = triggers::after(&rows, SCHEDULES, &after.unwrap_or_default())?;
            // That there is more says that the next one is there too.
            let found: Vec<Schedule> = found;
            found.iter().for_each(|it| has_read(&op, &it.drew_on));
            let shown = |it: Schedule| {
                let stands = triggers::stands(&opus, tx, &rows, it.id)?;
                let last = it.ran(&rows)?.map(|(last, read)| {
                    has_read(&op, &read);
                    last
                });
                Ok(schedule::Schedule {
                    schedule: it.id,
                    revision: it.revision,
                    state: state(&it, stands),
                    next: it.next(stands),
                    title: it.title,
                    starts: started(&it.starts),
                    when: it.when,
                    last,
                })
            };
            let schedules = found.into_iter().map(shown);
            let schedules: Vec<_> = schedules.collect::<Result<_, Refusal>>()?;
            let (schedules, more) = triggers::page(schedules, &op);
            let next = schedules.last().filter(|_| more).map(|it| it.schedule);
            Ok(ScheduleListAnswer::Schedules { schedules, next })
        });
        listed.await
    }

    /// The whole of a schedule, as `set` takes it: what its person changes
    /// begins from this.
    pub(crate) async fn inspect(
        &self,
        op: Admitted<ScheduleInspect>,
    ) -> Result<ScheduleInspectAnswer, Refusal> {
        let opus = self.opus.clone();
        let inspected = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let it = find(&rows, op.args().schedule)?.ok_or(NOT_FOUND)?;
            has_read(&op, &it.drew_on);
            let stands = triggers::stands(&opus, tx, &rows, it.id)?;
            Ok(ScheduleInspectAnswer::Schedule {
                state: state(&it, stands),
                exact: match &it.starts {
                    Starts::Reagent(reagent) => reagent.input.value().is_exact_in_doubles(),
                    Starts::Thread(_) => true,
                },
                schedule: it.id,
                revision: it.revision,
                title: it.title,
                when: it.when,
                starts: it.starts,
            })
        });
        inspected.await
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
            let about = found.ending(&opus, &tx.read_athanor(&grant))?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(ScheduleDeleteAnswer::Asked { card });
            }
            triggers::end(&opus, tx, &grant, schedule)?;
            Ok(ScheduleDeleteAnswer::Deleted { schedule })
        });
        ended.await
    }
}
