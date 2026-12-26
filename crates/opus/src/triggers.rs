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
//! until it is given back.

use std::time::Duration;

use arca::{
    AthanorGrant, AthanorTx, Head, Lane, Record, Row, ScopedRead, ScopedTx, Value, WriteTx,
};
use prima::json;
use prima::task::{Exit, Work};
use prima::{Class, EntryRef, Reason, Refusal, RunId, StandingId};
use sanctum::{CallKey, StandingLive};

use crate::ops::schedule::{Note, Reagent, Starts};
use crate::rows::{self, HomeRows};
use crate::runs::{Begun, Ending, NewRun, Origin, RunEnd, settle, undecided};
use crate::tables::{
    ADD_DUE, ADD_FIRE, ADD_SLUG, AHEAD, DROP_DUE, DROP_FEED, DROP_SCHEDULE, DROP_SLUG,
    DROP_WEBHOOK, DUE, DUE_AFTER, DUE_OF, FIRED, FORGET_DELIVERIES, FORGET_FIRES, OpusTables,
};
use crate::{Opus, feeds, schedules, webhooks};

/// Rises when something is due at another time than it was.
pub(crate) const DUE_CHANGED: Head = Head::new("opus.due.changed");

/// The most time that passes before the clock is looked at again: it may
/// have been set, or the machine may have slept.
const LOOK_EVERY: Duration = Duration::from_secs(1);
/// How far back the clock goes before that is one that was set back.
const SET_BACK_MS: u64 = 1_000;
/// How soon what could not be started is tried again.
const AGAIN_MS: u64 = 30_000;
/// How long it is known that a time was fired. A clock that is set back
/// farther than this may bring it again.
const FIRES_KEPT_MS: u64 = 7 * 24 * 60 * 60 * 1_000;

pub(crate) const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("trigger_not_found"),
    "There is nothing like that here that starts by itself.",
);
const NO_FUNCTION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("function_unknown"),
    "This reagent has no function of that name to call.",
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

impl Record for Last {
    fn read(row: &Row<'_>) -> Read<Self> {
        let run = match row.get("run_id")? {
            Value::Null => None,
            Value::Text(run) => Some(RunId::parse(run).map_err(|_| CORRUPT)?),
            _ => return Err(CORRUPT),
        };
        let at = number(row, "at")?.ok_or(CORRUPT)?;
        Ok(Self { at, run })
    }
}

/// Has `id` be due at `due_at` and at no other time.
pub(crate) fn due_at(
    rows: &AthanorTx<'_, '_>,
    id: StandingId,
    kind: Kind,
    due_at: Option<u64>,
) -> Read<()> {
    let (named, athanor) = (id.to_string(), rows.scope().to_string());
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
    Ok(())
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

/// Pauses `id`, as its person does. One that does not act stays as it is,
/// for the reason it has.
pub(crate) fn pause<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    id: StandingId,
) -> Result<(), Refusal> {
    if acting(opus, tx, id)?.is_some() {
        opus.sanctum.standings().suspend(tx, owner, id)?;
    }
    Ok(silence(&tx.home::<OpusTables>(), id)?)
}

/// Has `id` act, as its person gives it back. One that a restore suspended
/// is refused: that is signed for elsewhere.
pub(crate) fn resume<'x>(
    opus: &Opus,
    tx: &WriteTx<'x>,
    owner: &AthanorGrant<'x>,
    id: StandingId,
) -> Result<(), Refusal> {
    if acting(opus, tx, id)?.is_none() {
        opus.sanctum.standings().reenable(tx, owner, id, None)?;
    }
    Ok(())
}

/// Puts `id` back where it is found, now that its standing acts again: due
/// at the next time it names, and not at one that passed meanwhile.
pub(crate) fn wake(rows: &AthanorTx<'_, '_>, id: StandingId) -> Result<(), Refusal> {
    if let Some(schedule) = schedules::find(rows, id)? {
        due_at(rows, id, Kind::Schedule, schedule.after(rows.now().0))?;
    } else if let Some(webhook) = webhooks::find(rows, id)? {
        reached_at(rows, id, &webhook.slug)?;
    } else if feeds::find(rows, id)?.is_some() {
        due_at(rows, id, Kind::Feed, Some(rows.now().0))?;
    }
    Ok(())
}

/// Stops the runs of this athanor that are open: those `standing` started,
/// or every one.
pub(crate) fn stop(rows: &AthanorTx<'_, '_>, standing: Option<StandingId>) -> Result<(), Refusal> {
    for run in rows::open(rows, standing)? {
        settle(rows, run, &RunEnd::Stopped, Ending::HERE)?;
    }
    Ok(())
}

/// Deletes a trigger and all that is kept of it. False when it is none of
/// this athanor's.
pub(crate) fn forget(rows: &AthanorTx<'_, '_>, id: StandingId) -> Result<bool, Refusal> {
    silence(rows, id)?;
    let named = id.to_string();
    let named = || ("standing_id", Value::Text(&named));
    let mut any = false;
    for table in [DROP_SCHEDULE, DROP_WEBHOOK, DROP_FEED] {
        any |= ScopedTx::run(rows, table, [named()])?.0 > 0;
    }
    for table in [FORGET_FIRES, FORGET_DELIVERIES] {
        ScopedTx::run(rows, table, [named(), ("before", stored(u64::MAX))])?;
    }
    Ok(any)
}

/// The function `name` of the reagent, as its version's functions document
/// describes it, and that version: the one named, or the active one.
pub(crate) fn function(
    opus: &Opus,
    rows: &impl ScopedRead,
    entry: &EntryRef,
    name: &str,
) -> Result<(EntryRef, json::Value), Refusal> {
    let held = opus.compendium.entries().inspect(rows, entry)?;
    let functions = held.functions.ok_or(NO_FUNCTION)?;
    let mut functions = functions.as_list().unwrap_or_default().iter();
    let found = functions.find(|function| {
        let of = |member| function.get(member);
        of("name").and_then(json::Value::as_text) == Some(name)
            // One that takes or answers what is no JSON is called by nobody
            // here.
            && of("json").and_then(json::Value::as_bool) == Some(true)
    });
    Ok((held.entry, found.ok_or(NO_FUNCTION)?.clone()))
}

/// The reagent `starts` names, and its function, which there is. None for a
/// note.
pub(crate) fn reagent<'s>(
    opus: &Opus,
    rows: &impl ScopedRead,
    starts: &'s Starts,
) -> Result<Option<(&'s Reagent, json::Value)>, Refusal> {
    let Starts::Reagent(reagent) = starts else {
        return Ok(None);
    };
    let (_, function) = function(opus, rows, &reagent.entry, &reagent.function)?;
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
    /// has committed. None for what cannot be run, however often it is
    /// tried: an entry that is gone pauses what starts it. What the home
    /// could not do just now is a refusal, and leaves the claim undone.
    pub(crate) fn begins(
        &self,
        origin: Origin,
        entry: &EntryRef,
        function: &str,
        input: &json::Value,
    ) -> Result<Option<Begun>, Refusal> {
        let begun = self.opus.begin(
            &self.rows,
            NewRun {
                person: self.live.person(),
                standing: Some(self.id),
                origin,
                entry,
                function,
                input,
                key: None,
            },
        );
        match begun {
            Ok(begun) => Ok(Some(begun)),
            Err(why) if undecided(&why) => Err(why),
            Err(why) if why.class == Class::NotFound => {
                pause(self.opus, self.tx, self.live.grant(), self.id)?;
                Ok(None)
            }
            Err(_) => Ok(None),
        }
    }

    /// Whether `due_at` was fired already, or passed over by a fire that
    /// stands for it: a clock that was set back brings a time again.
    pub(crate) fn fired(&self, due_at: u64) -> Read<bool> {
        let id = self.id.to_string();
        let at = [
            ("standing_id", Value::Text(&id)),
            ("due_at", stored(due_at)),
        ];
        let fired: Option<Count> = ScopedRead::one(&self.rows, FIRED, at)?;
        Ok(fired.is_some_and(|fired| fired.0 > 0))
    }

    /// Writes down that `due_at` was fired, and forgets those of long ago.
    pub(crate) fn fires(&self, due_at: u64, run: Option<RunId>) -> Read<()> {
        let (id, run, now) = (
            self.id.to_string(),
            run.map(|run| run.to_string()),
            self.rows.now().0,
        );
        let before = now.saturating_sub(FIRES_KEPT_MS);
        let old = [
            ("standing_id", Value::Text(&id)),
            ("before", stored(before)),
        ];
        ScopedTx::run(&self.rows, FORGET_FIRES, old)?;
        let fired = [
            ("standing_id", Value::Text(&id)),
            ("due_at", stored(due_at)),
            ("fired_at", stored(now)),
            ("run_id", text(&run)),
        ];
        ScopedTx::run(&self.rows, ADD_FIRE, fired).map(drop)
    }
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
    match waits.kind {
        Kind::Schedule => schedules::fire(&acts, waits.due_at),
        Kind::Feed => feeds::fire(&acts, waits.due_at),
    }
}

/// Has each thing that is due after now be due at the first time it names
/// after now, where it was put later than that: by a clock that was ahead,
/// and is set right. Says the last one it looked at, or none past the last.
fn bring_forward(
    opus: &Opus,
    tx: &WriteTx<'_>,
    after: Option<StandingId>,
) -> Result<Option<StandingId>, Refusal> {
    let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
    let after = after.map(|id| id.to_string()).unwrap_or_default();
    let ahead = [("now", stored(now)), ("standing_id", Value::Text(&after))];
    let ahead: Vec<Waits> = home.many(AHEAD, ahead)?;
    for waits in &ahead {
        let id = waits.standing;
        let Some(live) = acting(opus, tx, id)? else {
            silence(&home, id)?;
            continue;
        };
        let rows = tx.athanor(live.grant());
        let first = match waits.kind {
            Kind::Schedule => schedules::find(&rows, id)?.and_then(|it| it.after(now)),
            Kind::Feed => feeds::find(&rows, id)?.and_then(|it| it.after(now)),
        };
        if first.is_none_or(|first| first < waits.due_at) {
            due_at(&rows, id, waits.kind, first)?;
        }
    }
    Ok(ahead.last().map(|waits| waits.standing))
}

/// What a note says to whom, for whoever consumes the record of its fire or
/// of its delivery: a record never says what a person wrote. None once the
/// trigger is gone.
pub(crate) fn note(rows: &impl ScopedRead, id: StandingId) -> Result<Option<Note>, Refusal> {
    let starts = match schedules::find(rows, id)? {
        Some(schedule) => Some(schedule.starts),
        None => webhooks::find(rows, id)?.map(|webhook| webhook.starts),
    };
    Ok(match starts {
        Some(Starts::Thread(note)) => Some(note),
        Some(Starts::Reagent(_)) | None => None,
    })
}

impl Opus {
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

    /// Brings forward what an earlier clock put too late.
    async fn set_right(&self) -> Result<(), Refusal> {
        let mut after = None;
        loop {
            let opus = self.clone();
            let next = self
                .sanctum
                .store()
                .write(Lane::Normal, move |tx| bring_forward(&opus, tx, after));
            after = next.await?;
            if after.is_none() {
                return Ok(());
            }
        }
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
                            is_right = opus.set_right().await.is_ok();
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
