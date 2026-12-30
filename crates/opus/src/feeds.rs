// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Feeds: what a reagent's function last returned, kept fresh under a name.
//!
//! A feed runs one at a time. What a run of it returned is kept if it holds
//! to the shape the feed was set with, in the transaction that ends the run;
//! the result before it stays otherwise.

use std::sync::Arc;

use arca::{AthanorTx, Head, Lane, ReadTx, Record, Row, ScopedRead, ScopedTx, Value};
use prima::json::{self, Document};
use prima::task::BoxFuture;
use prima::{Class, EntryRef, Reason, Refusal, RunId, ScopeSet, Seq, StandingId};
use sanctum::asking::{About, Leave};
use sanctum::authority::StandingKind;
use sanctum::cards::Fact;
use sanctum::{Admitted, Event, Grant, Source};

use crate::core::feed::Binding;
use crate::core::fire::Due;
use crate::core::shape::Wrong;
use crate::files::has_read;
use crate::ops::feed::{self, FeedState};
use crate::ops::schedule::{self, When};
use crate::ops::{
    FeedDelete, FeedDeleteAnswer, FeedList, FeedListAnswer, FeedSet, FeedSetAnswer, FeedSetArgs,
    FeedValues,
};
use crate::runs::{Begun, Origin, RunEnd};
use crate::tables::{
    ADD_FEED, ADD_RESULT, FEED, FEED_GOES_ON, FEED_NAMED, FEED_STARTED, FEEDS, FORGET_RESULTS,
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

/// The most results one look finds.
const AT_ONCE: u64 = 16;
/// The most characters of where a binding is wrong that are said.
const PLACE_CHARS: usize = 200;

/// A feed as its athanor's rows have it.
pub(crate) struct Feed {
    pub(crate) id: StandingId,
    pub(crate) binding: Binding,
    /// Its reagent at the version it runs.
    pub(crate) version: EntryRef,
    /// When it runs next. None for one that is paused.
    pub(crate) next: Option<u64>,
    /// The five fields of its interval, and when they have it run.
    when: When,
    pub(crate) due: Due,
    /// The last time it ran as it is set now, and its run.
    last: Option<Last>,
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
            binding,
            version: EntryRef::parse(row.text("version")?).map_err(|_| triggers::CORRUPT)?,
            next: triggers::number(row, "due_at")?,
            drew_on: rows::read_scopes(row.text("source_scopes")?)?,
        })
    }
}

impl Feed {
    /// What a turn's person is asked before it is ended.
    fn ending(&self) -> Result<About, arca::StoreError> {
        let of = (self.id, self.binding.name.clone());
        let starts = self.binding.starts(&self.version);
        triggers::ending(of, &self.binding.label, &starts, self.so())
    }

    /// All that its person set of it.
    fn so(&self) -> (String, String) {
        (json::write(&self.binding.write()), self.version.to_string())
    }
}

/// What a turn's person is asked before `binding` is what is kept fresh by
/// its name, at `version` of its reagent, in the place of what was `before`.
/// An answer for good is for the name and the reagent.
fn setting(
    binding: &Binding,
    version: &EntryRef,
    before: Option<(&Feed, Stands)>,
) -> Result<About, arca::StoreError> {
    let was = before.map(|(it, stands)| (it.id, it.so(), stands != Stands::Paused));
    let mut facts = Vec::new();
    if let Some((before, stands)) = before {
        facts.extend(Fact::whole("Replaces", &before.binding.label));
        let starts = before.binding.starts(&before.version);
        facts.push(Fact::written("Starts now", starts));
        if stands == Stands::Paused {
            facts.push(Fact::said("Is now", "Paused"));
        }
    }
    facts.extend(Fact::whole("Shown as", &binding.label));
    facts.push(Fact::written("Starts", binding.starts(version)));
    facts.push(Fact::said("Every", format!("{} minutes", binding.minutes)));
    facts.extend(Fact::whole("With", &json::write(&binding.args)));
    facts.extend(Fact::whole(
        "Holds to",
        &json::write(&binding.shape.write()),
    ));
    let on = format!("{}, from {}", binding.name, binding.reference);
    let so = (json::write(&binding.write()), version.to_string());
    let of = Some(binding.reference.clone());
    triggers::about(on, of, (was, so), facts)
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
fn named(rows: &impl ScopedRead, name: &str) -> Result<Option<Feed>, arca::StoreError> {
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

/// Keeps `result` as the last of the feed `id`, at a place of its own among
/// all its athanor's feeds have kept.
fn keep(rows: &AthanorTx<'_, '_>, id: StandingId, result: &str) -> Result<(), Refusal> {
    let last: Option<Count> = ScopedRead::one(rows, LAST_RESULT, ())?;
    let revision = ("revision", stored(last.map_or(0, |last| last.0) + 1));
    ScopedTx::run(rows, ADD_RESULT, [revision])?;
    ScopedTx::run(rows, FORGET_RESULTS, [revision])?;
    let id = id.to_string();
    let kept = [
        ("result", Value::Text(result)),
        revision,
        ("result_at", stored(rows.now().0)),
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
        Some(result) => keep(rows, id, &result),
        None => Ok(()),
    }
}

/// What `args` bind, or where they do not and why, by the names the caller
/// gave them under.
fn bound(args: &FeedSetArgs) -> Result<Binding, Refusal> {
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
    Binding::read(&binding).map_err(|wrong| unbound(&wrong))
}

fn unbound(wrong: &Wrong) -> Refusal {
    const NOT_SET: Refusal = Refusal::new(
        Class::InvalidArgument,
        Reason::new("feed_invalid"),
        "The feed was not set.",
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
    let place = [argument, rest].join("/");
    let shown = place.trim_end_matches('/').chars();
    let place: String = shown
        .filter(|c| !c.is_control())
        .take(PLACE_CHARS)
        .collect();
    let (word, why) = wrong.why.said();
    Refusal {
        message: format!("The feed was not set. At {place}, {why} ({word}).").into(),
        ..NOT_SET
    }
}

pub struct Feeds<'o> {
    pub(crate) opus: &'o Opus,
}

impl Feeds<'_> {
    /// Sets the feed of a name. One that is set so already goes on as it is,
    /// and one that is set otherwise is another feed under the same
    /// standing: what it was at stops, and it runs at once. The person of a
    /// turn is asked first, wherever something would change.
    pub(crate) async fn set(&self, op: Admitted<FeedSet>) -> Result<FeedSetAnswer, Refusal> {
        let binding = bound(op.args())?;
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
            let is_same = before.as_ref().is_some_and(|(it, _)| same(it));
            let (text, entry) = (json::write(&binding.write()), binding.reference.to_string());
            let at_version = version.to_string();
            let said = [
                ("binding", Value::Text(&text)),
                ("entry", Value::Text(&entry)),
                ("version", Value::Text(&at_version)),
            ];
            if let Some((before, _)) = before
                .as_ref()
                .filter(|(_, stands)| is_same && *stands == Stands::Decided)
            {
                let feed = before.id;
                return Ok(FeedSetAnswer::Set { feed, name });
            }
            if before.is_none() {
                triggers::has_room(&rows)?;
            }
            let about = setting(
                &binding,
                &version,
                before.as_ref().map(|(it, stands)| (it, *stands)),
            )?;
            if let Leave::Asked(card) = opus.sanctum.cards().turn(tx, &op, about)? {
                return Ok(FeedSetAnswer::Asked { card });
            }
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
                    let named = before.id.to_string();
                    let named = ("standing_id", Value::Text(&named));
                    if is_same {
                        // It goes on as it was, since they said so.
                        ScopedTx::run(&rows, FEED_GOES_ON, [sources, named])?;
                    } else {
                        while triggers::stop(&rows, &rows::open(&rows, before.id)?)? {}
                        let [binding, entry, version] = said;
                        ScopedTx::run(&rows, SET_FEED, [binding, entry, version, sources, named])?;
                    }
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
            let by = triggers::given_back(&opus, tx, &grant, id)?;
            triggers::due_at(&rows, (id, by), Kind::Feed, Some(rows.now().0))?;
            Ok(FeedSetAnswer::Set { feed: id, name })
        });
        set.await
    }

    pub(crate) async fn list(&self, op: Admitted<FeedList>) -> Result<FeedListAnswer, Refusal> {
        let listed = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let after = op.args().after.as_deref().unwrap_or_default();
            let found = triggers::after(&rows, FEEDS, after)?;
            // That there is more says that the next one is there too.
            let found: Vec<Feed> = found;
            found.iter().for_each(|it| has_read(&op, &it.drew_on));
            let (found, more) = triggers::page(found);
            let shown = |it: Feed| feed::Feed {
                feed: it.id,
                state: match it.next {
                    Some(_) => FeedState::Active,
                    None => FeedState::Paused,
                },
                name: it.binding.name,
                label: it.binding.label,
                entry: it.version,
                function: it.binding.function,
                every_minutes: it.binding.minutes,
                next: it.next,
                last: it.last.map(|Last { at, run }| feed::Last { at, run }),
            };
            let feeds: Vec<_> = found.into_iter().map(shown).collect();
            let next = feeds.last().filter(|_| more).map(|it| it.name.clone());
            Ok(FeedListAnswer::Feeds { feeds, next })
        });
        listed.await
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
