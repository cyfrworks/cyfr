// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Tiles: what a person's Aqua puts in a thread for its readers to
//! look at, answer and change. One carries no authority, and asks nobody
//! anything a card of the home's asks: those are Sanctum's alone.
//!
//! Whatever is written of tiles at once is written whole or not at all, and
//! each tile is written only by whoever read it as it stands.

use std::collections::BTreeMap;

use aqua_core::{
    Asks, Inside, MAX_TITLE_CHARS, Mark, Question, TileEdit, TileLink, TileOf, is_line, is_text,
    params,
};
use arca::{ScopedRead, ScopedTx, Value, WallTime};
use prima::digest::Digest;
use prima::json::{self, Value as Json};
use prima::{
    Class, PersonId, Reason, Refusal, ScopeSet, Seq, StandingId, ThreadRef, TileId, TurnId,
};

use crate::ops::tile::{Act, Answer, Change};
use crate::tables::{
    ADD_TILE, Answered, DAILY_TILES, EVENTS, LAST_TILE, LISTED, SAVE_TILE, StandsRow, TILE,
    TILE_CHANGED, TILES_AFTER, TILES_OF, TileRow, integer, json as written, maybe,
};
use crate::threads::{self, Threads};

pub(crate) const NO_TILE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tile_not_found"),
    "This is no longer in the thread.",
);
const CLOSED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("tile_closed"),
    "This tile is closed.",
);
const ANSWERED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("tile_answered"),
    "This was already answered.",
);
const NO_ANSWER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tile_answer_invalid"),
    "That answer doesn't fit what the tile asks.",
);
const NO_CHANGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tile_change_invalid"),
    "A tile can't contain this.",
);
const TWICE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tile_twice"),
    "Change each tile only once at a time.",
);
const DISMISSED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("tile_dismissed"),
    "Your person dismissed this tile, or one it is inside.",
);
const NO_CHOICES: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tile_choices"),
    "A tile needs choices if it asks for one or many of them, and can't have any otherwise.",
);
const ELSEWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tile_link"),
    "A tile can only be inside or after another tile of the same thread.",
);
const LOOPS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tile_loops"),
    "This would put the tile inside itself.",
);

/// How far one day is from the next.
pub(crate) const DAY_MS: u64 = 24 * 60 * 60 * 1_000;

/// `day`, as days since 1970, the way a tile's key and a Daily thread say it.
pub(crate) fn dated(day: u64) -> String {
    let mut written = opus::utc(day.saturating_mul(DAY_MS));
    written.truncate("2026-12-05".len());
    written
}

impl TileRow {
    /// Which question it asks as it reads now, or none.
    pub(crate) fn question(&self) -> Option<String> {
        let of = Question {
            title: &self.title,
            text: &self.text,
            asks: self.asks,
            choices: &self.choices,
        };
        of.digest()
    }

    /// The choices that were picked, in words.
    pub(crate) fn labels(&self) -> Vec<String> {
        let picked = self.answer.iter().flat_map(|it| &it.picked);
        picked
            .filter_map(|at| self.choices.get(*at).cloned())
            .collect()
    }

    /// Another question than `was` was never answered.
    fn asks_anew(&mut self, was: Option<&str>) {
        if self.question().as_deref() != was {
            self.answer = None;
        }
    }

    /// What `standing` began has changed it, or its person has: what two have
    /// written is of neither alone.
    fn is_changed_from(&mut self, standing: Option<StandingId>) {
        if self.standing != standing {
            self.standing = None;
        }
    }

    /// Writes it as it is now, at its next revision.
    fn save(&mut self, rows: &impl ScopedTx) -> Result<(), Refusal> {
        self.revision += 1;
        self.changed_at = rows.now();
        self.write(rows, false)
    }

    fn write(&self, rows: &impl ScopedTx, is_new: bool) -> Result<(), Refusal> {
        let (id, thread) = (self.id.to_string(), self.thread.to_string());
        let (person, turn) = (self.person.to_string(), self.turn.to_string());
        let standing = self.standing.map(|it| it.to_string());
        let inside = self.inside.map(|it| it.to_string());
        let (choices, follows) = (written(&self.choices)?, written(&self.follows)?);
        let sources = written(&self.source_scopes)?;
        let picked = self.answer.as_ref().map(|it| written(&it.picked));
        let picked = picked.transpose()?;
        let words = self.answer.as_ref().map(|it| it.words.as_str());
        let time = |at: Option<WallTime>| at.map_or(Value::Null, |at| integer(at.0));
        let set = [
            ("kind", Value::Text(&self.kind)),
            ("title", Value::Text(&self.title)),
            ("text", Value::Text(&self.text)),
            ("mark", Value::Text(self.mark.name())),
            ("asks", Value::Text(self.asks.name())),
            ("choices", Value::Text(&choices)),
            ("inside", maybe(inside.as_deref())),
            ("follows", Value::Text(&follows)),
            ("params", maybe(self.params.as_deref())),
            ("picked", maybe(picked.as_deref())),
            ("words", maybe(words)),
            ("answered_at", time(self.answer.as_ref().map(|it| it.at))),
            ("dismissed_at", time(self.dismissed_at)),
            ("closed_at", time(self.closed_at)),
            ("revision", integer(self.revision)),
            ("source_scopes", Value::Text(&sources)),
            ("standing_id", maybe(standing.as_deref())),
            ("changed_at", integer(self.changed_at.0)),
        ];
        if is_new {
            let made = [
                ("tile_id", Value::Text(&id)),
                ("thread_id", Value::Text(&thread)),
                ("number", integer(self.number)),
                ("seq", integer(self.seq.0)),
                ("person_id", Value::Text(&person)),
                ("turn_id", Value::Text(&turn)),
                ("made_at", integer(self.made_at.0)),
            ];
            rows.run(ADD_TILE, joined::<18, 7, 25>(&set, &made))?;
        } else {
            let of = [("tile", Value::Text(&id))];
            rows.run(SAVE_TILE, joined::<18, 1, 19>(&set, &of))?;
        }
        rows.signal(TILE_CHANGED);
        Ok(())
    }
}

type Param<'a> = (&'static str, Value<'a>);

/// `some` and `more` as the one list a statement takes.
fn joined<'a, const A: usize, const B: usize, const N: usize>(
    some: &[Param<'a>; A],
    more: &[Param<'a>; B],
) -> [Param<'a>; N] {
    const { assert!(A + B == N) };
    let mut all = [("", Value::Null); N];
    all[..A].copy_from_slice(some);
    all[A..].copy_from_slice(more);
    all
}

/// Every tile a canvas of a thread reaches, and how each stands: those of the
/// thread, and of a Daily one those of the days before it as well.
pub(crate) struct Reach {
    /// In the order they were put there.
    tiles: Vec<StandsRow>,
    at: BTreeMap<TileId, usize>,
    /// The day of a Daily thread.
    pub(crate) day: Option<u64>,
}

impl Reach {
    pub(crate) fn of(rows: &impl ScopedRead, thread: ThreadRef) -> Result<Self, Refusal> {
        let day = match thread {
            ThreadRef::Own(id) => Threads::get(rows, id)?.day,
            ThreadRef::Shared(_) => None,
        };
        let id = thread.to_string();
        let tiles = match day {
            Some(day) => rows.many(DAILY_TILES, [("day", integer(day))])?,
            None => rows.many(TILES_OF, [("thread", Value::Text(&id))])?,
        };
        Ok(Self::new(tiles, day))
    }

    pub(crate) fn new(tiles: Vec<StandsRow>, day: Option<u64>) -> Self {
        let at = tiles.iter().enumerate().map(|(at, tile)| (tile.id, at));
        Self {
            at: at.collect(),
            tiles,
            day,
        }
    }

    /// Each tile with its place among them.
    pub(crate) fn iter(&self) -> impl Iterator<Item = (usize, &StandsRow)> {
        self.tiles.iter().enumerate()
    }

    pub(crate) fn get(&self, tile: TileId) -> Option<&StandsRow> {
        self.at.get(&tile).map(|at| &self.tiles[*at])
    }

    /// The tiles `tile` is inside of, from the nearest out. What was written
    /// holds no loop.
    fn around(&self, tile: &StandsRow) -> impl Iterator<Item = &StandsRow> {
        let first = tile.inside.and_then(|it| self.get(it));
        std::iter::successors(first, |it| it.inside.and_then(|it| self.get(it)))
    }

    /// Whether `tile` is inside `outer`, however deep.
    pub(crate) fn is_inside(&self, tile: &StandsRow, outer: TileId) -> bool {
        self.around(tile).any(|it| it.id == outer)
    }

    /// Which tiles stand inside `tile`, however deep, each at its revision,
    /// in 16 hexadecimal digits: another once any of them is another, comes
    /// or goes. A dismissal drops them all, so it names them.
    pub(crate) fn holds(&self, tile: TileId) -> String {
        let inside = self.tiles.iter().filter(|it| self.is_inside(it, tile));
        let said: String = inside
            .map(|it| format!("{}:{}\n", it.id, it.revision))
            .collect();
        let mut digest = Digest::of(said.as_bytes()).hex();
        digest.truncate(16);
        digest
    }

    /// Whether it was dismissed, or a tile it is inside of was.
    pub(crate) fn is_dismissed(&self, tile: &StandsRow) -> bool {
        tile.dismissed || self.around(tile).any(|it| it.dismissed)
    }

    /// How it stands: as it was marked, or dropped once it was dismissed.
    pub(crate) fn stands(&self, tile: &StandsRow) -> Mark {
        if self.is_dismissed(tile) {
            Mark::Dropped
        } else {
            tile.mark
        }
    }

    /// Whether it waits for its person.
    pub(crate) fn waits(&self, tile: &StandsRow) -> bool {
        tile.asks && self.stands(tile) == Mark::Open
    }

    /// Of every tile that holds a task, however deep: how many of them are
    /// done, and how many there are. One that was dropped is none.
    pub(crate) fn tasks(&self) -> BTreeMap<TileId, (u64, u64)> {
        let mut held = BTreeMap::new();
        for tile in self.tiles.iter().filter(|tile| tile.is_task) {
            let stands = self.stands(tile);
            if stands == Mark::Dropped {
                continue;
            }
            for outer in self.around(tile) {
                let (done, of) = held.entry(outer.id).or_insert((0, 0));
                *done += u64::from(stands == Mark::Done);
                *of += 1;
            }
        }
        held
    }

    /// What the tile is called by: its number, and of another day than this
    /// one's that day as well.
    pub(crate) fn key(&self, tile: &StandsRow) -> String {
        match tile.day.filter(|day| Some(*day) != self.day) {
            Some(day) => format!("{}/T{}", dated(day), tile.number),
            None => format!("T{}", tile.number),
        }
    }

    /// The whole of a tile this reaches.
    pub(crate) fn whole(
        &self,
        rows: &impl ScopedRead,
        tile: TileId,
    ) -> Result<Option<TileRow>, Refusal> {
        if self.get(tile).is_none() {
            return Ok(None);
        }
        let id = tile.to_string();
        Ok(rows.one(TILE, [("tile", Value::Text(&id))])?)
    }

    /// Adds to `read` what those of `named` that are there were written from, and
    /// each that one is inside of: what is told of either is told of all of them.
    fn found_in(
        &self,
        rows: &impl ScopedRead,
        named: impl IntoIterator<Item = TileId>,
        read: &mut ScopeSet,
    ) -> Result<(), Refusal> {
        for tile in named.into_iter().filter_map(|it| self.get(it)) {
            for of in std::iter::once(tile).chain(self.around(tile)) {
                let of = self.whole(rows, of.id)?.ok_or(NO_TILE)?;
                read.absorb(&of.source_scopes);
            }
        }
        Ok(())
    }
}

/// A tile as it is after it was written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Written {
    pub(crate) tile: TileId,
    pub(crate) key: String,
    pub(crate) revision: u64,
}

/// What putting tiles came to.
#[derive(Debug, PartialEq)]
pub(crate) enum Put {
    /// Each, in the order of its entry.
    Done(Vec<Written>),
    /// The entry at `at` is of a tile that is at another revision than it
    /// was read at, and nothing was written.
    Stale {
        at: usize,
        tile: TileId,
        revision: u64,
        /// What the tiles that this was found in were written from.
        read: ScopeSet,
    },
    /// The entry at `at` cannot be written, and nothing was.
    Refused {
        at: usize,
        why: Refusal,
        read: ScopeSet,
    },
}

/// What acting on tiles came to.
pub(crate) enum Acted {
    Done(Done),
    /// The act at `at` was on a tile, or on a question, that is another by
    /// now, and nothing was done.
    Stale {
        at: usize,
        revision: u64,
    },
}

pub(crate) struct Done {
    /// Each, in the order of its act.
    pub(crate) tiles: Vec<(TileId, u64)>,
    /// What an Aqua is told of it. None where only the `params` of the tiles
    /// changed.
    pub(crate) said: Option<String>,
    /// All the tiles were written from.
    pub(crate) read: ScopeSet,
}

pub(crate) struct Tiles;

impl Tiles {
    /// Puts tiles in `thread`, for the turn `turn` of `person` that `standing`
    /// began, or they themselves, or changes ones that are there: all of
    /// them, or none.
    pub(crate) fn put(
        rows: &impl ScopedTx,
        thread: ThreadRef,
        (person, turn, standing): (PersonId, TurnId, Option<StandingId>),
        edits: &[TileEdit],
        read: &ScopeSet,
    ) -> Result<Put, Refusal> {
        let reach = Reach::of(rows, thread)?;
        let now = rows.now();
        let id = thread.to_string();
        let last: Option<TileRow> = rows.one(LAST_TILE, [("thread", Value::Text(&id))])?;
        let mut number = last.map_or(0, |last| last.number);
        let mut seq = threads::next(rows, thread)?;
        let mut names = BTreeMap::new();
        let mut tiles: Vec<(TileRow, bool)> = Vec::new();
        // Whoever is told why nothing was written has read what that was found in.
        let mut found_in = ScopeSet::new();
        for (at, edit) in edits.iter().enumerate() {
            let tile = match &edit.of {
                TileOf::Known { tile, base } => {
                    let Some(known) = reach.get(*tile) else {
                        return Ok(Put::Refused {
                            at,
                            why: NO_TILE,
                            read: found_in,
                        });
                    };
                    let whole = reach.whole(rows, *tile)?.ok_or(NO_TILE)?;
                    found_in.absorb(&whole.source_scopes);
                    if known.revision != *base {
                        return Ok(Put::Stale {
                            at,
                            tile: *tile,
                            revision: known.revision,
                            read: found_in,
                        });
                    }
                    if reach.is_dismissed(known) {
                        reach.found_in(rows, [*tile], &mut found_in)?;
                        return Ok(Put::Refused {
                            at,
                            why: DISMISSED,
                            read: found_in,
                        });
                    }
                    (whole, false)
                }
                TileOf::New { name } => {
                    let tile = TileId::mint(now.0, threads::random()?);
                    if let Some(name) = name {
                        names.insert(name.as_str(), tile);
                    }
                    number += 1;
                    let new = TileRow {
                        id: tile,
                        thread,
                        number,
                        seq,
                        person,
                        turn,
                        standing,
                        kind: String::new(),
                        title: String::new(),
                        text: String::new(),
                        mark: Mark::Open,
                        asks: Asks::None,
                        choices: Vec::new(),
                        inside: None,
                        follows: Vec::new(),
                        params: None,
                        answer: None,
                        dismissed_at: None,
                        closed_at: None,
                        revision: 1,
                        source_scopes: ScopeSet::new(),
                        made_at: now,
                        changed_at: now,
                    };
                    seq = Seq(seq.0 + 1);
                    (new, true)
                }
            };
            tiles.push(tile);
        }
        for (at, edit) in edits.iter().enumerate() {
            let tile = &mut tiles[at].0;
            tile.source_scopes.absorb(read);
            tile.is_changed_from(standing);
            if let Err(why) = edited(tile, edit, &names, now) {
                return Ok(Put::Refused {
                    at,
                    why,
                    read: found_in,
                });
            }
        }
        if let Some((at, why)) = unlinked(&reach, &tiles) {
            let (tile, _) = &tiles[at];
            let named = tile.follows.iter().chain(&tile.inside);
            reach.found_in(rows, named.copied(), &mut found_in)?;
            return Ok(Put::Refused {
                at,
                why,
                read: found_in,
            });
        }
        let mut done = Vec::new();
        for (tile, is_new) in &mut tiles {
            if *is_new {
                tile.write(rows, true)?;
                rows.signal(EVENTS);
                rows.signal(LISTED.within(rows.scope()));
            } else {
                tile.save(rows)?;
            }
            done.push(Written {
                tile: tile.id,
                key: reach
                    .get(tile.id)
                    .map_or_else(|| format!("T{}", tile.number), |it| reach.key(it)),
                revision: tile.revision,
            });
        }
        Ok(Put::Done(done))
    }

    /// Does `acts` on tiles of `thread`, for someone who reads it: all of
    /// them, or none. It gives nobody a right.
    pub(crate) fn act(
        rows: &impl ScopedTx,
        thread: ThreadRef,
        acts: &[Act],
    ) -> Result<Acted, Refusal> {
        let mut reach = Reach::of(rows, thread)?;
        let now = rows.now();
        let mut tiles: Vec<TileRow> = Vec::new();
        let mut said = Vec::new();
        for (at, act) in acts.iter().enumerate() {
            let id = match act {
                Act::Answer(of) => of.tile,
                Act::Change(of) => of.tile,
                Act::Dismiss(of) => of.tile,
            };
            if tiles.iter().any(|it| it.id == id) {
                return Err(TWICE);
            }
            let mut tile = reach.whole(rows, id)?.ok_or(NO_TILE)?;
            let stands = reach.get(id).ok_or(NO_TILE)?;
            if reach.stands(stands) != Mark::Open {
                return Err(CLOSED);
            }
            let key = reach.key(stands);
            let stale = Ok(Acted::Stale {
                at,
                revision: tile.revision,
            });
            match act {
                Act::Answer(answer) => {
                    if tile.question().as_ref() != Some(&answer.question) {
                        return stale;
                    }
                    if tile.answer.is_some() {
                        return Err(ANSWERED);
                    }
                    tile.answer = Some(answered(&tile, answer, now)?);
                    said.push(told_answer(&key, &tile));
                }
                Act::Change(change) => {
                    if tile.revision != change.base {
                        return stale;
                    }
                    tile.is_changed_from(None);
                    if changed(&mut tile, change)? {
                        said.push(told_change(&key, &tile, change));
                    }
                }
                Act::Dismiss(dismiss) => {
                    if tile.revision != dismiss.seen || reach.holds(id) != dismiss.holds {
                        return stale;
                    }
                    tile.dismissed_at = Some(now);
                    said.push((format!("Dismissed {key}"), quoted(&tile.title)));
                }
            }
            let place = reach.at[&id];
            reach.tiles[place].dismissed = tile.dismissed_at.is_some();
            tiles.push(tile);
        }
        let mut read = ScopeSet::new();
        for tile in &mut tiles {
            tile.save(rows)?;
            read.absorb(&tile.source_scopes);
        }
        Ok(Acted::Done(Done {
            tiles: tiles.iter().map(|it| (it.id, it.revision)).collect(),
            said: told(&said),
            read,
        }))
    }

    /// The tiles that were put in `thread` after `after`, in order.
    pub(crate) fn after(
        rows: &impl ScopedRead,
        thread: ThreadRef,
        after: Seq,
        limit: u64,
    ) -> Result<Vec<TileRow>, Refusal> {
        let thread = thread.to_string();
        let of = [
            ("thread", Value::Text(&thread)),
            ("after", integer(after.0)),
            ("limit", integer(limit)),
        ];
        Ok(rows.many(TILES_AFTER, of)?)
    }
}

/// Sets on `tile` what `edit` has, each of it whole.
fn edited(
    tile: &mut TileRow,
    edit: &TileEdit,
    names: &BTreeMap<&str, TileId>,
    now: WallTime,
) -> Result<(), Refusal> {
    let linked = |link: &TileLink| match link {
        TileLink::Tile(tile) => Ok(*tile),
        TileLink::New(name) => names.get(name.as_str()).copied().ok_or(ELSEWHERE),
    };
    let was = tile.question();
    let text = |of: &mut String, to: &Option<String>| {
        if let Some(to) = to {
            of.clone_from(to);
        }
    };
    text(&mut tile.kind, &edit.kind);
    text(&mut tile.title, &edit.title);
    text(&mut tile.text, &edit.text);
    tile.asks = edit.asks.unwrap_or(tile.asks);
    if let Some(choices) = &edit.choices {
        tile.choices.clone_from(choices);
    } else if !tile.asks.picks() {
        tile.choices.clear();
    }
    if tile.asks.picks() == tile.choices.is_empty() {
        return Err(NO_CHOICES);
    }
    if let Some(mark) = edit.mark {
        tile.mark = mark;
        tile.closed_at = match mark {
            Mark::Open => None,
            Mark::Done | Mark::Dropped => tile.closed_at.or(Some(now)),
        };
    }
    match &edit.inside {
        Inside::Keep => {}
        Inside::Clear => tile.inside = None,
        Inside::Set(link) => tile.inside = Some(linked(link)?),
    }
    if let Some(after) = &edit.after {
        tile.follows = after.iter().map(linked).collect::<Result<_, _>>()?;
    }
    if let Some(params) = &edit.params {
        tile.params = kept(params.value());
    }
    tile.asks_anew(was.as_deref());
    Ok(())
}

/// A tile's `params` as their text. Nothing is what an empty object says.
fn kept(params: &Json) -> Option<String> {
    let is_empty = params.as_object().is_some_and(json::Members::is_empty);
    (!is_empty).then(|| json::write(params))
}

/// The first of `tiles` that is linked to no tile of its thread, or to one
/// that was dismissed, or inside itself.
fn unlinked(reach: &Reach, tiles: &[(TileRow, bool)]) -> Option<(usize, Refusal)> {
    let written: BTreeMap<_, _> = tiles.iter().map(|(tile, _)| (tile.id, tile)).collect();
    // The thread of a tile, and what it is inside of, as this leaves it.
    let now = |id: TileId| {
        let written = written.get(&id).map(|it| (it.thread, it.inside));
        written.or_else(|| reach.get(id).map(|it| (it.thread, it.inside)))
    };
    let refused = tiles.iter().map(|(tile, _)| {
        let is_beside = |id: &TileId| {
            *id != tile.id && now(*id).is_some_and(|(thread, _)| thread == tile.thread)
        };
        if !tile.follows.iter().chain(&tile.inside).all(is_beside) {
            return Some(if tile.inside == Some(tile.id) {
                LOOPS
            } else {
                ELSEWHERE
            });
        }
        let inside = |id: TileId| now(id).and_then(|(_, inside)| inside);
        let mut outer = tile.inside;
        // No walk that ends is longer than there are tiles.
        for _ in 0..=reach.tiles.len() + tiles.len() {
            let id = outer?;
            if reach.get(id).is_some_and(|it| it.dismissed) {
                return Some(DISMISSED);
            }
            outer = inside(id);
        }
        Some(LOOPS)
    });
    (0..).zip(refused).find_map(|(at, why)| Some((at, why?)))
}

/// `answer`, if it is one to what `tile` asks.
fn answered(tile: &TileRow, answer: &Answer, at: WallTime) -> Result<Answered, Refusal> {
    let picked = answer
        .picked
        .iter()
        .flatten()
        .map(|at| usize::try_from(*at));
    let mut picked: Vec<usize> = picked.collect::<Result<_, _>>().map_err(|_| NO_ANSWER)?;
    let sent = picked.len();
    picked.sort_unstable();
    picked.dedup();
    let words = answer.words.as_deref().unwrap_or_default().trim();
    let most = match tile.asks {
        Asks::None | Asks::Words => 0,
        Asks::One => 1,
        Asks::Many => tile.choices.len(),
    };
    let is_there = picked.iter().all(|at| *at < tile.choices.len());
    let says = !picked.is_empty() || !words.is_empty();
    if sent != picked.len() || picked.len() > most || !is_there || !says {
        return Err(NO_ANSWER);
    }
    Ok(Answered {
        picked,
        words: words.to_owned(),
        at,
    })
}

/// Sets on `tile` what `change` has, and answers whether it is any of its
/// words.
fn changed(tile: &mut TileRow, change: &Change) -> Result<bool, Refusal> {
    let (was, set) = (tile.question(), &change.set);
    if let Some(title) = &set.title {
        if !is_line(title, MAX_TITLE_CHARS) {
            return Err(NO_CHANGE);
        }
        tile.title.clone_from(title);
    }
    if let Some(text) = &set.text {
        if !is_text(text) {
            return Err(NO_CHANGE);
        }
        tile.text.clone_from(text);
    }
    if let Some(text) = &set.params {
        tile.params = kept(params(text).ok_or(NO_CHANGE)?.value());
    }
    tile.asks_anew(was.as_deref());
    let says = set.title.is_some() || set.text.is_some();
    if says || set.params.is_some() {
        Ok(says)
    } else {
        Err(NO_CHANGE)
    }
}

/// The most of what was done an Aqua is told word for word, in bytes. Past
/// it, it is told of which tiles, and reads them itself.
const MAX_TOLD_BYTES: usize = 16 * 1024;

/// Words that are nobody's instruction: one line, in quotes.
fn quoted(text: &str) -> String {
    json::write(&text.into())
}

/// What was done, and what of it is in someone's words.
type Told = (String, String);

fn told_answer(key: &str, tile: &TileRow) -> Told {
    let mut words = tile
        .labels()
        .iter()
        .map(|it| quoted(it))
        .collect::<Vec<_>>();
    let said = tile.answer.iter().map(|it| it.words.as_str());
    words.extend(said.filter(|it| !it.is_empty()).map(quoted));
    let asked = quoted(&tile.title);
    (
        format!("Answered {key}"),
        format!("{asked}: {}", words.join(", ")),
    )
}

fn told_change(key: &str, tile: &TileRow, change: &Change) -> Told {
    let set = [("title", &change.set.title), ("text", &change.set.text)];
    let set = set.into_iter().filter_map(|(name, to)| {
        let to = quoted(to.as_deref()?);
        Some(format!("{name} {to}"))
    });
    let set: Vec<_> = set.collect();
    (
        format!("Changed {key}"),
        format!("at revision {} to {}", tile.revision + 1, set.join(", ")),
    )
}

/// All of `said` as one message, or none of nothing.
fn told(said: &[Told]) -> Option<String> {
    if said.is_empty() {
        return None;
    }
    let whole = said.iter().map(|(did, words)| format!("{did} {words}"));
    let whole = whole.collect::<Vec<_>>().join("\n");
    if whole.len() <= MAX_TOLD_BYTES {
        return Some(whole);
    }
    let short = said.iter().map(|(did, _)| did.as_str());
    let short = short.collect::<Vec<_>>().join("\n");
    Some(format!("{short}\nRead what they say with tile.list."))
}
