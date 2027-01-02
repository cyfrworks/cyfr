// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Feeds: what a reagent's function last returned, kept fresh under a name.
//!
//! A feed runs one at a time. What a run of it returned is kept if it holds
//! to the shape the feed was set with, in the transaction that ends the run;
//! the result before it stays otherwise.

use std::sync::Arc;

use arca::{AthanorTx, Head, Lane, ReadTx, Record, Row, ScopedRead, ScopedTx, Value, WriteTx};
use prima::json::{self, Document};
use prima::task::BoxFuture;
use prima::words::{counted, in_words, quoted};
use prima::{Class, EntryRef, Operation, Reason, Refusal, RunId, ScopeSet, Seq, StandingId};
use sanctum::asking::{About, Leave};
use sanctum::authority::StandingKind;
use sanctum::cards::Fact;
use sanctum::{Admitted, Event, Grant, Source};

use crate::core::feed::{Binding, NAMES};
use crate::core::fire::Due;
use crate::core::shape::{Why, Wrong};
use crate::files::has_read;
use crate::ops::feed::{self, CameTo, FeedState};
use crate::ops::schedule::{self, When};
use crate::ops::{
    FeedDelete, FeedDeleteAnswer, FeedInspect, FeedInspectAnswer, FeedList, FeedListAnswer,
    FeedPause, FeedPauseAnswer, FeedResume, FeedResumeAnswer, FeedSet, FeedSetAnswer, FeedValues,
};
use crate::runs::{Begun, Origin, RunEnd, RunState};
use crate::tables::{
    ADD_FEED, ADD_RESULT, FEED, FEED_NAMED, FEED_STARTED, FEED_TURNED, FEEDS, FORGET_RESULTS,
    KEEP_RESULT, LAST_RESULT, RESULTS, SET_FEED,
};
use crate::triggers::{self, Acts, Count, Kind, Last, Stands, stored};
use crate::watch::{Look, watch};
use crate::{Opus, rows};

/// Rises when a feed keeps a result.
const FEED_RESULTS: Head = Head::new("opus.feed.results");

const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("feed_not_found"),
    "You have no feed of that name.",
);

const CHANGED_SINCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("feed_changed"),
    "The feed was changed, paused or resumed in the meantime. Look at it again.",
);
const UNSEEN: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("feed_unseen"),
    "A change has to say which revision of the feed it is based on, and whether it was paused.",
);
const TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("feed_exists"),
    "You already have a feed with that name. Change that one, or choose another name.",
);

/// The most results one look finds.
const AT_ONCE: u64 = 16;
/// The longest shape `feed.set` takes and `feed.inspect` answers.
const SHAPE_BYTES: usize = 16_384;
/// The most characters of where a binding is wrong that are said.
const PLACE_CHARS: usize = 200;

/// A feed as its athanor's rows have it.
pub(crate) struct Feed {
    pub(crate) id: StandingId,
    pub(crate) binding: Binding,
    /// Its reagent at the version it runs.
    pub(crate) version: EntryRef,
    /// The revision its person set it at.
    pub(crate) revision: u64,
    /// When its row has it run next: nothing of one that is paused.
    pub(crate) next: Option<u64>,
    /// The five fields of its interval, and when they have it run.
    when: When,
    pub(crate) due: Due,
    /// The last time it ran as it is set now, and its run.
    last: Option<Last>,
    /// Whether a run began that time, though it is kept no more.
    has_begun: bool,
    /// What it keeps is of its last run.
    is_kept: bool,
    /// When it last kept a result, as it is set now.
    kept_at: Option<u64>,
    /// What it was written from: every scope that a turn which set it had
    /// read. What it keeps of a run, that run says for itself.
    drew_on: ScopeSet,
}

fn binding(row: &Row<'_>) -> Result<Binding, arca::StoreError> {
    let read = json::read(row.text("binding")?.as_bytes()).map_err(|_| triggers::CORRUPT)?;
    Binding::read(&read).map_err(|_| triggers::CORRUPT)
}

impl Record for Feed {
    fn read(row: &Row<'_>) -> Result<Self, arca::StoreError> {
        let binding = binding(row)?;
        let when = When::Cron(schedule::Cron {
            expression: binding.expression(),
            zone: 0,
        });
        Ok(Self {
            id: triggers::standing(row)?,
            due: triggers::due(&when).ok_or(triggers::CORRUPT)?,
            when,
            last: triggers::last(row)?,
            has_begun: triggers::number(row, "has_begun")? == Some(1),
            is_kept: triggers::number(row, "is_kept")? == Some(1),
            kept_at: triggers::number(row, "result_at")?,
            binding,
            version: EntryRef::parse(row.text("version")?).map_err(|_| triggers::CORRUPT)?,
            revision: triggers::number(row, "defined")?.ok_or(triggers::CORRUPT)?,
            next: triggers::number(row, "due_at")?,
            drew_on: rows::read_scopes(row.text("source_scopes")?)?,
        })
    }
}

impl Feed {
    fn state(stands: Stands) -> FeedState {
        match stands {
            Stands::Paused => FeedState::Paused,
            Stands::GivenBack | Stands::Decided => FeedState::Active,
        }
    }

    /// The last time it ran and what came of that, with what the run had read:
    /// whoever is told of it has read that.
    pub(crate) fn ran(
        &self,
        rows: &impl ScopedRead,
    ) -> Result<Option<(feed::Last, ScopeSet)>, arca::StoreError> {
        let Some(Last { at, run }) = self.last else {
            return Ok(None);
        };
        let ran = run.map(|run| rows::view(rows, run)).transpose()?.flatten();
        let read = ran.as_ref().map(|ran| ran.read_scopes.clone());
        let came_to = match ran.map(|ran| ran.state) {
            // One that asks its person ends with that: nobody watches it.
            Some(RunState::Admitted | RunState::Running | RunState::Parked(_)) => CameTo::Running,
            // A run is kept only for so long, and what it returned for longer.
            Some(RunState::Ended(RunEnd::Completed(_))) | None if self.is_kept => CameTo::Kept,
            Some(RunState::Ended(RunEnd::Completed(_))) => CameTo::Unfit,
            Some(RunState::Ended(RunEnd::Failed(_))) => CameTo::Failed,
            Some(RunState::Ended(RunEnd::Stopped)) => CameTo::Stopped,
            Some(RunState::Ended(RunEnd::Lapsed)) => CameTo::Lapsed,
            Some(RunState::Ended(RunEnd::Uncertain)) => CameTo::Uncertain,
            None if self.has_begun => CameTo::Gone,
            None => CameTo::Unstarted,
        };
        let last = feed::Last { at, run, came_to };
        Ok(Some((last, read.unwrap_or_default())))
    }

    /// What a turn's person is asked before it is ended.
    fn ending(&self) -> Result<About, arca::StoreError> {
        let of = (self.id, (self.binding.name.clone(), None));
        let starts = self.binding.starts(&self.version);
        triggers::ending(of, ("Title", &self.binding.label), &starts, self.so())
    }

    /// This feed and no other: one that is made anew has the name, and is
    /// another.
    fn itself(&self) -> (StandingId, (String, Option<String>)) {
        let on = format!("{}, {}", self.binding.name, self.id);
        (self.id, (on, None))
    }

    /// The same before it is paused in `tx`.
    pub(crate) fn pausing(&self, opus: &Opus, tx: &WriteTx<'_>) -> Result<About, Refusal> {
        let mut facts = Fact::whole("Title", &self.binding.label);
        facts.push(Fact::written("Starts", self.binding.starts(&self.version)));
        triggers::turning(opus, tx, self.itself(), self.revision, facts)
    }

    /// The same before it goes on: all that it then does.
    pub(crate) fn resuming(&self, opus: &Opus, tx: &WriteTx<'_>) -> Result<About, Refusal> {
        let facts = does((&self.binding, &self.version), "Right away");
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
        let (sources, id) = (rows::write_scopes(&drew_on)?, self.id.to_string());
        let now = [
            ("source_scopes", Value::Text(&sources)),
            ("standing_id", Value::Text(&id)),
        ];
        ScopedTx::run(rows, FEED_TURNED, now)?;
        Ok(())
    }

    /// All that its person set of it.
    fn so(&self) -> (String, String) {
        (json::write(&self.binding.write()), self.version.to_string())
    }
}

/// All that a feed does which is `binding` at `version` of its reagent, and
/// when it first `runs`, as a card shows it.
fn does((binding, version): (&Binding, &EntryRef), runs: &str) -> Vec<Fact> {
    let (args, result) = (in_words(&binding.args), binding.shape.said());
    let mut facts = Fact::whole("Title", &binding.label);
    facts.push(Fact::written("Starts", binding.starts(version)));
    facts.push(Fact::said("Every", counted(binding.minutes, "minute")));
    facts.extend(Fact::whole("Input", &args));
    facts.extend(Fact::whole("Expected result", &result));
    facts.push(Fact::said("First run", runs));
    facts
}

/// What a turn's person is asked before `binding` is what is kept fresh by
/// its name, at `version` of its reagent, in the place of what was `before`.
/// An answer for good is for the name and the reagent.
fn setting(
    (binding, version): (&Binding, &EntryRef),
    before: Option<(&Feed, Stands)>,
) -> Result<About, arca::StoreError> {
    let is_paused = before.is_some_and(|(_, stands)| stands == Stands::Paused);
    let was = before.map(|(it, _)| (it.id, it.so(), is_paused));
    let mut facts = Vec::new();
    if let Some((before, _)) = before {
        facts.extend(Fact::whole("Replaces", &before.binding.label));
        let starts = before.binding.starts(&before.version);
        facts.push(Fact::written("Until now: starts", starts));
        facts.push(Fact::said("Last result", "Cleared"));
    }
    let runs = match is_paused {
        true => "When you resume it: it stays paused",
        false => "Right away",
    };
    facts.extend(does((binding, version), runs));
    let on = format!("{}, from {}", binding.name, binding.reference);
    let so = (json::write(&binding.write()), version.to_string());
    let of = Some(binding.reference.clone());
    triggers::about((on, None), of, (was, so), facts)
}

/// The last result of a feed, as its stream says it.
struct Kept(Event<feed::Value>);

impl Record for Kept {
    fn read(row: &Row<'_>) -> Result<Self, arca::StoreError> {
        let number = |name| triggers::number(row, name)?.ok_or(triggers::CORRUPT);
        let (binding, revision) = (binding(row)?, number("revision")?);
        let result = Document::parse(row.text("result")?).map_err(|_| triggers::CORRUPT)?;
        Ok(Self(Event {
            seq: Seq(revision),
            data: feed::Value {
                at: number("result_at")?,
                feed: triggers::standing(row)?,
                label: binding.label,
                name: binding.name,
                result,
                revision,
            },
        }))
    }
}

pub(crate) fn find(
    rows: &impl ScopedRead,
    id: StandingId,
) -> Result<Option<Feed>, arca::StoreError> {
    let id = id.to_string();
    rows.one(FEED, [("standing_id", Value::Text(&id))])
}

/// The feed a page reads by `name`.
pub(crate) fn named(rows: &impl ScopedRead, name: &str) -> Result<Option<Feed>, arca::StoreError> {
    rows.one(FEED_NAMED, [("name", Value::Text(name))])
}

/// Runs the feed of `acts` for `due_at`, unless a run of it still goes on:
/// what that returns is as fresh as there is.
pub(crate) fn fire(acts: &Acts<'_, '_>, due_at: u64) -> Result<Option<Begun>, Refusal> {
    let (rows, id) = (&acts.rows, acts.id);
    let Some(feed) = find(rows, id)? else {
        triggers::silence(rows, id)?;
        return Ok(None);
    };
    if acts.passes(Kind::Feed, &feed.due, due_at)? {
        return Ok(None);
    }
    acts.moves_on(Kind::Feed, &feed.due)?;
    if !rows::open(rows, id)?.is_empty() {
        return Ok(None);
    }
    let (function, args) = (&feed.binding.function, &feed.binding.args);
    let begun = acts
        .begins_in_time(Origin::Feed, &feed.version, function, args, &feed.drew_on)?
        .ok();
    acts.fires(&feed.when, &feed.due, due_at)?;
    acts.started(FEED_STARTED, begun.as_ref().map(|begun| begun.id))?;
    Ok(begun)
}

/// What a page is sent of `result`, if it is one it can be sent.
fn document(result: &json::Value) -> Option<String> {
    let text = format!(r#"{{"value":{}}}"#, json::write(result));
    Document::parse(&text).ok().map(|_| text)
}

/// Keeps `result`, which `run` returned, as the last of the feed `id`, at a
/// place of its own among all its athanor's feeds have kept.
fn keep(
    rows: &AthanorTx<'_, '_>,
    (id, run): (StandingId, RunId),
    result: &str,
) -> Result<(), Refusal> {
    let last: Option<Count> = ScopedRead::one(rows, LAST_RESULT, ())?;
    let revision = ("revision", stored(last.map_or(0, |last| last.0) + 1));
    ScopedTx::run(rows, ADD_RESULT, [revision])?;
    ScopedTx::run(rows, FORGET_RESULTS, [revision])?;
    let (id, run) = (id.to_string(), run.to_string());
    let kept = [
        ("result", Value::Text(result)),
        revision,
        ("result_at", stored(rows.now().0)),
        ("result_run", Value::Text(&run)),
        ("standing_id", Value::Text(&id)),
    ];
    ScopedTx::run(rows, KEEP_RESULT, kept)?;
    rows.signal(FEED_RESULTS);
    Ok(())
}

/// Keeps what `run` returned as it ends so, where it is one that a feed
/// started and that returned what the feed is set for. Whoever sets a feed
/// otherwise stops the run it has, so one that ends was started as it is set.
pub(crate) fn ended(rows: &AthanorTx<'_, '_>, run: RunId, end: &RunEnd) -> Result<(), Refusal> {
    let RunEnd::Completed(result) = end else {
        return Ok(());
    };
    let ran = rows::run(rows, run)?;
    let ran = ran.filter(|ran| ran.origin == Origin::Feed && ran.root == run);
    let Some(id) = ran.and_then(|ran| ran.standing) else {
        return Ok(());
    };
    let takes = |feed: Feed| feed.binding.takes(result).is_ok();
    let feed = find(rows, id)?;
    match document(result).filter(|_| feed.is_some_and(takes)) {
        Some(result) => keep(rows, (id, run), &result),
        None => Ok(()),
    }
}

/// What the arguments of `op` bind, or where they do not and why, by the names
/// the caller gave them under.
fn bound(op: &Admitted<FeedSet>) -> Result<Binding, Refusal> {
    let args = op.args();
    let binding = json::object([
        ("name", args.name.as_str().into()),
        ("label", args.label.as_str().into()),
        (
            "reference",
            args.entry.unversioned().to_string().as_str().into(),
        ),
        ("function", args.function.as_str().into()),
        ("args", args.input.value().clone()),
        ("interval_minutes", args.every_minutes.into()),
        ("result_shape", args.shape.value().clone()),
        ("actions", json::Value::List(Vec::new())),
    ]);
    let bound = Binding::read(&binding).and_then(|bound| {
        // Kept with all that it left out: whoever reads it back sets it again.
        if json::write(&bound.shape.write()).len() > SHAPE_BYTES {
            return Err(Wrong::here(Why::Size).within("result_shape"));
        }
        Ok(bound)
    });
    // A turn wrote the names themselves, and a person filled in a form.
    let labels: &[(&str, &str)] = match op.execution() {
        Some(_) => &[],
        None => FeedSet::DECL.labels,
    };
    bound.map_err(|wrong| unbound(&wrong, labels))
}

/// Why nothing was set: what is `wrong`, and what may be there instead. An
/// argument is called by its label among `labels`, or else by its name.
fn unbound(wrong: &Wrong, labels: &[(&str, &str)]) -> Refusal {
    const NOT_SET: Refusal = Refusal::new(
        Class::InvalidArgument,
        Reason::new("feed_invalid"),
        "The feed wasn't set up.",
    );
    let at = wrong.at.strip_prefix('/').unwrap_or(&wrong.at);
    let (first, rest) = at.split_once('/').unwrap_or((at, ""));
    let argument = match first {
        "reference" => "entry",
        "args" => "input",
        "interval_minutes" => "every_minutes",
        "result_shape" => "shape",
        other => other,
    };
    let label = labels.iter().find(|(name, _)| *name == argument);
    let called = quoted(label.map_or(argument, |(_, label)| label));
    let shown = rest.chars().filter(|c| !c.is_control());
    let inside: String = shown.take(PLACE_CHARS).collect();
    let says = match (argument, wrong.why) {
        ("name", Why::Name) => format!("{called} can have {NAMES}"),
        (_, why) if inside.is_empty() => format!("{called}: {}.", why.said().1),
        (_, why) => format!("{called}, at {inside}: {}.", why.said().1),
    };
    Refusal {
        message: format!("The feed wasn't set up. {says}").into(),
        ..NOT_SET
    }
}

pub struct Feeds<'o> {
    pub(crate) opus: &'o Opus,
}

impl Feeds<'_> {
    /// Sets the feed of a name. One that is set so already stays as it is,
    /// and one that is set otherwise is another feed under the same
    /// standing: what it was at stops, what it last returned is kept no more,
    /// and it runs at once, or stays paused where it is. One there is, is
    /// changed from what its person saw, its revision and whether it was
    /// paused. The person of a turn is asked first, wherever something would
    /// change.
    pub(crate) async fn set(&self, op: Admitted<FeedSet>) -> Result<FeedSetAnswer, Refusal> {
        let binding = bound(&op)?;
        let opus = self.opus.clone();
        let set = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let (grant, args) = (op.enter(tx)?, op.args());
            let rows = tx.athanor(&grant);
            // Whether it has that function, or runs at all, says of the entry.
            has_read(&op, &opus.compendium.entries().drew_on(&rows, &args.entry)?);
            let function = triggers::function(&rows, &args.entry, &args.function);
            let (version, _) = function?;
            let name = binding.name.clone();
            let before = named(&rows, &name)?.map(|it| {
                let stands = triggers::stands_now(&opus, tx, &grant, it.id)?;
                Ok::<_, Refusal>((find(&rows, it.id)?.ok_or(NOT_FOUND)?, stands))
            });
            let before = before.transpose()?;
            if let Some((before, _)) = &before {
                has_read(&op, &before.drew_on);
            }
            let same = |it: &Feed| it.binding == binding && it.version == version;
            let (text, entry) = (json::write(&binding.write()), binding.reference.to_string());
            let at_version = version.to_string();
            if let Some((before, _)) = before.as_ref().filter(|(it, _)| same(it)) {
                return Ok(FeedSetAnswer::Set {
                    feed: before.id,
                    name,
                    revision: before.revision,
                });
            }
            if args.seen.is_some() != args.seen_paused.is_some() {
                return Err(UNSEEN);
            }
            match (&before, args.seen.zip(args.seen_paused)) {
                (Some((it, stands)), Some(seen))
                    if (it.revision, *stands == Stands::Paused) == seen => {}
                (Some(_), Some(_)) => return Err(CHANGED_SINCE),
                (Some(_), None) => return Err(TAKEN),
                (None, Some(_)) => return Err(NOT_FOUND),
                (None, None) => triggers::has_room(&rows)?,
            }
            let about = setting(
                (&binding, &version),
                before.as_ref().map(|(it, stands)| (it, *stands)),
            )?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(FeedSetAnswer::Asked { card });
            }
            let said = [
                ("binding", Value::Text(&text)),
                ("entry", Value::Text(&entry)),
                ("version", Value::Text(&at_version)),
            ];
            // Whatever was said of it before, whoever sets it goes on from
            // that. A turn may have read on since it was admitted.
            let mut drew_on = op.read_scopes(tx)?;
            if let Some((before, _)) = &before {
                drew_on.absorb(&before.drew_on);
            }
            let sources = rows::write_scopes(&drew_on)?;
            let sources = ("source_scopes", Value::Text(&sources));
            let id = match before {
                Some((before, _)) => {
                    while triggers::stop(&rows, &rows::open(&rows, before.id)?)? {}
                    let named = before.id.to_string();
                    let named = ("standing_id", Value::Text(&named));
                    let [binding, entry, version] = said;
                    ScopedTx::run(&rows, SET_FEED, [binding, entry, version, sources, named])?;
                    before.id
                }
                None => {
                    let standings = opus.sanctum.standings();
                    let id = standings.mint(tx, &grant, StandingKind::Feed)?;
                    let named = id.to_string();
                    let [binding, entry, version] = said;
                    let first = [
                        ("standing_id", Value::Text(&named)),
                        ("name", Value::Text(&name)),
                        binding,
                        entry,
                        version,
                        sources,
                        ("result", Value::Null),
                        ("revision", Value::Null),
                        ("result_at", Value::Null),
                        ("last_at", Value::Null),
                        ("last_run", Value::Null),
                    ];
                    ScopedTx::run(&rows, ADD_FEED, first)?;
                    id
                }
            };
            if let Some(by) = opus.sanctum.standings().acting(tx, id)? {
                triggers::at_once(&rows, (id, by), rows.now().0)?;
            }
            Ok(FeedSetAnswer::Set {
                feed: id,
                name,
                revision: triggers::defined(&rows, id)?,
            })
        });
        set.await
    }

    /// Has a feed run no more until it is resumed: nothing more is asked of it
    /// than that it is as its person saw it, and what it last returned stays.
    /// The person of a turn is asked first.
    pub(crate) async fn pause(&self, op: Admitted<FeedPause>) -> Result<FeedPauseAnswer, Refusal> {
        let opus = self.opus.clone();
        let paused = self.opus.sanctum.store().write(op.lane(), move |tx| {
            let (grant, name) = (op.enter(tx)?, op.args().name.clone());
            let rows = tx.athanor(&grant);
            let it = named(&rows, &name)?.ok_or(NOT_FOUND)?;
            has_read(&op, &it.drew_on);
            if it.revision != op.args().seen {
                return Err(CHANGED_SINCE);
            }
            if triggers::stands(&opus, tx, &rows, it.id)? == Stands::Paused {
                return Ok(FeedPauseAnswer::Paused { name });
            }
            let about = it.pausing(&opus, tx)?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(FeedPauseAnswer::Asked { card });
            }
            it.turned(&rows, op.read_scopes(tx)?)?;
            triggers::pause(&opus, tx, &grant, it.id)?;
            Ok(FeedPauseAnswer::Paused { name })
        });
        paused.await
    }

    /// Has one that is paused go on: it runs at once, and then at its times.
    /// The person of a turn is asked first.
    pub(crate) async fn resume(
        &self,
        op: Admitted<FeedResume>,
    ) -> Result<FeedResumeAnswer, Refusal> {
        let opus = self.opus.clone();
        let resumed = self.opus.sanctum.store().write(op.lane(), move |tx| {
            let (grant, name) = (op.enter(tx)?, op.args().name.clone());
            let rows = tx.athanor(&grant);
            let it = named(&rows, &name)?.ok_or(NOT_FOUND)?;
            has_read(&op, &it.drew_on);
            if it.revision != op.args().seen {
                return Err(CHANGED_SINCE);
            }
            if triggers::stands_now(&opus, tx, &grant, it.id)? != Stands::Paused {
                return Ok(FeedResumeAnswer::Resumed { name });
            }
            // Whether that runs at all still says of the entry.
            has_read(&op, &opus.compendium.entries().drew_on(&rows, &it.version)?);
            triggers::function(&rows, &it.version, &it.binding.function)?;
            let about = it.resuming(&opus, tx)?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(FeedResumeAnswer::Asked { card });
            }
            it.turned(&rows, op.read_scopes(tx)?)?;
            let by = triggers::given_back(&opus, tx, &grant, it.id)?;
            triggers::at_once(&rows, (it.id, by), rows.now().0)?;
            Ok(FeedResumeAnswer::Resumed { name })
        });
        resumed.await
    }

    pub(crate) async fn list(&self, op: Admitted<FeedList>) -> Result<FeedListAnswer, Refusal> {
        let opus = self.opus.clone();
        let listed = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let after = op.args().after.as_deref().unwrap_or_default();
            let found: Vec<Feed> = triggers::after(&rows, FEEDS, after)?;
            // That there is more says that the next one is there too.
            found.iter().for_each(|it| has_read(&op, &it.drew_on));
            let shown = |it: Feed| {
                let stands = triggers::stands(&opus, tx, &rows, it.id)?;
                let last = it.ran(&rows)?.map(|(last, read)| {
                    has_read(&op, &read);
                    last
                });
                Ok(feed::Feed {
                    last,
                    kept_at: it.kept_at,
                    feed: it.id,
                    revision: it.revision,
                    state: Feed::state(stands),
                    name: it.binding.name,
                    label: it.binding.label,
                    entry: it.version,
                    function: it.binding.function,
                    every_minutes: it.binding.minutes,
                    next: it.next.filter(|_| stands == Stands::Decided),
                })
            };
            let feeds: Vec<_> = found
                .into_iter()
                .map(shown)
                .collect::<Result<_, Refusal>>()?;
            let (feeds, more) = triggers::page(feeds, &op);
            let next = feeds.last().filter(|_| more).map(|it| it.name.clone());
            Ok(FeedListAnswer::Feeds { feeds, next })
        });
        listed.await
    }

    /// The whole of a feed, as `set` takes it: what its person changes begins
    /// from this.
    pub(crate) async fn inspect(
        &self,
        op: Admitted<FeedInspect>,
    ) -> Result<FeedInspectAnswer, Refusal> {
        let opus = self.opus.clone();
        let inspected = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let it = named(&rows, &op.args().name)?.ok_or(NOT_FOUND)?;
            has_read(&op, &it.drew_on);
            let document = |of: &json::Value| {
                let read = Document::parse(&json::write(of));
                read.map_err(|_| Refusal::from(triggers::CORRUPT))
            };
            let (args, shape) = (&it.binding.args, it.binding.shape.write());
            Ok(FeedInspectAnswer::Feed {
                feed: it.id,
                revision: it.revision,
                state: Feed::state(triggers::stands(&opus, tx, &rows, it.id)?),
                exact: args.is_exact_in_doubles() && shape.is_exact_in_doubles(),
                input: document(args)?,
                shape: document(&shape)?,
                name: it.binding.name,
                label: it.binding.label,
                entry: it.version,
                function: it.binding.function,
                every_minutes: it.binding.minutes,
            })
        });
        inspected.await
    }

    /// Ends a feed for good, with what it last returned, and stops its run.
    /// The person of a turn is asked first.
    pub(crate) async fn delete(
        &self,
        op: Admitted<FeedDelete>,
    ) -> Result<FeedDeleteAnswer, Refusal> {
        let opus = self.opus.clone();
        let ended = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let (grant, name) = (op.enter(tx)?, op.args().name.clone());
            let feed = named(&tx.athanor(&grant), &name)?.ok_or(NOT_FOUND)?;
            has_read(&op, &feed.drew_on);
            if feed.revision != op.args().seen {
                return Err(CHANGED_SINCE);
            }
            let about = feed.ending()?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(FeedDeleteAnswer::Asked { card });
            }
            triggers::end(&opus, tx, &grant, feed.id)?;
            Ok(FeedDeleteAnswer::Deleted { name })
        });
        ended.await
    }

    /// The last result of each feed, or of the one named, and each one after
    /// it.
    pub(crate) async fn values(
        &self,
        grant: Grant<FeedValues>,
        after: Option<Seq>,
    ) -> Result<Source<Event<feed::Value>>, Refusal> {
        let (grant, store) = (Arc::new(grant), self.opus.sanctum.store().clone());
        let of = store.clone();
        let read = move |after: Seq| {
            let (grant, store) = (grant.clone(), of.clone());
            let looks = move |tx: &ReadTx<'_>| {
                let (rows, name) = (grant.read(tx)?, &grant.subject().name);
                let which = [
                    ("after", stored(after.0)),
                    ("name", triggers::text(name)),
                    ("most", stored(AT_ONCE)),
                ];
                let kept: Vec<Kept> = rows.many(RESULTS, which)?;
                let more = kept.len() as u64 == AT_ONCE;
                let events: Vec<_> = kept.into_iter().map(|kept| kept.0).collect();
                let upto = events.last().map_or(after, |last| last.seq);
                Ok(Look { events, upto, more })
            };
            Box::pin(async move { store.read(looks).await }) as BoxFuture<'static, _>
        };
        let heads = [FEED_RESULTS; 2];
        watch(&store, heads, after.unwrap_or_default(), read).await
    }
}
