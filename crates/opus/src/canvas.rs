// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `runs.changes`, `schedules.changes` and `schedule_runs.changes`: what a
//! canvas draws of a person's runs and of their schedules. Why something failed
//! is told as its class and its cause, and never in words: those may be a
//! reagent's own.

use arca::{EitherRead, ReadTx, Record, Row, ScopedRead, StoreError, Value};
use prima::json::Document;
use prima::op::Projected;
use prima::{Class, Reason, Refusal, RunId, Seq, StandingId, Stream};
use sanctum::{Event, Grant, Picture, Source, Telling, projects};
use serde::Serialize;

use crate::Opus;
use crate::core::fire::utc;
use crate::ops::schedule::{Starts, When};
use crate::ops::{RunsChanges, ScheduleRunsChanges, SchedulesChanges};
use crate::rows::{CORRUPT, end_of, optional};
use crate::runs::{RUN_ENDED, RUN_STARTED, RunEnd};
use crate::schedules::{SCHEDULE_CHANGED, Standing, standings};
use crate::tables::{OCCURRENCES, RECENT_RUNS};
use crate::triggers::{noted_in, number, standing, stored};

/// How many runs, and how many times schedules were due, are drawn.
const RECENT: u64 = 20;

const UNWRITABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("item_unwritable"),
    "Something went wrong.",
);

/// Why something failed, as far as a page is told.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
struct Why {
    class: Class,
    cause: &'static str,
}

impl Why {
    const fn of(class: Class) -> Self {
        let cause = match class {
            Class::Internal | Class::Corrupt | Class::Conflict | Class::Stale => "failed",
            Class::Cancelled => "cancelled",
            Class::Timeout => "timed_out",
            Class::Unauthenticated | Class::Forbidden | Class::NotOwner => "refused",
            Class::SetupRequired => "needs_setup",
            Class::ConfirmationRequired => "stopped_at_question",
            Class::RateLimited => "rate_limited",
            Class::Unavailable => "unavailable",
            Class::InvalidArgument => "bad_input",
            Class::NotFound => "not_found",
            Class::Uncertain => "uncertain",
        };
        Self { class, cause }
    }
}

/// How a run that ended is drawn: only one whose function returned is
/// completed.
fn drawn(end: &RunEnd) -> (&'static str, Option<Why>) {
    let failed = |class| ("failed", Some(Why::of(class)));
    match end {
        RunEnd::Completed(_) => ("completed", None),
        RunEnd::Failed(why) => failed(why.class),
        RunEnd::Stopped => ("cancelled", Some(Why::of(Class::Cancelled))),
        // Nobody was there to answer what it asked.
        RunEnd::Lapsed => failed(Class::ConfirmationRequired),
        RunEnd::Uncertain => failed(Class::Uncertain),
    }
}

/// Whether `end` is a failure of what was run. What was given input it could
/// not use, or stopped at a question, was turned back and did not fail.
pub(crate) fn is_failure(end: &RunEnd) -> bool {
    match end {
        RunEnd::Completed(_) | RunEnd::Stopped | RunEnd::Lapsed => false,
        RunEnd::Failed(why) => !matches!(
            why.class,
            Class::InvalidArgument | Class::ConfirmationRequired
        ),
        RunEnd::Uncertain => true,
    }
}

/// A time as a place in what changes, in microseconds. What ended comes
/// after what began in the same millisecond.
const fn begun(at: u64) -> u64 {
    at.saturating_mul(1_000)
}

const fn over(at: u64) -> u64 {
    begun(at).saturating_add(1)
}

fn document(item: &impl Serialize) -> Result<Document, Refusal> {
    let text = serde_json::to_string(item).map_err(|_| UNWRITABLE)?;
    Document::parse(&text).map_err(|_| UNWRITABLE)
}

/// A run as its athanor's rows have it, and none of what it returned.
struct Run {
    id: RunId,
    parent: Option<String>,
    entry: String,
    function: String,
    origin: String,
    started_at: u64,
    ended_at: Option<u64>,
    end: Option<RunEnd>,
    /// Which case it returned, of a function that returns one of two.
    answered: Option<String>,
}

fn ended(row: &Row<'_>) -> Result<Option<RunEnd>, StoreError> {
    end_of(optional(row, "ended")?, optional(row, "refusal")?, None)
}

impl Record for Run {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            id: RunId::parse(row.text("run_id")?).map_err(|_| CORRUPT)?,
            parent: optional(row, "parent_id")?,
            entry: row.text("entry")?.to_owned(),
            function: row.text("function")?.to_owned(),
            origin: row.text("origin")?.to_owned(),
            started_at: number(row, "started_at")?.ok_or(CORRUPT)?,
            ended_at: number(row, "ended_at")?,
            end: ended(row)?,
            answered: optional(row, "answered")?,
        })
    }
}

#[derive(Serialize)]
struct RunItem<'a> {
    kind: &'static str,
    execution_id: RunId,
    parent_execution_id: Option<&'a str>,
    reference: &'a str,
    function: &'a str,
    duration_ms: Option<u64>,
    started_at: String,
    ended_at: Option<String>,
    error: Option<Why>,
    origin: &'a str,
    /// Nobody runs one again but by asking anew.
    retryable: bool,
    answered: Option<&'a str>,
    revision: u64,
    at: String,
}

impl Run {
    /// Its place in what changes, and when it came to it.
    fn moved(&self) -> (u64, u64) {
        match (&self.end, self.ended_at) {
            (None, _) => (begun(self.started_at), self.started_at),
            // The home knows that it ended before its athanor says when.
            (Some(_), None) => (over(self.started_at), self.started_at),
            (Some(_), Some(at)) => (over(at), at),
        }
    }

    fn item(&self) -> Result<Document, Refusal> {
        let (kind, error) = self.end.as_ref().map_or(("started", None), drawn);
        let (revision, at) = self.moved();
        document(&RunItem {
            kind,
            execution_id: self.id,
            parent_execution_id: self.parent.as_deref(),
            reference: &self.entry,
            function: &self.function,
            duration_ms: self.ended_at.map(|at| at.saturating_sub(self.started_at)),
            started_at: utc(self.started_at),
            ended_at: self.ended_at.map(utc),
            error,
            origin: &self.origin,
            retryable: false,
            answered: self.answered.as_deref(),
            revision,
            at: utc(at),
        })
    }
}

/// The last runs that were started, the first of them first.
fn runs(rows: &impl ScopedRead) -> Result<Picture<Document>, Refusal> {
    // Past every id there is.
    let last = [("before", Value::Text("f")), ("most", stored(RECENT))];
    let found: Vec<Run> = rows.many(RECENT_RUNS, last)?;
    let revision = found.iter().map(|run| run.moved().0).max();
    let items = found.iter().rev();
    let items = items.map(|run| Ok((run.id.to_string(), run.item()?)));
    Ok(Picture {
        items: items.collect::<Result<_, Refusal>>()?,
        revision: revision.unwrap_or_default(),
    })
}

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum ScheduleItem<'a> {
    Changed {
        schedule_id: StandingId,
        name: &'a str,
        reference: String,
        /// None of one that is due once.
        cron_expression: Option<&'a str>,
        status: &'static str,
        next_run_at: Option<String>,
        last_run_at: Option<String>,
        run_count: u64,
        error_count: u64,
        revision: u64,
        at: String,
    },
    Removed {
        schedule_id: &'a str,
        revision: u64,
        at: String,
    },
}

fn schedule(it: &Standing) -> Result<Document, Refusal> {
    let of = &it.schedule;
    document(&ScheduleItem::Changed {
        schedule_id: of.id,
        name: &of.title,
        reference: match &of.starts {
            Starts::Reagent(reagent) => reagent.entry.to_string(),
            Starts::Thread(note) => noted_in(note.thread),
        },
        cron_expression: match &of.when {
            When::Cron(cron) => Some(&cron.expression),
            When::At(_) => None,
        },
        status: it.status,
        next_run_at: of.next.map(utc),
        last_run_at: it.last_at.map(utc),
        run_count: it.runs,
        error_count: it.errors,
        revision: it.revision,
        at: utc(it.revision / 1_000),
    })
}

/// Every schedule there is, those that are paused with them.
fn schedules(
    opus: &Opus,
    tx: &ReadTx<'_>,
    rows: &impl ScopedRead,
) -> Result<Picture<Document>, Refusal> {
    let found = standings(opus, tx, rows)?;
    let revision = found.iter().map(|it| it.revision).max();
    let items = found.iter();
    let items = items.map(|it| Ok((it.schedule.id.to_string(), schedule(it)?)));
    Ok(Picture {
        items: items.collect::<Result<_, Refusal>>()?,
        revision: revision.unwrap_or_default(),
    })
}

/// One time a schedule was due, and what came of it.
struct Occurrence {
    schedule: StandingId,
    due_at: u64,
    fired_at: u64,
    run: Option<RunId>,
    /// Why it started nothing.
    refused: Option<Class>,
    end: Option<RunEnd>,
    ended_at: Option<u64>,
}

impl Record for Occurrence {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let run = optional(row, "run_id")?;
        let run = run.map(|run| RunId::parse(&run).map_err(|_| CORRUPT));
        let refused = optional(row, "refused")?;
        let refused = refused.map(|class| serde_json::from_str(&class).map_err(|_| CORRUPT));
        Ok(Self {
            schedule: standing(row)?,
            due_at: number(row, "due_at")?.ok_or(CORRUPT)?,
            fired_at: number(row, "fired_at")?.ok_or(CORRUPT)?,
            run: run.transpose()?,
            refused: refused.transpose()?,
            end: ended(row)?,
            ended_at: number(row, "ended_at")?,
        })
    }
}

#[derive(Serialize)]
struct OccurrenceItem<'a> {
    kind: &'static str,
    schedule_id: StandingId,
    occurrence_id: &'a str,
    execution_id: Option<RunId>,
    scheduled_for: String,
    reason: Option<Why>,
    revision: u64,
    at: String,
}

impl Occurrence {
    /// Why it failed: it started nothing, or what it started failed.
    fn failed(&self) -> Option<Why> {
        let of_run = self.end.as_ref().filter(|end| is_failure(end));
        self.refused
            .map(Why::of)
            .or_else(|| of_run.and_then(|end| drawn(end).1))
    }

    fn moved(&self) -> (u64, u64) {
        match self.ended_at.filter(|_| self.failed().is_some()) {
            Some(at) => (over(at), at),
            None => (begun(self.fired_at), self.fired_at),
        }
    }

    fn item(&self) -> Result<(String, Document), Refusal> {
        let id = format!("{}/{}", self.schedule, self.due_at);
        let reason = self.failed();
        let (revision, at) = self.moved();
        let item = document(&OccurrenceItem {
            kind: if reason.is_some() { "failed" } else { "fired" },
            schedule_id: self.schedule,
            occurrence_id: &id,
            execution_id: self.run,
            scheduled_for: utc(self.due_at),
            reason,
            revision,
            at: utc(at),
        })?;
        Ok((id, item))
    }
}

/// The last times schedules were due, the first of them first.
fn occurrences(rows: &impl ScopedRead) -> Result<Picture<Document>, Refusal> {
    let most: [(&str, Value<'_>); 1] = [("most", stored(RECENT))];
    let found: Vec<Occurrence> = rows.many(OCCURRENCES, most)?;
    let revision = found.iter().map(|it| it.moved().0).max();
    let items = found.iter().rev().map(Occurrence::item);
    Ok(Picture {
        items: items.collect::<Result<_, Refusal>>()?,
        revision: revision.unwrap_or_default(),
    })
}

type Items = Source<Event<Projected<Document>>>;

/// Of one that is past the last ones that are drawn there is nothing to say.
fn passes() -> Telling<Document> {
    Telling::Each(Box::new(|_, _| Ok(None)))
}

impl Opus {
    pub(crate) async fn run_changes(
        &self,
        grant: Grant<RunsChanges>,
        after: Option<Seq>,
    ) -> Result<Items, Refusal> {
        let look = |_: &ReadTx<'_>, rows: &EitherRead<'_, '_>, _: &Of<RunsChanges>| runs(rows);
        let (store, heads) = (self.sanctum.store(), [RUN_STARTED, RUN_ENDED]);
        projects(store, grant, heads, after, passes(), look).await
    }

    pub(crate) async fn schedule_changes(
        &self,
        grant: Grant<SchedulesChanges>,
        after: Option<Seq>,
    ) -> Result<Items, Refusal> {
        let opus = self.clone();
        let look = move |tx: &ReadTx<'_>, rows: &EitherRead<'_, '_>, _: &Of<SchedulesChanges>| {
            schedules(&opus, tx, rows)
        };
        let removed = |schedule_id: &str, at: u64| {
            document(&ScheduleItem::Removed {
                schedule_id,
                // Whatever it was at, it was so before now.
                revision: begun(at).saturating_add(999),
                at: utc(at),
            })
            .map(Some)
        };
        let telling = Telling::Each(Box::new(removed));
        let (store, heads) = (self.sanctum.store(), [SCHEDULE_CHANGED, RUN_ENDED]);
        projects(store, grant, heads, after, telling, look).await
    }

    pub(crate) async fn occurrence_changes(
        &self,
        grant: Grant<ScheduleRunsChanges>,
        after: Option<Seq>,
    ) -> Result<Items, Refusal> {
        let look = |_: &ReadTx<'_>, rows: &EitherRead<'_, '_>, _: &Of<ScheduleRunsChanges>| {
            occurrences(rows)
        };
        let (store, heads) = (self.sanctum.store(), [SCHEDULE_CHANGED, RUN_ENDED]);
        projects(store, grant, heads, after, passes(), look).await
    }
}

type Of<S> = <S as Stream>::Subject;

#[cfg(test)]
mod tests;
