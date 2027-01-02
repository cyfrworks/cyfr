// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What starts by itself, whatever starts it: a time, a delivery or an
//! interval. Each acts under a standing of its person's and keeps no right.
//!
//! The home's own lists have a row for each that may start something, which
//! is found before anyone's rows are entered: `opus_due` by its time, and
//! `opus_slugs` by its address. What is found there is claimed in one
//! transaction, in which Sanctum says that its standing acts
//! (`Standings::hold`), and one whose standing does not is taken off the list
//! until it is given back. Of a person who waits for their account nothing is
//! claimed until it was read, and nobody else waits for that.

use std::time::Duration;

use arca::{
    AthanorGrant, AthanorRead, AthanorTx, Change, Delivered, Head, Lane, OutboxRecord, Query,
    Record, Row, ScopedRead, ScopedTx, Tx, Value, WriteTx,
};
use compendium::Start;
use prima::answer;
use prima::digest::Digest;
use prima::json;
use prima::task::{Exit, Work};
use prima::words::{counted, in_words};
use prima::{
    AthanorId, Class, EntryRef, OpName, Operation, Reason, Refusal, Revision, RunId, ScopeSet, Seq,
    StandingId, ThreadId,
};
use sanctum::asking::{About, Doing};
use sanctum::cards::{Also, Defining, Fact, MAX_VALUE_CHARS, spelled};
use sanctum::ops::SystemReenable;
use sanctum::ops::system::SystemReenableArgs;
use sanctum::{Admitted, CallKey, StandingLive};
use serde::Serialize;

use crate::card::{self, cut, said};
use crate::core::fire::{self, Cron, Due, Fired};
use crate::core::shape::Shape;
use crate::ops::schedule::{Note, Reagent, Starts, When};
use crate::ports::{Called, RunReaders};
use crate::rows::{self, HomeRows};
use crate::runs::{Begun, Ending, NewRun, Origin, RunEnd, settle, settle_anywhere, undecided};
use crate::schedules::SCHEDULE_CHANGED;
use crate::standing::Changes;
use crate::tables::{
    ADD_ARMED, ADD_DUE, ADD_FIRES, ADD_NOTE, ADD_SLUG, AHEAD, ARMED, DROP_ARMED, DROP_DELIVERIES,
    DROP_DUE, DROP_FEED, DROP_FIRES, DROP_NOTE, DROP_NOTES_BEFORE, DROP_OCCURRENCES, DROP_SCHEDULE,
    DROP_SLUG, DROP_WEBHOOK, DUE, DUE_AFTER, DUE_OF, EVERY_DUE, FEED_DEFINED, FIRES_ABOUT,
    FIRES_BEFORE, FIRES_GO_ON, NOTE, OPEN_OF, OpusTables, SCHEDULE_DEFINED, SET_ARMED, TRIGGERS,
};
use crate::{Opus, feeds, revisions, schedules, webhooks};

/// Rises when something is due at another time than it was.
pub(crate) const DUE_CHANGED: Head = Head::new("opus.due.changed");

/// The most time that passes before the clock is looked at again: it may
/// have been set, or the machine may have slept.
const LOOK_EVERY: Duration = Duration::from_secs(1);
/// How far back the clock goes before that is one that was set back.
const SET_BACK_MS: u64 = 1_000;
/// How soon what could not be started is tried again.
const AGAIN_MS: u64 = 30_000;
/// How many of the times one that was fired is followed by are looked at in
/// one transaction for the first that was not.
const LOOKS: usize = 64;
/// How many runs one transaction stops, and how much of what one that was
/// ended left it deletes.
const STOPS: usize = 32;
const FORGETS: u64 = 1_000;
/// How much of one person's starts by itself, whatever starts it: what is
/// taken from them at once when they leave is no more than that.
const MOST: u64 = 128;

const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("trigger_limit"),
    "You have 128 schedules, webhooks and feeds, the most you can have. Finished and paused ones count too. Delete one first.",
);
const UNUSED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("entry_not_active"),
    "No version of this reagent is in use. Choose one first.",
);
pub(crate) const OVER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("schedule_over"),
    "Its time has passed. Set another time first.",
);
const NO_FUNCTION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("function_unknown"),
    "This reagent has no function with that name.",
);

/// What is found in the list of what is due.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    Schedule,
    Feed,
}

impl Kind {
    const fn name(self) -> &'static str {
        match self {
            Self::Schedule => "schedule",
            Self::Feed => "feed",
        }
    }
}

/// One that is due, and when.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Waits {
    pub(crate) standing: StandingId,
    pub(crate) kind: Kind,
    pub(crate) due_at: u64,
}

/// A row that does not read as what was written there.
pub(crate) const CORRUPT: arca::StoreError = arca::StoreError::Corrupt {
    statement: "opus_schedules",
};

type Read<T> = Result<T, arca::StoreError>;

pub(crate) fn number(row: &Row<'_>, name: &str) -> Read<Option<u64>> {
    match row.get(name)? {
        Value::Null => Ok(None),
        Value::Integer(number) => u64::try_from(number).map(Some).map_err(|_| CORRUPT),
        _ => Err(CORRUPT),
    }
}

/// What is stored of a number: every one here is far below the most a row
/// holds.
pub(crate) fn stored(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

pub(crate) fn text(value: &Option<String>) -> Value<'_> {
    value.as_deref().map_or(Value::Null, Value::Text)
}

pub(crate) fn standing(row: &Row<'_>) -> Read<StandingId> {
    StandingId::parse(row.text("standing_id")?).map_err(|_| CORRUPT)
}

/// What a column holds as JSON.
pub(crate) fn parsed<T: serde::de::DeserializeOwned>(row: &Row<'_>, name: &str) -> Read<T> {
    serde_json::from_str(row.text(name)?).map_err(|_| CORRUPT)
}

pub(crate) fn written<T: serde::Serialize>(value: &T) -> Read<String> {
    serde_json::to_string(value).map_err(|_| arca::StoreError::Internal)
}

/// The key a trigger was made under, as its row holds it.
pub(crate) fn keyed(key: &CallKey) -> String {
    format!("{}/{}", key.person(), key.key())
}

impl Record for Waits {
    fn read(row: &Row<'_>) -> Read<Self> {
        let kind = row.text("kind")?;
        let kinds = [Kind::Schedule, Kind::Feed];
        Ok(Self {
            standing: standing(row)?,
            kind: (kinds.into_iter().find(|it| it.name() == kind)).ok_or(CORRUPT)?,
            due_at: number(row, "due_at")?.ok_or(CORRUPT)?,
        })
    }
}

/// A trigger, by its standing alone.
pub(crate) struct Named(pub(crate) StandingId);

impl Record for Named {
    fn read(row: &Row<'_>) -> Read<Self> {
        standing(row).map(Self)
    }
}

/// A run, by its id alone.
pub(crate) struct NamedRun(pub(crate) RunId);

impl Record for NamedRun {
    fn read(row: &Row<'_>) -> Read<Self> {
        RunId::parse(row.text("run_id")?)
            .map(Self)
            .map_err(|_| CORRUPT)
    }
}

pub(crate) struct Count(pub(crate) u64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Read<Self> {
        number(row, "n")?.ok_or(CORRUPT).map(Self)
    }
}

/// When the first of some is due, if any is.
pub(crate) struct First(pub(crate) Option<u64>);

impl Record for First {
    fn read(row: &Row<'_>) -> Read<Self> {
        number(row, "due_at").map(Self)
    }
}

/// The last time a trigger started something, and the run it did.
pub(crate) struct Last {
    pub(crate) at: u64,
    pub(crate) run: Option<RunId>,
}

/// What a row says of it, if it ever did.
pub(crate) fn last(row: &Row<'_>) -> Read<Option<Last>> {
    let run = match row.get("last_run")? {
        Value::Null => None,
        Value::Text(run) => Some(RunId::parse(run).map_err(|_| CORRUPT)?),
        _ => return Err(CORRUPT),
    };
    Ok(number(row, "last_at")?.map(|at| Last { at, run }))
}

impl Record for Fired {
    fn read(row: &Row<'_>) -> Read<Self> {
        let at = |name| number(row, name)?.ok_or(CORRUPT);
        Ok(Self {
            first: at("first_at")?,
            last: at("last_at")?,
            due: due(&parsed(row, "due")?).ok_or(CORRUPT)?,
        })
    }
}

/// When what `when` says is due. None for what is no such thing.
pub(crate) fn due(when: &When) -> Option<Due> {
    match when {
        When::Cron(cron) => Cron::read(&cron.expression, cron.zone).map(Due::Cron),
        When::At(at) => Some(Due::At(*at)),
    }
}

/// Whether `at` is a time `id` was fired for.
fn fired(rows: &impl ScopedRead, id: StandingId, at: u64) -> Read<bool> {
    let id = id.to_string();
    let about = [("standing_id", Value::Text(&id)), ("at", stored(at))];
    let about: Vec<Fired> = rows.many(FIRES_ABOUT, about)?;
    Ok(about.iter().any(|fired| fired.has(at)))
}

/// The first time after `after`, as `due` names them, that `id` was not
/// fired for: a clock that was ahead fired some that are still to come.
/// Where a great many were it is one of those, and is looked past in its
/// turn.
pub(crate) fn later(
    rows: &impl ScopedRead,
    id: StandingId,
    due: &Due,
    after: u64,
) -> Read<Option<u64>> {
    let named = id.to_string();
    let mut next = fire::next(due, after);
    for _ in 0..LOOKS {
        let Some(at) = next else {
            return Ok(None);
        };
        let about = [("standing_id", Value::Text(&named)), ("at", stored(at))];
        let about: Vec<Fired> = rows.many(FIRES_ABOUT, about)?;
        let Some(over) = about.iter().find(|fired| fired.has(at)) else {
            return Ok(next);
        };
        // Of the same rule, all of them were.
        let past = if over.due == *due { over.last } else { at };
        next = fire::next(due, past);
    }
    Ok(next)
}

/// By which revision of its standing it was decided when a trigger is due.
struct Armed(Revision);

impl Record for Armed {
    fn read(row: &Row<'_>) -> Read<Self> {
        let of = number(row, "standing_rev")?.ok_or(CORRUPT)?;
        Ok(Self(Revision(of)))
    }
}

/// By which revision of its standing it was last decided when `id` is due.
fn armed(rows: &impl ScopedRead, id: StandingId) -> Read<Option<Revision>> {
    let id = id.to_string();
    let armed: Option<Armed> = rows.one(ARMED, [("standing_id", Value::Text(&id))])?;
    Ok(armed.map(|Armed(by)| by))
}

/// How a trigger stands with its person, whatever is found of it where it is
/// looked for: that is brought in line as the record of each change is heard.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Stands {
    /// Its standing does not act.
    Paused,
    /// It was given back, and it is still to be decided when it is due.
    GivenBack,
    /// It acts, and is due as was decided since it does, or at no time.
    Decided,
}

/// How `id` stands in `tx`, whose rows of its person's are `rows`.
pub(crate) fn stands<'x>(
    opus: &Opus,
    tx: &impl Tx<'x>,
    rows: &impl ScopedRead,
    id: StandingId,
) -> Result<Stands, Refusal> {
    let acting = opus.sanctum.standings().acting(tx, id)?;
    Ok(match acting {
        None => Stands::Paused,
        by if armed(rows, id)? == by => Stands::Decided,
        Some(_) => Stands::GivenBack,
    })
}

/// Has what is due at `due_at`, by no revision of its standing that is known,
/// be so by the one that acts: it was here before any was kept, and its right
/// is what it is once `opus.standing` has heard all there is of it. Until then
/// it stays as it is, for that to arm. Whether it is armed now.
fn arms_what_was_here<'x>(
    tx: &WriteTx<'x>,
    rows: &AthanorTx<'_, 'x>,
    (id, by): (StandingId, Revision),
    waits: &Waits,
) -> Read<bool> {
    if armed(rows, id)?.is_some() {
        return Ok(true);
    }
    let told = tx.last_told::<Changes>(&id.to_string())?;
    if told.is_some_and(|told| !told.is_passed) {
        return Ok(false);
    }
    due_at(rows, (id, by), waits.kind, Some(waits.due_at))?;
    Ok(true)
}

/// How `id` stands, brought up to what is so by now: what `opus.standing` is
/// still to hear of it is done here, as that would do it. What its person
/// sets then comes after it, whichever is first.
pub(crate) fn stands_now<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    id: StandingId,
) -> Result<Stands, Refusal> {
    let rows = &tx.athanor(owner);
    let now = stands(opus, tx, rows, id)?;
    let (Stands::GivenBack, Some(by)) = (now, opus.sanctum.standings().acting(tx, id)?) else {
        return Ok(now);
    };
    match tx.last_told::<Changes>(&id.to_string())? {
        Some(told) if !told.is_passed && told.revision == by => {
            wake(opus, tx, owner, id, (by, told.at.0))?;
        }
        _ => {
            let of = id.to_string();
            let of = [("standing_id", Value::Text(&of))];
            if let Some(waits) = HomeRows::one::<Waits>(rows, DUE_OF, of)? {
                arms_what_was_here(tx, rows, (id, by), &waits)?;
            }
        }
    }
    stands(opus, tx, rows, id)
}

/// Has `id` be due at `due_at` and at no other time, or at none, as is decided
/// by the revision `by` of its standing: once that acts no more, nothing is
/// due by this, though it is given back.
pub(crate) fn due_at(
    rows: &AthanorTx<'_, '_>,
    (id, by): (StandingId, Revision),
    kind: Kind,
    due_at: Option<u64>,
) -> Read<()> {
    let (named, athanor) = (id.to_string(), rows.scope().to_string());
    let armed = [
        ("standing_id", Value::Text(&named)),
        ("standing_rev", stored(by.0)),
    ];
    if ScopedTx::run(rows, SET_ARMED, armed)?.0 == 0 {
        ScopedTx::run(rows, ADD_ARMED, armed)?;
    }
    HomeRows::run(rows, DROP_DUE, [("standing_id", Value::Text(&named))])?;
    if let Some(due_at) = due_at {
        let next = [
            ("standing_id", Value::Text(&named)),
            ("athanor_id", Value::Text(&athanor)),
            ("kind", Value::Text(kind.name())),
            ("due_at", stored(due_at)),
        ];
        HomeRows::run(rows, ADD_DUE, next)?;
    }
    rows.signal(DUE_CHANGED);
    if kind == Kind::Schedule {
        schedules::moved(rows, id)?;
    }
    Ok(())
}

/// Has the feed `id` be due at once, from `from` on: at the first moment that
/// it was not fired for, as it may have been by what it was set to before, or
/// by a clock that was ahead. What it still runs from before is stopped first,
/// though nobody has heard yet that it was paused: a feed runs one at a time,
/// and would start nothing beside that.
pub(crate) fn at_once(
    rows: &AthanorTx<'_, '_>,
    (id, by): (StandingId, Revision),
    from: u64,
) -> Result<(), Refusal> {
    while stop(rows, &rows::open(rows, id)?)? {}
    let mut at = from;
    while fired(rows, id, at)? {
        at += 1;
    }
    Ok(due_at(rows, (id, by), Kind::Feed, Some(at))?)
}

/// Has whoever sends to `slug` find the webhook `id`.
pub(crate) fn reached_at(rows: &AthanorTx<'_, '_>, id: StandingId, slug: &str) -> Read<()> {
    let (named, athanor) = (id.to_string(), rows.scope().to_string());
    HomeRows::run(rows, DROP_SLUG, [("standing_id", Value::Text(&named))])?;
    let there = [
        ("slug", Value::Text(slug)),
        ("athanor_id", Value::Text(&athanor)),
        ("standing_id", Value::Text(&named)),
    ];
    HomeRows::run(rows, ADD_SLUG, there).map(drop)
}

/// Has `id` start nothing: it is due at no time and nobody finds it by its
/// address, until its standing is given back.
pub(crate) fn silence(home: &impl HomeRows, id: StandingId) -> Read<()> {
    let id = id.to_string();
    for list in [DROP_DUE, DROP_SLUG] {
        home.run(list, [("standing_id", Value::Text(&id))])?;
    }
    home.raise(SCHEDULE_CHANGED);
    Ok(())
}

/// The standing `id`, if it acts in `tx`. None for one that does not, and a
/// refusal where the home could not say.
pub(crate) fn acting<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    id: StandingId,
) -> Result<Option<StandingLive<'x>>, Refusal> {
    match opus.sanctum.standings().hold(tx, id) {
        Ok(live) => Ok(Some(live)),
        Err(why) if undecided(&why) => Err(why),
        Err(_) => Ok(None),
    }
}

/// Has the schedule or the feed `id` be at a revision of its own, now that it
/// is set otherwise: whoever looked at it before changes nothing by what they
/// saw. Says which.
pub(crate) fn defined(rows: &AthanorTx<'_, '_>, id: StandingId) -> Read<u64> {
    let (id, revision) = (id.to_string(), revisions::next(rows)?);
    for one in [SCHEDULE_DEFINED, FEED_DEFINED] {
        let at = [
            ("defined", stored(revision)),
            ("standing_id", Value::Text(&id)),
        ];
        ScopedTx::run(rows, one, at)?;
    }
    Ok(revision)
}

/// Pauses `id`, as its person does. One that does not act stays as it is,
/// for the reason it has. Whether its person waits for their account is not
/// asked: this only takes away.
pub(crate) fn pause<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    id: StandingId,
) -> Result<(), Refusal> {
    match opus.sanctum.standings().suspend(tx, owner, id) {
        Err(why) if why.class != Class::Conflict => Err(why),
        Ok(()) | Err(_) => {
            silence(&tx.home::<OpusTables>(), id)?;
            Ok(schedules::moved(&tx.athanor(owner), id)?)
        }
    }
}

/// Has `id` act, as its person says, and by which revision it does. One that a
/// restore suspended is refused: that is signed for elsewhere.
pub(crate) fn given_back<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    id: StandingId,
) -> Result<Revision, Refusal> {
    const NOT_ACTING: Refusal = Refusal::new(
        Class::Conflict,
        Reason::new("trigger_not_acting"),
        "This isn't active for you right now.",
    );
    let standings = opus.sanctum.standings();
    standings.reenable(tx, owner, id, None)?;
    standings.acting(tx, id)?.ok_or(NOT_ACTING)
}

/// Refuses one more to a person who has as much that starts by itself as
/// they may, what is paused and what is over among it.
pub(crate) fn has_room(rows: &impl ScopedRead) -> Result<(), Refusal> {
    let count: Option<Count> = rows.one(TRIGGERS, ())?;
    if count.is_some_and(|count| count.0 >= MOST) {
        return Err(TOO_MANY);
    }
    Ok(())
}

/// Puts `id` back where it is found, now that its standing was given back, by
/// the revision `by` and at the time `given_back`: due at the first time it
/// names after that, though that has passed since, and not at one that passed
/// before. Where its person has said since when it is due, or by setting it that
/// it is not, that stands. One whose standing was suspended again waits for the
/// record that gives that back, and one whose reagent is gone or switched off
/// by now is paused, as that pauses it.
pub(crate) fn wake<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    id: StandingId,
    (by, given_back): (Revision, u64),
) -> Result<(), Refusal> {
    if opus.sanctum.standings().acting(tx, id)? != Some(by) {
        return Ok(());
    }
    let rows = &tx.athanor(owner);
    // By a clock that may have been set back since.
    let after = given_back.min(rows.now().0);
    let is_decided = armed(rows, id)? == Some(by);
    let starts = |starts: &Starts| match starts {
        Starts::Reagent(reagent) => compendium::is_used(rows, &reagent.entry),
        Starts::Thread(_) => Ok(true),
    };
    if let Some(schedule) = schedules::find(rows, id)? {
        if starts(&schedule.starts)? {
            if is_decided {
                return Ok(());
            }
            let next = later(rows, id, &schedule.due, after)?;
            return Ok(due_at(rows, (id, by), Kind::Schedule, next)?);
        }
    } else if let Some(webhook) = webhooks::find(rows, id)? {
        if starts(&webhook.starts)? {
            return Ok(reached_at(rows, id, &webhook.slug)?);
        }
    } else if let Some(feed) = feeds::find(rows, id)? {
        if compendium::is_used(rows, &feed.version)? {
            if is_decided {
                return Ok(());
            }
            return at_once(rows, (id, by), after);
        }
    } else {
        return Ok(());
    }
    pause(opus, tx, owner, id)
}

/// How much of what something is given, or writes, a confirmation shows, in bytes
/// as its record holds them: what is left beside all else it says.
const GIVEN_BYTES: usize = 5_000;

/// A text that may be longer than a confirmation has room for, and what it is
/// said by there: itself, and how much of it is not.
struct Long {
    names: [&'static str; 2],
    labels: [&'static str; 2],
    text: String,
}

impl Long {
    fn writes(note: &str) -> Self {
        Self {
            names: ["writes", "writes_more"],
            labels: ["What it writes", "Rest of what it writes"],
            text: spelled(note),
        }
    }

    /// Nothing for what is given nothing.
    fn with(input: &json::Value) -> Option<Self> {
        let is_any = input.as_object().is_none_or(|input| !input.is_empty());
        is_any.then(|| Self {
            names: ["with", "with_more"],
            labels: ["Input", "Rest of the input"],
            text: spelled(&in_words(input)),
        })
    }

    fn holds_to(shape: &Shape) -> Self {
        Self {
            names: ["holds_to", "holds_to_more"],
            labels: ["Expected result", "Rest of the expected result"],
            text: spelled(&shape.said()),
        }
    }

    /// What `c` takes in a record, which is JSON.
    fn bytes_of(c: char) -> usize {
        c.len_utf8() + usize::from(matches!(c, '"' | '\\'))
    }

    fn bytes(&self) -> usize {
        self.text.chars().map(Self::bytes_of).sum()
    }

    /// It in `room` bytes, and how much is left out where that is not all.
    fn shown(&self, room: usize) -> Vec<Also> {
        let mut left = room;
        let ends = self.text.char_indices().find(|(_, c)| {
            let bytes = Self::bytes_of(*c);
            let is_over = bytes > left;
            left = left.saturating_sub(bytes);
            is_over
        });
        let ends = ends.map_or(self.text.len(), |(at, _)| at);
        let (told, rest) = self.text.split_at(ends);
        let mut shown = vec![card::text(self.names[0], self.labels[0], told)];
        if !rest.is_empty() {
            let more = counted(rest.chars().count() as u64, "more character");
            let more = format!("{more}, not shown here");
            shown.push(card::text(self.names[1], self.labels[1], &more));
        }
        shown
    }
}

/// All of `texts` in the room there is, in their order: each has its even part
/// of it at the least, and what the others leave.
fn told(texts: &[Long]) -> Vec<Also> {
    let mut room = GIVEN_BYTES;
    let mut told = Vec::new();
    for (at, text) in texts.iter().enumerate() {
        let after = &texts[at + 1..];
        let even = room / (after.len() + 1);
        let wanted: usize = after.iter().map(Long::bytes).sum();
        let its = even.max(room.saturating_sub(wanted));
        room -= its.min(text.bytes());
        told.extend(text.shown(its));
    }
    told
}

/// What `starts` does, as a confirmation shows it, and what it starts as that
/// is now: a reagent by the version in use, whose content is said beside it.
/// Refused where there is no such function to start.
fn doing(
    readers: &dyn RunReaders,
    rows: &AthanorRead<'_, '_>,
    starts: &Starts,
) -> Result<(Vec<Also>, Option<Digest>), Refusal> {
    match starts {
        Starts::Thread(note) => {
            let place = place_shown(readers, rows, note.thread);
            let mut shown = vec![card::text("writes_in", "Writes in the thread", &place)];
            shown.extend(told(&[Long::writes(&note.note)]));
            Ok((shown, None))
        }
        Starts::Reagent(it) => {
            let (version, _) = function(rows, &it.entry, &it.function)?;
            let what = format!("{} of {}", it.function, it.entry);
            let with = Long::with(it.input.value());
            running(rows, (&what, &version), &Vec::from_iter(with))
        }
    }
}

/// The same of a function that is said to be `what`, of `version`, by all that
/// is `given` of it.
fn running(
    rows: &impl ScopedRead,
    (what, version): (&str, &EntryRef),
    given: &[Long],
) -> Result<(Vec<Also>, Option<Digest>), Refusal> {
    let mut shown = vec![
        card::text("starts", "Starts", &spelled(what)),
        card::text("version", "Version in use", &version.to_string()),
    ];
    shown.extend(told(given));
    Ok((shown, Some(compendium::content(rows, version)?)))
}

/// What a confirmation of `system.reenable` shows of a schedule, a webhook or a
/// feed: when it starts something, and all of what, as far as there is room and
/// how much more there is. It holds for all of it, for the revision it was set at
/// and for the very reagent there is now. Nobody is asked
/// for one that would be paused again as soon as it was signed for (`wake`), or
/// that would start nothing. None of any other operation, and of whatever else
/// is given back.
pub(crate) fn goes_on(
    readers: &dyn RunReaders,
    rows: &AthanorRead<'_, '_>,
    operation: &OpName,
    args: &str,
) -> Result<Option<Defining>, Refusal> {
    if *operation != SystemReenable::NAME {
        return Ok(None);
    }
    let args: SystemReenableArgs = said(args)?;
    let Ok(id) = StandingId::parse(&args.item) else {
        return Ok(None);
    };
    let (when, (does, content), revision) = if let Some(it) = schedules::find(rows, id)? {
        if later(rows, id, &it.due, rows.now().0)?.is_none() {
            return Err(OVER);
        }
        let when = schedules::said(&it.when);
        (when, doing(readers, rows, &it.starts)?, Some(it.revision))
    } else if let Some(it) = webhooks::find(rows, id)? {
        let path = webhooks::path(&it.slug);
        let when = format!("Whenever something signed is sent to {path}");
        (when, doing(readers, rows, &it.starts)?, None)
    } else if let Some(it) = feeds::find(rows, id)? {
        let every = counted(it.binding.minutes, "minute");
        let when = format!("Right away, and then every {every}");
        function(rows, &it.version, &it.binding.function)?;
        let what = it.binding.starts(&it.version.unversioned());
        let mut given = Vec::from_iter(Long::with(&it.binding.args));
        given.push(Long::holds_to(&it.binding.shape));
        let does = running(rows, (&what, &it.version), &given)?;
        (when, does, Some(it.revision))
    } else {
        return Ok(None);
    };
    let mut first = vec![card::text("when", "When", &when)];
    first.extend(does);
    let content = content.map(|content| content.to_string());
    let kept = serde_json::to_vec(&(revision, content)).map_err(|_| CORRUPT)?;
    Ok(Some(Defining {
        first,
        kept: Some(Digest::of(&kept)),
        ..Defining::default()
    }))
}

/// Stops some of the runs `open` of this athanor. Whether there are more.
pub(crate) fn stop(rows: &AthanorTx<'_, '_>, open: &[RunId]) -> Result<bool, Refusal> {
    for run in open.iter().take(STOPS) {
        settle(rows, *run, &RunEnd::Stopped, Ending::HERE)?;
    }
    Ok(open.len() > STOPS)
}

/// The same with nobody's rows entered, of a person the home lets in no
/// more.
pub(crate) fn stop_all(opus: &Opus, tx: &WriteTx<'_>, athanor: AthanorId) -> Result<bool, Refusal> {
    let whose = athanor.to_string();
    let open = [("athanor_id", Value::Text(&whose))];
    let open: Vec<NamedRun> = tx.home::<OpusTables>().many(OPEN_OF, open)?;
    for NamedRun(run) in open.iter().take(STOPS) {
        settle_anywhere(&opus.sanctum, tx, *run, &RunEnd::Stopped, Ending::HERE)?;
    }
    Ok(open.len() > STOPS)
}

/// What a turn's person is asked of what starts something: of `on`, which has
/// `entry` run if it is given, and of all that is `said` of it. With any of
/// that otherwise it is asked about anew, but not where it is only `called`
/// something else.
pub(crate) fn about(
    (on, called): (String, Option<String>),
    entry: Option<EntryRef>,
    said: impl serde::Serialize,
    facts: Vec<Fact>,
) -> Read<About> {
    Ok(About {
        digest: Digest::of(written(&said)?.as_bytes()),
        what: Doing::Operation {
            on,
            called,
            entry,
            registry: None,
            elsewhere: false,
        },
        facts,
    })
}

/// The same of whether `id` is ended, which its person has given a name or a title,
/// as `called` says, and has start `starts`. What that is given is not shown.
pub(crate) fn ending(
    (id, on): (StandingId, (String, Option<String>)),
    called: (&'static str, &str),
    starts: &str,
    set: impl serde::Serialize,
) -> Read<About> {
    let mut facts = Fact::whole(called.0, called.1);
    facts.extend(Fact::whole("Starts", starts));
    about(on, None, (id, set), facts)
}

/// What a turn's person is asked before `id` starts nothing, or goes on, as it
/// is set at `revision`: once that is another, or its right was turned either
/// way since, what they said is not of it. An answer for good is for `on`, which
/// names this one and no other.
pub(crate) fn turning(
    opus: &Opus,
    tx: &WriteTx<'_>,
    (id, on): (StandingId, (String, Option<String>)),
    revision: u64,
    facts: Vec<Fact>,
) -> Result<About, Refusal> {
    let turned = opus.sanctum.standings().revision(tx, id)?;
    let turned = turned.map(|by| by.0);
    Ok(about(on, None, (id, revision, turned), facts)?)
}

/// What its person titled `title`, as a card says it beside its `id`: whatever
/// they wrote there reads as nothing but that.
pub(crate) fn titled(title: &str, id: impl std::fmt::Display) -> String {
    format!("{} ({id})", json::write(&title.into()))
}

/// What `starts` names, as a card shows it: a thread by what it is called too.
/// One that does not read is named by its id, and is no reason to refuse what
/// is asked about, which may be to end this.
pub(crate) fn named(opus: &Opus, rows: &AthanorRead<'_, '_>, starts: &Starts) -> String {
    match starts {
        Starts::Reagent(it) => format!("{} of {}", it.function, it.entry),
        Starts::Thread(note) => format!("A note in {}", place(&*opus.readers, rows, note.thread)),
    }
}

/// The same of `thread` alone: of none, Today, which is a place of its own and
/// no thread of any day.
pub(crate) fn place(
    readers: &dyn RunReaders,
    rows: &AthanorRead<'_, '_>,
    thread: Option<ThreadId>,
) -> String {
    let Some(thread) = thread else {
        return "Today".to_owned();
    };
    match readers.called(rows, thread) {
        Ok(Some(Called::Daily(called) | Called::Titled(called))) => titled(&called, thread),
        Ok(None) | Err(_) => thread.to_string(),
    }
}

/// The same as a confirmation says it, whose record holds nothing that nobody
/// would see: that is spelled out, and the id stands whole behind it.
pub(crate) fn place_shown(
    readers: &dyn RunReaders,
    rows: &AthanorRead<'_, '_>,
    thread: Option<ThreadId>,
) -> String {
    let Some(thread) = thread else {
        return "Today".to_owned();
    };
    match readers.called(rows, thread) {
        Ok(Some(Called::Daily(called) | Called::Titled(called))) => {
            let called = spelled(&json::write(&called.as_str().into()));
            let which = format!(" ({thread})");
            format!("{}{which}", cut(&called, MAX_VALUE_CHARS - which.len()))
        }
        Ok(None) | Err(_) => thread.to_string(),
    }
}

/// Whether `starts` names the thread of one day, in which nothing is said after
/// that day. One that does not read is not known to.
pub(crate) fn is_of_a_day(opus: &Opus, rows: &AthanorRead<'_, '_>, starts: &Starts) -> bool {
    let Starts::Thread(Note {
        thread: Some(thread),
        ..
    }) = starts
    else {
        return false;
    };
    let called = opus.readers.called(rows, *thread);
    matches!(called, Ok(Some(Called::Daily(_))))
}

/// Ends `id` for good: nobody finds it from this commit on, and it takes no
/// more time however much it was used. What it started is stopped, and what
/// is kept of it deleted, as its standing's end is heard of.
pub(crate) fn end<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    id: StandingId,
) -> Result<(), Refusal> {
    drops(&tx.athanor(owner), id)?;
    opus.sanctum.standings().revoke(tx, owner, id)
}

/// Deletes the trigger itself, and where it is found.
fn drops(rows: &AthanorTx<'_, '_>, id: StandingId) -> Read<()> {
    silence(rows, id)?;
    let id = id.to_string();
    for table in [
        DROP_SCHEDULE,
        DROP_OCCURRENCES,
        DROP_WEBHOOK,
        DROP_FEED,
        DROP_ARMED,
    ] {
        ScopedTx::run(rows, table, [("standing_id", Value::Text(&id))])?;
    }
    Ok(())
}

/// Deletes a trigger that was ended and some of what is kept of it. Whether
/// there may be more.
pub(crate) fn forget(rows: &AthanorTx<'_, '_>, id: StandingId) -> Result<bool, Refusal> {
    drops(rows, id)?;
    let id = id.to_string();
    let mut more = false;
    for batch in [DROP_DELIVERIES, DROP_FIRES] {
        let batch_of = [("standing_id", Value::Text(&id)), ("most", stored(FORGETS))];
        more |= ScopedTx::run(rows, batch, batch_of)?.0 == FORGETS;
    }
    Ok(more)
}

/// The most of one kind that one answer lists.
const AT_ONCE: usize = 50;

/// Those `query` finds after `after`, one more than an answer lists.
pub(crate) fn after<T: Record>(
    rows: &impl ScopedRead,
    query: &'static Query<OpusTables>,
    after: &str,
) -> Read<Vec<T>> {
    let most = stored(AT_ONCE as u64 + 1);
    rows.many(query, [("after", Value::Text(after)), ("most", most)])
}

/// What the answer to `op` lists of `all`, which is of what `after` found, and
/// whether there are more.
pub(crate) fn page<T: Serialize, O: Operation>(all: Vec<T>, op: &Admitted<O>) -> (Vec<T>, bool) {
    answer::page(all, AT_ONCE, answer::room(op.execution().is_some()))
}

/// The function `name` of the reagent, as its version's functions document
/// describes it, and that version: the one named, or the active one. Nothing
/// is set to start one of which no version is active.
pub(crate) fn function(
    rows: &impl ScopedRead,
    entry: &EntryRef,
    name: &str,
) -> Result<(EntryRef, json::Value), Refusal> {
    match compendium::start(rows, entry, name)? {
        Start::Unused => Err(UNUSED),
        Start::Unknown(_) => Err(NO_FUNCTION),
        Start::Function(version, function) => Ok((version, function)),
    }
}

/// The reagent `starts` names, and its function, which there is. None for a
/// note.
pub(crate) fn reagent<'s>(
    rows: &impl ScopedRead,
    starts: &'s Starts,
) -> Result<Option<(&'s Reagent, json::Value)>, Refusal> {
    let Starts::Reagent(reagent) = starts else {
        return Ok(None);
    };
    let (_, function) = function(rows, &reagent.entry, &reagent.function)?;
    Ok(Some((reagent, function)))
}

/// A standing that was found to act, in the transaction it starts something
/// in.
pub(crate) struct Acts<'t, 'x> {
    pub(crate) opus: &'t Opus,
    pub(crate) tx: &'t WriteTx<'x>,
    pub(crate) id: StandingId,
    pub(crate) live: &'t StandingLive<'x>,
    /// Its person's.
    pub(crate) rows: AthanorTx<'t, 'x>,
}

impl<'t, 'x> Acts<'t, 'x> {
    pub(crate) fn new(
        opus: &'t Opus,
        tx: &'t WriteTx<'x>,
        id: StandingId,
        live: &'t StandingLive<'x>,
    ) -> Self {
        let rows = tx.athanor(live.grant());
        Self {
            opus,
            tx,
            id,
            live,
            rows,
        }
    }

    /// Writes down a run of its own, which is given out once the transaction
    /// has committed. None where its reagent is gone or switched off, which
    /// pauses it.
    pub(crate) fn begins(
        &self,
        origin: Origin,
        entry: &EntryRef,
        function: &str,
        input: &json::Value,
    ) -> Result<Option<Begun>, Refusal> {
        match self.begins_in_time(origin, entry, function, input, &ScopeSet::new())? {
            Ok(begun) => Ok(Some(begun)),
            Err(why) if why.class == Class::NotFound => Ok(None),
            Err(why) => Err(why),
        }
    }

    /// The same for a time that is due. One that cannot be run however often
    /// it is tried says why, and its time is over. What the home could not do
    /// just now leaves it due.
    pub(crate) fn begins_in_time(
        &self,
        origin: Origin,
        entry: &EntryRef,
        function: &str,
        input: &json::Value,
        drew_on: &ScopeSet,
    ) -> Result<Result<Begun, Refusal>, Refusal> {
        // Read in the transaction that begins it: whoever pauses what starts
        // an entry hears of it later.
        let is_used = compendium::is_used(&self.rows, entry);
        let begun = is_used.and_then(|is_used| {
            if !is_used {
                return Err(UNUSED);
            }
            let new = NewRun {
                person: self.live.person(),
                standing: Some(self.id),
                thread: None,
                origin,
                entry,
                function,
                input,
                drew_on,
                key: None,
            };
            self.opus.begin(&self.rows, new)
        });
        match begun {
            Err(why) if undecided(&why) => Err(why),
            Err(why) if why.class == Class::NotFound => {
                pause(self.opus, self.tx, self.live.grant(), self.id)?;
                Ok(Err(why))
            }
            begun => Ok(begun),
        }
    }

    /// Its standing, by the revision that acts here.
    fn by(&self) -> (StandingId, Revision) {
        (self.id, self.live.revision())
    }

    /// Whether `at` was fired before: a clock that was set back brings a
    /// time again. It is due then at the first time after it that was not,
    /// which may have passed too.
    pub(crate) fn passes(&self, kind: Kind, due: &Due, at: u64) -> Read<bool> {
        let was = fired(&self.rows, self.id, at)?;
        if was {
            let next = later(&self.rows, self.id, due, at)?;
            due_at(&self.rows, self.by(), kind, next)?;
        }
        Ok(was)
    }

    /// Has it be due next at the first time after now that was not fired:
    /// what it missed meanwhile is the one fire that is claimed.
    pub(crate) fn moves_on(&self, kind: Kind, due: &Due) -> Read<()> {
        let next = later(&self.rows, self.id, due, self.rows.now().0)?;
        due_at(&self.rows, self.by(), kind, next)
    }

    /// Writes down that `at` was fired, as `when` has it due, for good.
    pub(crate) fn fires(&self, when: &When, due: &Due, at: u64) -> Read<()> {
        let (id, when) = (self.id.to_string(), written(when)?);
        let id = ("standing_id", Value::Text(&id));
        let before = [id, ("at", stored(at))];
        let before: Option<Fired> = ScopedRead::one(&self.rows, FIRES_BEFORE, before)?;
        let last = ("last_at", stored(at));
        match before.filter(|before| before.goes_on(due, at)) {
            Some(before) => {
                let go_on = [last, id, ("first_at", stored(before.first))];
                ScopedTx::run(&self.rows, FIRES_GO_ON, go_on)?;
            }
            None => {
                let first = [
                    id,
                    ("first_at", stored(at)),
                    last,
                    ("due", Value::Text(&when)),
                ];
                ScopedTx::run(&self.rows, ADD_FIRES, first)?;
            }
        }
        Ok(())
    }

    /// Writes down in its own row, by `started`, that it started something
    /// now, and the run it did.
    pub(crate) fn started(
        &self,
        started: &'static Change<OpusTables>,
        run: Option<RunId>,
    ) -> Read<()> {
        let (id, run) = (self.id.to_string(), run.map(|run| run.to_string()));
        let now = [
            ("last_at", stored(self.rows.now().0)),
            ("last_run", text(&run)),
            ("standing_id", Value::Text(&id)),
        ];
        ScopedTx::run(&self.rows, started, now).map(drop)
    }
}

/// Whether it was decided by the revision of its standing that is `live` when
/// `id` is due. Decided by another, that is of a right that was gone since: it
/// is taken off its list, and decided anew as the record that gave it back is
/// heard of (`wake`). By none, it stays there, and is armed first
/// (`arms_what_was_here`).
fn is_by(acts: &Acts<'_, '_>) -> Read<bool> {
    let by = armed(&acts.rows, acts.id)?;
    if by.is_some_and(|by| by != acts.live.revision()) {
        silence(&acts.rows, acts.id)?;
    }
    Ok(by == Some(acts.live.revision()))
}

/// What `waits` starts at its time, claimed in `tx`: once, whoever else looks
/// for what is due.
fn claim(opus: &Opus, tx: &WriteTx<'_>, waits: &Waits) -> Result<Option<Begun>, Refusal> {
    let home = tx.home::<OpusTables>();
    let id = waits.standing.to_string();
    let there: Option<Waits> = home.one(DUE_OF, [("standing_id", Value::Text(&id))])?;
    // Somebody else had it, it was changed, or the clock was set back, since
    // it was looked for.
    if there.as_ref() != Some(waits) || waits.due_at > tx.now().0 {
        return Ok(None);
    }
    let Some(live) = acting(opus, tx, waits.standing)? else {
        silence(&home, waits.standing)?;
        return Ok(None);
    };
    let acts = Acts::new(opus, tx, waits.standing, &live);
    if !is_by(&acts)? {
        return Ok(None);
    }
    match waits.kind {
        Kind::Schedule => schedules::fire(&acts, waits.due_at),
        Kind::Feed => feeds::fire(&acts, waits.due_at),
    }
}

/// Has each thing that is due after now be due at the first time it names
/// after now, where it was put later than that: by a clock that was ahead,
/// and is set right. Says the last one it looked at, or none past the last,
/// and whether any was left for a person who waits for their account.
fn bring_forward(
    opus: &Opus,
    tx: &WriteTx<'_>,
    after: Option<StandingId>,
) -> Result<(Option<StandingId>, bool), Refusal> {
    let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
    let after = after.map(|id| id.to_string()).unwrap_or_default();
    let ahead = [("now", stored(now)), ("standing_id", Value::Text(&after))];
    let ahead: Vec<Waits> = home.many(AHEAD, ahead)?;
    let mut left = false;
    for waits in &ahead {
        let id = waits.standing;
        // One that cannot be entered just now keeps no other waiting.
        let Ok(live) = acting(opus, tx, id) else {
            left = true;
            continue;
        };
        let Some(live) = live else {
            silence(&home, id)?;
            continue;
        };
        let acts = Acts::new(opus, tx, id, &live);
        if !is_by(&acts)? {
            continue;
        }
        let rows = acts.rows;
        let due = match waits.kind {
            Kind::Schedule => schedules::find(&rows, id)?.map(|it| it.due),
            Kind::Feed => feeds::find(&rows, id)?.map(|it| it.due),
        };
        let first = due.map(|due| later(&rows, id, &due, now)).transpose()?;
        let first = first.flatten();
        if first.is_none_or(|first| first < waits.due_at) {
            due_at(&rows, (id, live.revision()), waits.kind, first)?;
        }
    }
    Ok((ahead.last().map(|waits| waits.standing), left))
}

/// Arms what was here before it was kept by which right it is due, of those
/// after `after`: at the time it has, though that has passed. Says the last one
/// it looked at, or none past the last, and whether any was left for later: of
/// a person who waits for their account, or of whose right something is still
/// unheard.
fn carry_over(
    opus: &Opus,
    tx: &WriteTx<'_>,
    after: Option<StandingId>,
) -> Result<(Option<StandingId>, bool), Refusal> {
    let after = after.map(|id| id.to_string()).unwrap_or_default();
    let home = tx.home::<OpusTables>();
    let due: Vec<Waits> = home.many(EVERY_DUE, [("standing_id", Value::Text(&after))])?;
    let mut left = false;
    for waits in &due {
        match acting(opus, tx, waits.standing) {
            Ok(Some(live)) => {
                let by = (waits.standing, live.revision());
                left |= !arms_what_was_here(tx, &tx.athanor(live.grant()), by, waits)?;
            }
            // Whoever claims it takes it off its list.
            Ok(None) => {}
            Err(_) => left = true,
        }
    }
    Ok((due.last().map(|waits| waits.standing), left))
}

/// What stands for Today where a note names its thread: no thread has it as its
/// id.
const TODAY: &str = "today";

/// The thread a note is said in as a row, a card and a canvas name it.
pub(crate) fn noted_in(thread: Option<ThreadId>) -> String {
    thread.map_or_else(|| TODAY.to_owned(), |thread| thread.to_string())
}

/// Has `id` say `note`, by the revision `by` of its standing: owes `record` to
/// whoever says it, and keeps what is said and where for them as it is now,
/// however `id` is set until they hear. A record never says what a person
/// wrote.
pub(crate) fn says(
    rows: &AthanorTx<'_, '_>,
    (id, by): (StandingId, Revision),
    (note, drew_on): (&Note, &ScopeSet),
    record: OutboxRecord,
) -> Result<(), Refusal> {
    let (source, sources) = (record.source_id.clone(), rows::write_scopes(drew_on)?);
    let owed = rows.emit(record)?;
    let (id, thread) = (id.to_string(), noted_in(note.thread));
    let kept = [
        ("source_id", Value::Text(&source)),
        ("standing_id", Value::Text(&id)),
        ("standing_rev", stored(by.0)),
        ("owed", stored(owed.0)),
        ("thread_id", Value::Text(&thread)),
        ("note", Value::Text(&note.note)),
        ("source_scopes", Value::Text(&sources)),
    ];
    Ok(ScopedTx::run(rows, ADD_NOTE, kept).map(drop)?)
}

/// Deletes some of what was said by `standing`, or by any of theirs, before the
/// record at `before`, which says that the right was gone: nobody says it any
/// more. Whether there may be more.
pub(crate) fn unsaid(
    rows: &AthanorTx<'_, '_>,
    standing: Option<StandingId>,
    before: Seq,
) -> Read<bool> {
    let standing = standing.map(|id| id.to_string());
    let which = [
        ("before", stored(before.0)),
        ("standing_id", text(&standing)),
        ("most", stored(FORGETS)),
    ];
    Ok(ScopedTx::run(rows, DROP_NOTES_BEFORE, which)?.0 == FORGETS)
}

/// A note as it was kept, what said it, and what it was written from.
struct Noted {
    by: (StandingId, Revision),
    note: Note,
    drew_on: ScopeSet,
}

impl Record for Noted {
    fn read(row: &Row<'_>) -> Read<Self> {
        let by = number(row, "standing_rev")?.ok_or(CORRUPT)?;
        Ok(Self {
            by: (standing(row)?, Revision(by)),
            note: Note {
                thread: match row.text("thread_id")? {
                    TODAY => None,
                    thread => Some(ThreadId::parse(thread).map_err(|_| CORRUPT)?),
                },
                note: row.text("note")?.to_owned(),
            },
            drew_on: rows::read_scopes(row.text("source_scopes")?)?,
        })
    }
}

/// What the schedule, the webhook or the feed `id` is called to its person: a
/// feed by its label, and not by the name a page reads it by. None once it is
/// gone.
pub(crate) fn called(rows: &impl ScopedRead, id: StandingId) -> Read<Option<String>> {
    if let Some(schedule) = schedules::find(rows, id)? {
        return Ok(Some(schedule.title));
    }
    if let Some(webhook) = webhooks::find(rows, id)? {
        return Ok(Some(webhook.title));
    }
    Ok(feeds::find(rows, id)?.map(|feed| feed.binding.label))
}

impl Opus {
    /// What a schedule or a webhook said as it fired, and where, as it was
    /// set then, with what it was written from: for whoever consumes `record`,
    /// a `SCHEDULE_FIRED` or a `WEBHOOK_RECEIVED`, once and in the transaction
    /// that passes it. None where its right to say it was gone since, though
    /// it was given back, and where what it said is not kept, as of one an
    /// older release told: nobody knows its words, and the next is said as it
    /// is set.
    pub fn take_note(
        &self,
        tx: &WriteTx<'_>,
        rows: &AthanorTx<'_, '_>,
        record: &Delivered<'_>,
    ) -> Result<Option<(Note, ScopeSet)>, Refusal> {
        let of = [("source_id", Value::Text(record.source_id()))];
        let kept: Option<Noted> = ScopedRead::one(rows, NOTE, of)?;
        ScopedTx::run(rows, DROP_NOTE, of)?;
        let Some(Noted { by, note, drew_on }) = kept else {
            return Ok(None);
        };
        let (id, by) = by;
        let acting = self.sanctum.standings().acting(tx, id)?;
        Ok((acting == Some(by)).then_some((note, drew_on)))
    }

    /// Gives `begun` out without having whoever claimed it wait for the
    /// worker service.
    pub(crate) fn hand_out(&self, begun: Begun) {
        let opus = self.clone();
        let given = async move {
            // How it could not be given out is how it ends. Where that could
            // not be written, its time to be claimed runs out.
            drop(opus.give_out(begun).await);
        };
        let tasks = self.sanctum.tasks();
        tasks.effect("opus.hand_out", Box::pin(given));
    }

    /// Starts what `waits` does, if it is still due and nobody else had it.
    pub(crate) async fn fire(&self, waits: Waits) -> Result<(), Refusal> {
        let opus = self.clone();
        let store = self.sanctum.store();
        let begun = store.write(Lane::Normal, move |tx| claim(&opus, tx, &waits));
        if let Some(begun) = begun.await? {
            self.hand_out(begun);
        }
        Ok(())
    }

    /// Arms what was here before its right was kept, and brings forward what an
    /// earlier clock put too late. Whether that is all of it: of a person who
    /// waits for their account it is tried again.
    async fn set_right(&self) -> Result<bool, Refusal> {
        let mut is_all = true;
        for over_some in [carry_over, bring_forward] {
            let mut after = None;
            loop {
                let opus = self.clone();
                let store = self.sanctum.store();
                let next = store.write(Lane::Normal, move |tx| over_some(&opus, tx, after));
                let (last, left) = next.await?;
                (after, is_all) = (last, is_all && !left);
                if after.is_none() {
                    break;
                }
            }
        }
        Ok(is_all)
    }

    /// Starts everything that is due, and says when to look again. One that
    /// could not be started keeps no other waiting.
    async fn starts_due(&self) -> Result<u64, Refusal> {
        let store = self.sanctum.store();
        let now = store.now().0;
        let (mut last, mut left) = ((0, String::new()), false);
        loop {
            let (due_at, id) = last.clone();
            let due = store.read(move |tx| {
                let after = [
                    ("now", stored(now)),
                    ("due_at", stored(due_at)),
                    ("standing_id", Value::Text(&id)),
                ];
                tx.home::<OpusTables>().many::<Waits>(DUE, after)
            });
            let due = due.await?;
            let Some(end) = due.last() else {
                break;
            };
            last = (end.due_at, end.standing.to_string());
            for waits in due {
                left |= self.fire(waits).await.is_err();
            }
        }
        let next = store.read(move |tx| {
            let after = [("now", stored(now))];
            tx.home::<OpusTables>().one::<First>(DUE_AFTER, after)
        });
        let next = next.await?.and_then(|first| first.0);
        let again = left.then_some(now + AGAIN_MS);
        Ok(next.into_iter().chain(again).min().unwrap_or(u64::MAX))
    }

    /// Starts each schedule and each feed at its time, until `token` is
    /// cancelled. It waits for the first that is due, by the store's clock,
    /// and looks again whenever one is due at another time.
    pub(crate) fn triggers(&self) -> Work {
        let opus = self.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            let store = opus.sanctum.store().clone();
            let mut changed = store.signal(DUE_CHANGED);
            Box::pin(async move {
                // What an earlier opening put down is by a clock nobody here
                // has seen, so it is looked through first.
                let (mut seen, mut next, mut is_right) = (0, 0, false);
                loop {
                    let now = store.now().0;
                    if now + SET_BACK_MS < seen {
                        (is_right, next) = (false, now);
                    }
                    seen = now;
                    if now >= next {
                        changed.mark_unchanged();
                        if !is_right {
                            is_right = opus.set_right().await.unwrap_or_default();
                        }
                        let again = now + AGAIN_MS;
                        next = opus.starts_due().await.unwrap_or(again);
                        if !is_right {
                            next = next.min(again);
                        }
                    }
                    let wait = Duration::from_millis(next.saturating_sub(store.now().0));
                    tokio::select! {
                        () = token.cancelled() => return Exit::Done,
                        () = tokio::time::sleep(wait.min(LOOK_EVERY)) => {}
                        changed = changed.changed() => {
                            if changed.is_err() {
                                return Exit::Done;
                            }
                            next = 0;
                        }
                    }
                }
            })
        })
    }
}

#[cfg(test)]
pub(crate) mod tests;
