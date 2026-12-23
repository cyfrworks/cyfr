// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each watcher has been told, in one file for all of them.
//!
//! Storage has no compare-and-swap, and looks overlap: schedules due on
//! the same minute, or one watcher looked under twice. So a look with
//! something to keep reads the file again, writes it with its own mark on
//! its watcher, waits longer than a look takes from that read to its
//! write, and reads it back. It speaks only when its mark stands. Where
//! another watcher's look wrote over it, it does it again; where another
//! look of this watcher did, that one speaks.

use crate::cyfr::host::types::Error;
use crate::exports::api::{Failure, Seen, State};
use crate::github::{Asked, Follow, Found, PAGE, Run, fetch};
use crate::text::{cut, time};
use crate::words::{Group, groups, news, quiet, rows};
use crate::{FILE, World, sentence};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// How long a write is left before it is read back, in milliseconds.
const SETTLE: u64 = 1_500;
/// How often a look that is written over does it again.
const TRIES: usize = 8;
const WATCHERS: usize = 200;
const NAME: usize = 64;
/// Days without a look after which a watcher is forgotten: one whose runs
/// are over, and any other.
const OVER_DAYS: u64 = 2;
const IDLE_DAYS: u64 = 30;
/// Ends kept of runs GitHub's list no longer holds, lest it leave a run
/// out of one answer and bring it back in the next.
const PAST: usize = 100;

#[derive(Default, Serialize, Deserialize)]
struct Book {
    watchers: BTreeMap<String, Entry>,
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
struct Entry {
    /// The repository and what is followed there.
    target: String,
    since: u64,
    /// The day of the last look, counted from 1970.
    day: u64,
    over: bool,
    /// The look that wrote this.
    mark: u64,
    /// The runs told, each by its number and its attempt.
    told: Vec<(u64, u32)>,
}

pub async fn watch(world: &impl World, asked: &Asked, watcher: &str) -> Result<Seen, Failure> {
    let name = cut(watcher, NAME + 1);
    if name.is_empty() || name.chars().count() > NAME {
        return Err(Failure::Invalid(format!(
            "watcher names who is told, in 1 to {NAME} characters: give each schedule one of its own, its schedule's name"
        )));
    }
    let (book, found) = futures::join!(read(world), fetch(world, asked));
    let (mut book, found) = (book?, found?);
    let groups = groups(&found);
    let mut fresh = false;
    for _ in 0..TRIES {
        let old = book.follows(&name, &asked.target())?;
        let (mut entry, told) = next(old, asked, &found, &groups, world.now());
        if old == Some(&entry) {
            return Ok(seen(asked, &groups, &entry, &told, false));
        }
        let first = old.is_none();
        if !fresh {
            // The file as it stands now, not as it was before GitHub answered.
            book = read(world).await?;
            fresh = true;
            continue;
        }
        entry.mark = world.mark();
        book.keep(&name, &entry)?;
        write(world, &book).await?;
        world.sleep(SETTLE).await;
        book = read(world).await?;
        if book
            .watchers
            .get(&name)
            .is_some_and(|kept| kept.mark == entry.mark)
        {
            return Ok(seen(asked, &groups, &entry, &told, first));
        }
    }
    Err(Failure::NotKept(
        "too many looks at once; nothing was told, and the next look tells it".into(),
    ))
}

impl Book {
    /// What `name` was told of `target`, or nothing yet. A name whose runs
    /// are over is free for another target.
    fn follows(&self, name: &str, target: &str) -> Result<Option<&Entry>, Failure> {
        match self.watchers.get(name) {
            Some(entry) if entry.target == target => Ok(Some(entry)),
            Some(entry) if !entry.over => Err(Failure::NameTaken(format!(
                "\"{name}\" has followed {} since {}; give this watcher a name of its own",
                entry.target,
                time(entry.since)
            ))),
            _ => Ok(None),
        }
    }

    /// `entry` as `name`'s, and every watcher whose time has passed gone.
    fn keep(&mut self, name: &str, entry: &Entry) -> Result<(), Failure> {
        self.watchers.insert(name.into(), entry.clone());
        self.watchers.retain(|_, kept| {
            let days = if kept.over { OVER_DAYS } else { IDLE_DAYS };
            entry.day.saturating_sub(kept.day) <= days
        });
        if self.watchers.len() > WATCHERS {
            return Err(Failure::NotKept(format!(
                "{WATCHERS} watchers are kept already; use a name again whose runs are over"
            )));
        }
        Ok(())
    }
}

/// A watcher after this look, and what to tell it, by commit.
fn next<'a>(
    old: Option<&Entry>,
    asked: &Asked,
    found: &'a Found,
    groups: &'a [Group<'a>],
    now: u64,
) -> (Entry, Vec<(&'a Group<'a>, Vec<&'a Run>)>) {
    let branch = matches!(asked.follow, Follow::Branch(_));
    let mut entry = old.cloned().unwrap_or(Entry {
        target: asked.target(),
        since: now,
        day: 0,
        over: false,
        mark: 0,
        told: Vec::new(),
    });
    entry.day = now / 86_400;
    let under_way: usize = groups.iter().map(Group::under_way).sum();
    entry.over = match asked.follow {
        Follow::Branch(_) => false,
        Follow::PullRequest(_) => !found.open && under_way == 0,
        Follow::Commit(_) | Follow::Run(_) => !groups.is_empty() && under_way == 0,
    };
    let mut tell = Vec::new();
    for (index, group) in groups.iter().enumerate() {
        let mut runs: Vec<&Run> = group
            .runs
            .iter()
            .copied()
            .filter(|run| run.state != State::UnderWay && !entry.told(run))
            .collect();
        if group.under_way() > 0 {
            runs.retain(|run| {
                matches!(
                    run.state,
                    State::Failed | State::TimedOut | State::NeedsApproval
                )
            });
        }
        for run in &runs {
            entry.told.retain(|(id, _)| *id != run.id);
            entry.told.push((run.id, run.attempt));
        }
        // What a branch's earlier commits came to before the first look is
        // no news, and neither are runs that were skipped.
        let before = branch && old.is_none() && index > 0;
        if !before && runs.iter().any(|run| run.state != State::Skipped) {
            tell.push((group, runs));
        }
    }
    if entry.told.len() > PAGE + PAST {
        let mut past: Vec<u64> = entry.told.iter().map(|(id, _)| *id).collect();
        past.retain(|id| !found.runs.iter().any(|run| run.id == *id));
        past.sort_unstable_by(|a, b| b.cmp(a));
        let gone = past.split_off(PAST.min(past.len()));
        entry.told.retain(|(id, _)| !gone.contains(id));
    }
    (entry, tell)
}

impl Entry {
    fn told(&self, run: &Run) -> bool {
        self.told
            .iter()
            .any(|(id, attempt)| *id == run.id && *attempt >= run.attempt)
    }
}

fn seen(
    asked: &Asked,
    groups: &[Group],
    entry: &Entry,
    told: &[(&Group, Vec<&Run>)],
    first: bool,
) -> Seen {
    let news = news(asked, told);
    let runs: Vec<&Run> = told
        .iter()
        .flat_map(|(_, runs)| runs.iter().copied())
        .collect();
    Seen {
        says: match &news {
            Some(news) => news.lines().next().unwrap_or_default().to_string(),
            None => quiet(asked, groups, first),
        },
        news,
        ended: rows(asked, &runs),
        under_way: groups.iter().map(Group::under_way).sum::<usize>() as u32,
        over: entry.over,
        since: time(entry.since),
    }
}

async fn read(world: &impl World) -> Result<Book, Failure> {
    match world.read().await {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| {
            Failure::NotKept(format!(
                "{FILE} does not read; delete it on the Files page, and every watcher starts afresh"
            ))
        }),
        Err(Error::Refused(refusal) | Error::Failed(refusal)) if refusal.kind == "not_found" => {
            Ok(Book::default())
        }
        Err(error) => Err(Failure::NotKept(sentence(error))),
    }
}

/// A write that lost to another, or whose answer was lost, is settled by
/// the read that follows it.
async fn write(world: &impl World, book: &Book) -> Result<(), Failure> {
    let contents = serde_json::to_vec(book).map_err(|error| Failure::NotKept(error.to_string()))?;
    match world.write(contents).await {
        Err(Error::Refused(refusal) | Error::Failed(refusal))
            if refusal.kind != "storage_conflict" =>
        {
            Err(Failure::NotKept(sentence(Error::Failed(refusal))))
        }
        _ => Ok(()),
    }
}
