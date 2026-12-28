// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Finding what was remembered.

use std::collections::BTreeMap;

use arca::{AthanorRead, ScopedRead, SharedRead, StoreError, Value};
use prima::{Refusal, ScopeId, ScopeSet};

use crate::embed::Meaning;
use crate::learned::Kind;
use crate::tables::{
    ITEM, ItemRow, LISTED, RECALL, SOURCES, SourcesRow, VECTORS, VectorRow, integer,
};
use crate::words::Words;

/// The most that one recall answers.
pub const MAX_HITS: usize = 50;
/// How many are listed at once.
pub(crate) const PAGE: u64 = 50;

#[derive(Clone, PartialEq)]
pub struct RecallQuery {
    /// As a person typed it.
    pub words: String,
    /// What those words mean, where an embedder says so. Only what the same
    /// one said is compared with it.
    pub meaning: Option<Meaning>,
    pub limit: usize,
}

#[derive(Clone, PartialEq, Eq)]
pub struct MemoryHit {
    /// The id of the message, the turn or the run it was learned from.
    pub source: String,
    pub kind: Kind,
    /// The part of it that answers.
    pub text: String,
    /// Where it was learned.
    pub learned_in: ScopeId,
    /// Everything it was written from. Whoever loads it has read these too.
    pub source_scopes: ScopeSet,
    /// In Unix milliseconds.
    pub at: u64,
}

prima::lengths_only! {
    RecallQuery { words }
    MemoryHit { text }
}

/// One page of what is remembered in a scope.
pub(crate) struct Page {
    pub(crate) hits: Vec<MemoryHit>,
    /// The place before which there is more.
    pub(crate) next: Option<u64>,
}

pub struct Memory;

impl Memory {
    /// What is remembered in the person's own athanor and in each thread
    /// they sit in now and that is `heard`, the best first. A seat that is
    /// gone reaches nothing: neither what was learned there, nor what of their
    /// own was written from it. Where their Aqua does not hear, what was
    /// learned there is not looked for, whoever learned it; what they were
    /// told themselves of the thread is their own.
    ///
    /// Each scope is asked by itself, and says only in which order it would
    /// answer. The orders are merged here.
    pub fn recall(
        own: &AthanorRead<'_, '_>,
        seated: &[SharedRead<'_, '_>],
        heard: impl Fn(ScopeId) -> bool,
        query: &RecallQuery,
    ) -> Result<Vec<MemoryHit>, Refusal> {
        let open = Open::of(own, seated);
        let words = Words::of(&query.words);
        let asked = Asked {
            open: &open,
            expression: words.expression(),
            words,
            meaning: query.meaning.as_ref(),
            limit: query.limit.min(MAX_HITS),
        };
        let mut found = asked.look(own)?;
        for rows in seated.iter().filter(|rows| heard(rows.scope())) {
            found.extend(asked.look(rows)?);
        }
        found.sort_by(|a, b| {
            let newer = || (b.hit.at, &b.hit.source).cmp(&(a.hit.at, &a.hit.source));
            b.score.total_cmp(&a.score).then_with(newer)
        });
        found.truncate(asked.limit);
        Ok(found.into_iter().map(|found| found.hit).collect())
    }

    /// What is remembered in `rows` before the place `before` and `open` lets
    /// be seen, the newest first.
    pub(crate) fn list(
        rows: &impl ScopedRead,
        open: &Open,
        before: Option<u64>,
    ) -> Result<Page, Refusal> {
        let Some(sources) = open.sources(rows)? else {
            return Ok(Page {
                hits: Vec::new(),
                next: None,
            });
        };
        let of = [
            ("place", integer(before.unwrap_or(u64::MAX))),
            ("ids", Value::Text(&sources.ids)),
            ("want", sources.want()),
            ("limit", integer(PAGE)),
        ];
        let listed: Vec<ItemRow> = rows.many(LISTED, of)?;
        let is_full = listed.len() as u64 == PAGE;
        let next = listed.last().filter(|_| is_full).map(|last| last.place);
        let (learned_in, all) = (rows.scope(), Words::of(""));
        Ok(Page {
            hits: listed
                .into_iter()
                .map(|row| sources.hit(row, learned_in, &all))
                .collect::<Result<_, _>>()?,
            next,
        })
    }
}

/// Every scope that is open to whoever asks, now.
pub(crate) struct Open(ScopeSet);

impl Open {
    pub(crate) fn of(own: &AthanorRead<'_, '_>, seated: &[SharedRead<'_, '_>]) -> Self {
        let threads = seated.iter().map(ScopedRead::scope);
        Self(threads.chain([own.scope()]).collect())
    }

    /// Whether something learned in `learned_in` from `sources` is shown. In
    /// a person's own athanor it is where every one of those is open to them
    /// now. What was said in a thread was said to everyone who sits there,
    /// and was cleared for them as it was.
    fn shows(&self, learned_in: ScopeId, sources: &ScopeSet) -> bool {
        match learned_in {
            ScopeId::Athanor(_) => sources.iter().all(|scope| self.0.contains(scope)),
            ScopeId::Shared(_) => true,
        }
    }

    /// What the things of `rows` were written from, and what of it is shown.
    /// None where nothing is.
    fn sources(&self, rows: &impl ScopedRead) -> Result<Option<Sources>, Refusal> {
        let sets: Vec<SourcesRow> = rows.many(SOURCES, ())?;
        let (shown, hidden): (Vec<_>, Vec<_>) = sets
            .into_iter()
            .partition(|set| self.shows(rows.scope(), &set.scopes));
        if shown.is_empty() {
            return Ok(None);
        }
        let are_shown = shown.len() <= hidden.len();
        let ids = numbers(if are_shown { &shown } else { &hidden });
        Ok(Some(Sources {
            sets: shown
                .into_iter()
                .map(|set| (set.number, set.scopes))
                .collect(),
            ids,
            are_shown,
        }))
    }
}

/// A thing says it was written from a set that is not there.
const NO_SET: StoreError = StoreError::Corrupt {
    statement: "sources",
};

/// The number of each of `sets` between commas, or nothing for none.
fn numbers(sets: &[SourcesRow]) -> String {
    let mut ids = String::new();
    for set in sets {
        ids.push_str(if ids.is_empty() { "," } else { "" });
        ids.push_str(&format!("{},", set.number));
    }
    ids
}

/// The sets that things of one scope were written from and that are shown.
struct Sources {
    /// Each by its number.
    sets: BTreeMap<u64, ScopeSet>,
    /// The numbers of those that are shown or of those that are not, whichever
    /// are fewer: as much as there is now, and not as there ever was.
    ids: String,
    are_shown: bool,
}

impl Sources {
    /// What being among `ids` is to come to.
    fn want(&self) -> Value<'static> {
        Value::Integer(self.are_shown.into())
    }

    fn hit(&self, row: ItemRow, learned_in: ScopeId, words: &Words) -> Result<MemoryHit, Refusal> {
        let set = self.sets.get(&row.sources).ok_or(NO_SET)?;
        Ok(MemoryHit {
            source: row.source,
            kind: row.kind,
            text: words.passage(&row.text),
            learned_in,
            source_scopes: set.clone(),
            at: row.at.0,
        })
    }
}

struct Asked<'a> {
    open: &'a Open,
    words: Words,
    expression: Option<String>,
    meaning: Option<&'a Meaning>,
    limit: usize,
}

struct Found {
    hit: MemoryHit,
    score: f64,
}

/// What the `rank`th of one order counts for, from 0. Something that two
/// orders have counts for both.
fn counts(rank: usize) -> f64 {
    /// How little the first of an order is ahead of the next.
    const EVEN: f64 = 60.0;
    1.0 / (EVEN + rank as f64)
}

impl Asked<'_> {
    /// The best of one scope, by its words and by its meaning.
    fn look(&self, rows: &impl ScopedRead) -> Result<Vec<Found>, Refusal> {
        let Some(sources) = self.open.sources(rows)? else {
            return Ok(Vec::new());
        };
        let found = |row, rank| -> Result<Found, Refusal> {
            Ok(Found {
                hit: sources.hit(row, rows.scope(), &self.words)?,
                score: counts(rank),
            })
        };
        let mut all: BTreeMap<String, Found> = BTreeMap::new();
        if let Some(expression) = &self.expression {
            let of = [
                ("words", Value::Text(expression)),
                ("ids", Value::Text(&sources.ids)),
                ("want", sources.want()),
            ];
            let worded: Vec<ItemRow> = rows.many(RECALL, of)?;
            for (rank, row) in worded.into_iter().take(self.limit).enumerate() {
                all.insert(row.source.clone(), found(row, rank)?);
            }
        }
        for (rank, source) in self.nearest(rows, &sources)?.into_iter().enumerate() {
            if let Some(found) = all.get_mut(&source) {
                found.score += counts(rank);
                continue;
            }
            let of = [("source_event", Value::Text(&source))];
            let row: Option<ItemRow> = rows.one(ITEM, of)?;
            if let Some(row) = row {
                all.insert(source, found(row, rank)?);
            }
        }
        Ok(all.into_values().collect())
    }

    /// Those of the newest that are shown and mean the most alike, the
    /// nearest first.
    fn nearest(&self, rows: &impl ScopedRead, sources: &Sources) -> Result<Vec<String>, Refusal> {
        let Some(meaning) = self.meaning else {
            return Ok(Vec::new());
        };
        let of = [
            ("embedder", Value::Text(meaning.embedder())),
            ("ids", Value::Text(&sources.ids)),
            ("want", sources.want()),
        ];
        let meant: Vec<VectorRow> = rows.many(VECTORS, of)?;
        let near = meant
            .into_iter()
            .filter_map(|row| Some((meaning.nearness(&row.vector)?, row.source)));
        let mut near: Vec<_> = near.filter(|(nearness, _)| *nearness > 0.0).collect();
        near.sort_by(|(a, _), (b, _)| b.total_cmp(a));
        near.truncate(self.limit);
        Ok(near.into_iter().map(|(_, source)| source).collect())
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use arca::testkit::{athanor, clock, opening_with_domains, seated};
    use arca::{Lane, Store};
    use prima::SharedThreadId;
    use sanctum::testing::{athanor_of, numbered, people};

    use super::*;
    use crate::learned::forgets;
    use crate::tables::{NEXT_NUMBER, PlaceRow};
    use crate::testkit::{REMEMBERED_BY, SAYS, drawn_from, message_of, remembers};

    fn thread(number: u64) -> SharedThreadId {
        SharedThreadId::mint(1, numbered(number))
    }

    /// Has a person remember something from each of these threads by itself.
    async fn remember(store: &Store, numbers: Vec<u64>) {
        let kept = store.write(Lane::Normal, move |tx| {
            let grant = athanor(tx, athanor_of(people().seated[0]));
            let rows = tx.athanor(&grant);
            numbers.into_iter().try_for_each(|number| {
                let said = message_of(number, "said", drawn_from([thread(number)]));
                remembers(tx, &rows, said)
            })
        });
        kept.await.unwrap();
    }

    /// How long the number of the next set takes to find, at its quickest.
    async fn next_number(store: &Store) -> (u64, Duration) {
        let found = store.write(Lane::Normal, |tx| {
            let grant = athanor(tx, athanor_of(people().seated[0]));
            let (rows, mut quickest) = (tx.athanor(&grant), Duration::MAX);
            let mut number = 0;
            for _ in 0..50 {
                let began = Instant::now();
                let next: Option<PlaceRow> = rows.one(NEXT_NUMBER, ())?;
                quickest = quickest.min(began.elapsed());
                number = next.map_or(0, |next| next.0);
            }
            Ok::<_, Refusal>((number, quickest))
        });
        found.await.unwrap()
    }

    /// What is asked of the store, and what is found by words, by meaning and
    /// in the list, by someone who sits in these threads.
    async fn finds(store: &Store, sits_in: Vec<u64>) -> (Option<String>, [Vec<u64>; 3]) {
        let found = store.read(move |tx| {
            let me = people().seated[0];
            let grant = athanor(tx, athanor_of(me));
            let seats = sits_in.iter().map(|it| seated(tx, thread(*it), me));
            let seats: Vec<_> = seats.collect();
            let (own, seated): (_, Vec<_>) = (
                tx.athanor(&grant),
                seats.iter().map(|it| tx.shared(it)).collect(),
            );
            let open = Open::of(&own, &seated);
            let ids = open.sources(&own)?.map(|sources| sources.ids);
            let find = |words: &str, meaning| {
                let query = RecallQuery {
                    words: words.to_owned(),
                    meaning,
                    limit: MAX_HITS,
                };
                Memory::recall(&own, &seated, |_| true, &query)
            };
            let worded = find("said", None)?;
            let meant = find("", Meaning::new(REMEMBERED_BY, &[1.0]))?;
            let listed = Memory::list(&own, &open, None)?.hits;
            let numbers = |hits: Vec<MemoryHit>| {
                let of = |hit: MemoryHit| {
                    (1..=3_000).find(|it| {
                        hit.source == message_of(*it, "", ScopeSet::new()).id.to_string()
                    })
                };
                let mut numbers: Vec<u64> = hits.into_iter().filter_map(of).collect();
                numbers.sort_unstable();
                numbers
            };
            Ok::<_, Refusal>((ids, [worded, meant, listed].map(numbers)))
        });
        found.await.unwrap()
    }

    /// What a recall asks for is as much as there is now, and not as there ever
    /// was, and what a new set costs does not grow with those there are.
    #[tokio::test]
    async fn what_was_forgotten_costs_nothing_any_more() {
        let domains = [sanctum::DOMAIN, SAYS, crate::DOMAIN];
        let store = opening_with_domains(&clock(), &domains).store;
        remember(&store, vec![1]).await;
        let (second, of_one) = next_number(&store).await;
        for from in (2..=3_000).step_by(500) {
            remember(&store, (from..(from + 500).min(3_001)).collect()).await;
        }
        let (last, of_many) = next_number(&store).await;
        assert_eq!((second, last), (2, 3_001));
        // To look at them all takes some hundred times as long.
        assert!(of_many < of_one * 20, "{of_many:?} and not {of_one:?}");

        let gone = store.write(Lane::Normal, |tx| {
            let grant = athanor(tx, athanor_of(people().seated[0]));
            let rows = tx.athanor(&grant);
            (1..3_000).try_for_each(|number| {
                let id = message_of(number, "", ScopeSet::new()).id;
                forgets(&rows, &id.to_string()).map(drop)
            })
        });
        gone.await.unwrap();
        let all = [vec![3_000], vec![3_000], vec![3_000]];
        // It is all that is shown, and nothing is hidden.
        assert_eq!(finds(&store, vec![3_000]).await, (Some(String::new()), all));
        let none = [const { Vec::new() }; 3];
        assert_eq!(finds(&store, vec![]).await, (None, none));
        // Those that are free stay so, and the next is after the last.
        assert_eq!(next_number(&store).await.0, 3_001);
    }

    /// Whichever are fewer are asked for, and the same is found.
    #[tokio::test]
    async fn the_fewer_of_what_is_shown_and_what_is_not_are_asked_for() {
        let domains = [sanctum::DOMAIN, SAYS, crate::DOMAIN];
        let store = opening_with_domains(&clock(), &domains).store;
        // Past ten, one number begins with another.
        remember(&store, (1..=12).collect()).await;
        for (sits_in, ids) in [
            (vec![1], ",1,"),
            (vec![2, 11, 12], ",2,11,12,"),
            ((1..=6).collect(), ",1,2,3,4,5,6,"),
            ((2..=12).collect(), ",1,"),
            ((1..=11).collect(), ",12,"),
            ((1..=12).collect(), ""),
        ] {
            let found = [sits_in.clone(), sits_in.clone(), sits_in.clone()];
            let asked = Some(ids.to_owned());
            assert_eq!(finds(&store, sits_in).await, (asked, found));
        }
    }
}
