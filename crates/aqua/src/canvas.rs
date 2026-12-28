// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cards.changes`: what a canvas draws of the thread it is open on, whole at
//! each reading (`contracts/vectors/cards_stream.json`).
//!
//! Of a Daily thread it is the cards of every day up to its own, and how each
//! workspace stands. A card that was dismissed, or is inside one that was, is
//! never drawn. So many are drawn, and the rest are counted on the thread's
//! own item.

use std::cmp::Reverse;
use std::collections::BTreeMap;

use aqua_core::{Asks, Mark};
use arca::{EitherRead, ReadTx, ScopedRead, Store, WallTime};
use prima::json::Document;
use prima::op::Projected;
use prima::{Class, Reason, Refusal, Seq, ThreadCardId, ThreadId, ThreadRef};
use sanctum::{Event, Grant, Picture, SHARED_THREADS, Sanctum, Source, Telling, projects};
use serde::Serialize;
use serde_json::value::RawValue;

use crate::cards::{DAY_MS, Reach, dated};
use crate::ops::{CardsChanges, CardsChangesSubject};
use crate::tables::{CARD_CHANGED, CardRow, StandsRow, ThreadRow, WORKSPACE_CARDS, WORKSPACES};
use crate::threads::Threads;

/// The most open cards, closed cards and workspaces that are drawn.
pub(crate) const OPEN: usize = 200;
pub(crate) const CLOSED: usize = 50;
pub(crate) const THREADS: usize = 50;

const UNWRITABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("card_unwritable"),
    "Something went wrong.",
);

/// One item, with the fields of its kind and no other.
#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Item<'a> {
    Card(Box<Card<'a>>),
    Thread(Thread<'a>),
    /// What a canvas holds is to be drawn anew.
    Reset {
        id: &'a str,
        revision: u64,
        at: String,
    },
}

#[derive(Serialize)]
struct Card<'a> {
    id: ThreadCardId,
    /// Its own, which a change of it names.
    revision: u64,
    at: String,
    card_key: String,
    title: &'a str,
    text: &'a str,
    params: Option<Box<RawValue>>,
    card_kind: &'a str,
    mark: Mark,
    stands: Mark,
    waits: bool,
    asks: Option<Asks>,
    choices: Option<&'a [String]>,
    question: Option<String>,
    answer: Option<Answer<'a>>,
    inside: Option<ThreadCardId>,
    after: &'a [ThreadCardId],
    /// Its place among all the cards the thread reaches, drawn or not.
    order: usize,
    done: Option<u64>,
    of: Option<u64>,
    jobs_more: u64,
    files_more: u64,
    made_at: String,
    closed_at: Option<String>,
}

#[derive(Serialize)]
struct Answer<'a> {
    picked: Vec<String>,
    words: Option<&'a str>,
    at: String,
}

/// A thread as it stands. What it leaves uncounted is said of the one that is
/// drawn, and of no workspace beside it.
#[derive(Serialize)]
struct Thread<'a> {
    id: &'a str,
    revision: u64,
    at: String,
    title: &'a str,
    status: Option<&'static str>,
    done: u64,
    of: u64,
    at_work: [&'static str; 0],
    #[serde(flatten)]
    more: Option<More>,
}

#[derive(Serialize)]
struct More {
    open_more: usize,
    closed_more: usize,
    jobs_more: u64,
    threads_more: Option<usize>,
}

/// A time as a place in what changes: in microseconds, as a canvas orders
/// what has no revision of its own.
const fn revision(at: WallTime) -> u64 {
    at.0.saturating_mul(1_000)
}

fn document(item: &Item<'_>) -> Result<Document, Refusal> {
    let text = serde_json::to_string(item).map_err(|_| UNWRITABLE)?;
    Document::parse(&text).map_err(|_| UNWRITABLE)
}

/// When any of `cards` last changed, or `since` where none has.
fn moved<'a>(cards: impl Iterator<Item = &'a StandsRow>, since: WallTime) -> WallTime {
    let last = cards.map(|card| card.changed_at.0).max();
    WallTime(last.unwrap_or_default().max(since.0))
}

/// Of the tasks `cards` are, how many are done and how many there are.
fn tasks<'a>(reach: &Reach, cards: impl Iterator<Item = &'a StandsRow>) -> (u64, u64) {
    let stands = cards.filter(|card| card.is_task).map(|it| reach.stands(it));
    stands.fold((0, 0), |(done, of), stands| match stands {
        Mark::Open => (done, of + 1),
        Mark::Done => (done + 1, of + 1),
        Mark::Dropped => (done, of),
    })
}

/// A workspace whose cards are `reach`, as it stands.
fn workspace(
    row: &ThreadRow,
    id: &str,
    reach: &Reach,
    more: Option<More>,
) -> Result<Document, Refusal> {
    let cards = || reach.iter().map(|(_, card)| card);
    let waits = cards().any(|card| reach.waits(card));
    let (done, of) = tasks(reach, cards());
    let status = match (waits, of > 0 && done == of) {
        (true, _) => "needs_you",
        (false, true) => "done",
        (false, false) => "open",
    };
    let at = moved(cards(), row.at);
    document(&Item::Thread(Thread {
        id,
        revision: revision(at),
        at: opus::utc(at.0),
        title: &row.title,
        status: Some(status),
        done,
        of,
        at_work: [],
        more,
    }))
}

/// The cards of `reach` that are drawn, and how many of each kind are not:
/// open ones, those that wait first and then those that changed last, and
/// the ones that closed last. A Daily thread draws what closed on its day or
/// since.
fn windows(reach: &Reach) -> (Vec<(usize, &StandsRow)>, [usize; 2]) {
    let shown = reach.iter().filter(|(_, card)| !reach.is_dismissed(card));
    let (mut open, mut closed): (Vec<_>, Vec<_>) =
        shown.partition(|(_, card)| card.mark == Mark::Open);
    open.sort_by_key(|(_, card)| (!reach.waits(card), Reverse(card.changed_at.0), card.id));
    if let Some(day) = reach.day {
        let is_of_the_day =
            |card: &StandsRow| card.closed_at.is_some_and(|at| at.0 / DAY_MS >= day);
        closed.retain(|(_, card)| is_of_the_day(card));
    }
    closed.sort_by_key(|(_, card)| (card.closed_at.map(|at| Reverse(at.0)), card.id));
    let more = [
        open.len().saturating_sub(OPEN),
        closed.len().saturating_sub(CLOSED),
    ];
    open.truncate(OPEN);
    closed.truncate(CLOSED);
    open.append(&mut closed);
    (open, more)
}

fn card(
    reach: &Reach,
    (order, stands): (usize, &StandsRow),
    row: &CardRow,
    held: Option<&(u64, u64)>,
) -> Result<Document, Refusal> {
    let params = row.params.clone().map(RawValue::from_string).transpose();
    let answer = row.answer.as_ref().map(|answer| Answer {
        picked: row.labels(),
        words: Some(answer.words.as_str()).filter(|words| !words.is_empty()),
        at: opus::utc(answer.at.0),
    });
    document(&Item::Card(Box::new(Card {
        id: row.id,
        revision: row.revision,
        at: opus::utc(row.changed_at.0),
        card_key: reach.key(stands),
        title: &row.title,
        text: &row.text,
        params: params.map_err(|_| UNWRITABLE)?,
        card_kind: &row.kind,
        mark: row.mark,
        stands: reach.stands(stands),
        waits: reach.waits(stands),
        asks: Some(row.asks).filter(|asks| *asks != Asks::None),
        choices: row.asks.picks().then_some(&row.choices[..]),
        question: row.question(),
        answer,
        inside: row.inside,
        after: &row.follows,
        order,
        done: held.map(|(done, _)| *done),
        of: held.map(|(_, of)| *of),
        // No one but its person's Aqua works at a card, and none holds files.
        jobs_more: 0,
        files_more: 0,
        made_at: opus::utc(row.made_at.0),
        closed_at: row.closed_at.map(|at| opus::utc(at.0)),
    })))
}

/// The item of the thread a canvas is open on, where that is no workspace: a
/// Daily one by its day, or a shared one by `title`.
fn own(
    reach: &Reach,
    (id, title, since): (&str, &str, WallTime),
    more: More,
) -> Result<Document, Refusal> {
    let cards = || reach.iter().map(|(_, card)| card);
    // Of a day, what is open counts, and what closed on it or since.
    let counted = cards().filter(|card| {
        let closed = card.closed_at.map(|at| at.0 / DAY_MS);
        closed.is_none_or(|on| reach.day.is_none_or(|day| on >= day))
    });
    let (done, of) = tasks(reach, counted);
    let at = moved(cards(), since);
    document(&Item::Thread(Thread {
        id,
        revision: revision(at),
        at: opus::utc(at.0),
        title,
        status: reach.day.is_none().then_some("active"),
        done,
        of,
        at_work: [],
        more: Some(more),
    }))
}

/// Everything a canvas of `thread` draws, as `rows` have it. `title` is what
/// whoever reads a shared one knows it by.
pub(crate) fn picture(
    rows: &impl ScopedRead,
    thread: ThreadRef,
    title: impl FnOnce() -> Result<String, Refusal>,
) -> Result<Picture<Document>, Refusal> {
    let reach = Reach::of(rows, thread)?;
    let id = thread.to_string();
    let (drawn, [open_more, closed_more]) = windows(&reach);
    let mut more = More {
        open_more,
        closed_more,
        jobs_more: 0,
        threads_more: None,
    };
    let mut beside = Vec::new();
    let item = match thread {
        ThreadRef::Shared(_) => own(&reach, (&id, &title()?, WallTime(0)), more)?,
        ThreadRef::Own(thread) => {
            let row = Threads::get(rows, thread)?;
            match row.day {
                Some(day) => {
                    let past;
                    (beside, past) = workspaces(rows)?;
                    more.threads_more = Some(past);
                    own(&reach, (&id, &dated(day), row.at), more)?
                }
                None => workspace(&row, &id, &reach, Some(more))?,
            }
        }
    };
    let held = reach.tasks();
    let mut items = vec![(id, item)];
    for (order, stands) in drawn {
        // It was read in this transaction.
        let row = reach.whole(rows, stands.id)?.ok_or(UNWRITABLE)?;
        let item = card(&reach, (order, stands), &row, held.get(&stands.id))?;
        items.push((stands.id.to_string(), item));
    }
    items.append(&mut beside);
    let last = moved(reach.iter().map(|(_, card)| card), WallTime(0));
    Ok(Picture {
        items,
        revision: revision(last),
    })
}

/// How each workspace that is not put away stands, those that wait for their
/// person first and then those that moved last, and how many more there are.
fn workspaces(rows: &impl ScopedRead) -> Result<(Vec<(String, Document)>, usize), Refusal> {
    let threads: Vec<ThreadRow> = rows.many(WORKSPACES, ())?;
    let mut cards: BTreeMap<ThreadId, Vec<StandsRow>> = BTreeMap::new();
    for card in rows.many::<_, StandsRow>(WORKSPACE_CARDS, ())? {
        if let ThreadRef::Own(thread) = card.thread {
            cards.entry(thread).or_default().push(card);
        }
    }
    let mut listed = Vec::new();
    for row in threads {
        let reach = Reach::new(cards.remove(&row.id).unwrap_or_default(), None);
        let waits = reach.iter().any(|(_, card)| reach.waits(card));
        let at = moved(reach.iter().map(|(_, card)| card), row.at);
        listed.push(((!waits, Reverse(at.0), row.id), row, reach));
    }
    listed.sort_by_key(|(order, ..)| *order);
    let past = listed.len().saturating_sub(THREADS);
    listed.truncate(THREADS);
    let items = listed.into_iter().map(|(_, row, reach)| {
        let id = row.id.to_string();
        let item = workspace(&row, &id, &reach, None)?;
        Ok((id, item))
    });
    Ok((items.collect::<Result<_, Refusal>>()?, past))
}

pub(crate) async fn open(
    (store, sanctum): (&Store, &Sanctum),
    grant: Grant<CardsChanges>,
    after: Option<Seq>,
) -> Result<Source<Event<Projected<Document>>>, Refusal> {
    let (threads, person) = (sanctum.shared_threads(), grant.person());
    let look = move |tx: &ReadTx<'_>, rows: &EitherRead<'_, '_>, of: &CardsChangesSubject| {
        let title = || match of.thread {
            ThreadRef::Shared(thread) => threads.title(tx, thread, person),
            ThreadRef::Own(_) => Ok(String::new()),
        };
        picture(rows, of.thread, title)
    };
    let id = grant.subject().thread.to_string();
    let reset = move |at| {
        document(&Item::Reset {
            id: &id,
            revision: revision(WallTime(at)),
            at: opus::utc(at),
        })
    };
    let heads = [CARD_CHANGED, SHARED_THREADS];
    let telling = Telling::Whole(Box::new(reset));
    projects(store, grant, heads, after, telling, look).await
}
