// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Finding what was remembered.

use std::collections::BTreeMap;

use arca::{AthanorRead, ScopedRead, SharedRead, Value};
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
    /// they sit in now, the best first. A seat that is gone reaches nothing:
    /// neither what was learned there, nor what of their own was written
    /// from it.
    ///
    /// Each scope is asked by itself, and says only in which order it would
    /// answer. The orders are merged here.
    pub fn recall(
        own: &AthanorRead<'_, '_>,
        seated: &[SharedRead<'_, '_>],
        query: &RecallQuery,
    ) -> Result<Vec<MemoryHit>, Refusal> {
        let open = Open::of(own, seated);
        let words = Words::of(&query.words);
        let asked = Asked {
            open: &open,
            expression: words.expression(),
            meaning: query.meaning.as_ref(),
            limit: query.limit.min(MAX_HITS),
        };
        let mut found = asked.look(own)?;
        for rows in seated {
            found.extend(asked.look(rows)?);
        }
        found.sort_by(|a, b| {
            let newer = || (b.row.at, &b.row.source).cmp(&(a.row.at, &a.row.source));
            b.score.total_cmp(&a.score).then_with(newer)
        });
        found.truncate(asked.limit);
        let hits = found.into_iter();
        Ok(hits
            .map(|found| hit(found.row, found.learned_in, &words))
            .collect())
    }

    /// What is remembered in `rows` before the place `before` and `open` lets
    /// be seen, the newest first.
    pub(crate) fn list(
        rows: &impl ScopedRead,
        open: &Open,
        before: Option<u64>,
    ) -> Result<Page, Refusal> {
        let hidden = open.hides(rows)?;
        let of = [
            ("place", integer(before.unwrap_or(u64::MAX))),
            ("hidden", Value::Text(&hidden)),
            ("limit", integer(PAGE)),
        ];
        let listed: Vec<ItemRow> = rows.many(LISTED, of)?;
        let is_full = listed.len() as u64 == PAGE;
        let next = listed.last().filter(|_| is_full).map(|last| last.place);
        let (learned_in, all) = (rows.scope(), Words::of(""));
        Ok(Page {
            hits: listed
                .into_iter()
                .map(|row| hit(row, learned_in, &all))
                .collect(),
            next,
        })
    }
}

fn hit(row: ItemRow, learned_in: ScopeId, words: &Words) -> MemoryHit {
    MemoryHit {
        source: row.source,
        kind: row.kind,
        text: words.passage(&row.text),
        learned_in,
        source_scopes: row.source_scopes,
        at: row.at.0,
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

    /// Every set of scopes that something of `rows` was written from and that
    /// is not shown, one after the other as the column has them. Each is a
    /// list between brackets, so none is found within another.
    fn hides(&self, rows: &impl ScopedRead) -> Result<String, Refusal> {
        if let ScopeId::Shared(_) = rows.scope() {
            return Ok(String::new());
        }
        let sets: Vec<SourcesRow> = rows.many(SOURCES, ())?;
        let hidden = sets.into_iter();
        let hidden = hidden.filter(|set| !self.shows(rows.scope(), &set.scopes));
        Ok(hidden.map(|set| set.text).collect())
    }
}

struct Asked<'a> {
    open: &'a Open,
    expression: Option<String>,
    meaning: Option<&'a Meaning>,
    limit: usize,
}

struct Found {
    row: ItemRow,
    learned_in: ScopeId,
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
        let learned_in = rows.scope();
        let hidden = self.open.hides(rows)?;
        let mut found: BTreeMap<String, Found> = BTreeMap::new();
        if let Some(expression) = &self.expression {
            let of = [
                ("words", Value::Text(expression)),
                ("hidden", Value::Text(&hidden)),
            ];
            let worded: Vec<ItemRow> = rows.many(RECALL, of)?;
            for (rank, row) in worded.into_iter().take(self.limit).enumerate() {
                let score = counts(rank);
                found.insert(
                    row.source.clone(),
                    Found {
                        row,
                        learned_in,
                        score,
                    },
                );
            }
        }
        for (rank, source) in self.nearest(rows, &hidden)?.into_iter().enumerate() {
            if let Some(found) = found.get_mut(&source) {
                found.score += counts(rank);
                continue;
            }
            let of = [("source_event", Value::Text(&source))];
            let row: Option<ItemRow> = rows.one(ITEM, of)?;
            if let Some(row) = row {
                let score = counts(rank);
                found.insert(
                    source,
                    Found {
                        row,
                        learned_in,
                        score,
                    },
                );
            }
        }
        Ok(found.into_values().collect())
    }

    /// Those of the newest that mean the most alike, the nearest first, and
    /// none that was written from a set among `hidden`.
    fn nearest(&self, rows: &impl ScopedRead, hidden: &str) -> Result<Vec<String>, Refusal> {
        let Some(meaning) = self.meaning else {
            return Ok(Vec::new());
        };
        let of = [
            ("embedder", Value::Text(meaning.embedder())),
            ("hidden", Value::Text(hidden)),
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
