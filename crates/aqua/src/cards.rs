// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Thread cards: what a person's Aqua puts in a thread for its readers to
//! look at, answer and change. One carries no authority, and asks nobody
//! anything a card of the home's asks: those are Sanctum's alone.
//!
//! Whatever is written of cards at once is written whole or not at all, and
//! each card is written only by whoever read it as it stands.

use std::collections::BTreeMap;

use aqua_core::{
    Asks, CardEdit, CardLink, CardOf, Inside, MAX_TITLE_CHARS, Mark, Question, is_line, is_text,
    params,
};
use arca::{ScopedRead, ScopedTx, Value, WallTime};
use prima::digest::Digest;
use prima::json::{self, Value as Json};
use prima::{
    Class, PersonId, Reason, Refusal, ScopeSet, Seq, StandingId, ThreadCardId, ThreadRef, TurnId,
};

use crate::ops::card::{Act, Answer, Change};
use crate::tables::{
    ADD_CARD, Answered, CARD, CARD_CHANGED, CARDS_AFTER, CARDS_OF, CardRow, DAILY_CARDS, EVENTS,
    LAST_CARD, LISTED, SAVE_CARD, StandsRow, integer, json as written, maybe,
};
use crate::threads::{self, Threads};

pub(crate) const NO_CARD: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("thread_card_not_found"),
    "There is no such card.",
);
const CLOSED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("thread_card_closed"),
    "This card is closed.",
);
const ANSWERED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("thread_card_answered"),
    "This was answered already.",
);
const NO_ANSWER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_card_answer_invalid"),
    "This is no answer to what the card asks.",
);
const NO_CHANGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_card_change_invalid"),
    "A card does not hold this.",
);
const TWICE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_card_twice"),
    "Each act is on a card of its own.",
);
const DISMISSED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("thread_card_dismissed"),
    "Your person dismissed this card, or one it is inside.",
);
const NO_CHOICES: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_card_choices"),
    "A card that asks one or many has choices, and no other has.",
);
const ELSEWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_card_link"),
    "A card is inside, or after, another one of its own thread.",
);
const LOOPS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_card_loops"),
    "This would put the card inside itself.",
);

/// How far one day is from the next.
pub(crate) const DAY_MS: u64 = 24 * 60 * 60 * 1_000;

/// `day`, as days since 1970, the way a card's key and a Daily thread say it.
pub(crate) fn dated(day: u64) -> String {
    let mut written = opus::utc(day.saturating_mul(DAY_MS));
    written.truncate("2026-12-05".len());
    written
}

impl CardRow {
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
                ("card_id", Value::Text(&id)),
                ("thread_id", Value::Text(&thread)),
                ("number", integer(self.number)),
                ("seq", integer(self.seq.0)),
                ("person_id", Value::Text(&person)),
                ("turn_id", Value::Text(&turn)),
                ("made_at", integer(self.made_at.0)),
            ];
            rows.run(ADD_CARD, joined::<18, 7, 25>(&set, &made))?;
        } else {
            let of = [("card", Value::Text(&id))];
            rows.run(SAVE_CARD, joined::<18, 1, 19>(&set, &of))?;
        }
        rows.signal(CARD_CHANGED);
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

/// Every card a canvas of a thread reaches, and how each stands: those of the
/// thread, and of a Daily one those of the days before it as well.
pub(crate) struct Reach {
    /// In the order they were put there.
    cards: Vec<StandsRow>,
    at: BTreeMap<ThreadCardId, usize>,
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
        let cards = match day {
            Some(day) => rows.many(DAILY_CARDS, [("day", integer(day))])?,
            None => rows.many(CARDS_OF, [("thread", Value::Text(&id))])?,
        };
        Ok(Self::new(cards, day))
    }

    pub(crate) fn new(cards: Vec<StandsRow>, day: Option<u64>) -> Self {
        let at = cards.iter().enumerate().map(|(at, card)| (card.id, at));
        Self {
            at: at.collect(),
            cards,
            day,
        }
    }

    /// Each card with its place among them.
    pub(crate) fn iter(&self) -> impl Iterator<Item = (usize, &StandsRow)> {
        self.cards.iter().enumerate()
    }

    pub(crate) fn get(&self, card: ThreadCardId) -> Option<&StandsRow> {
        self.at.get(&card).map(|at| &self.cards[*at])
    }

    /// The cards `card` is inside of, from the nearest out. What was written
    /// holds no loop.
    fn around(&self, card: &StandsRow) -> impl Iterator<Item = &StandsRow> {
        let first = card.inside.and_then(|it| self.get(it));
        std::iter::successors(first, |it| it.inside.and_then(|it| self.get(it)))
    }

    /// Whether `card` is inside `outer`, however deep.
    pub(crate) fn is_inside(&self, card: &StandsRow, outer: ThreadCardId) -> bool {
        self.around(card).any(|it| it.id == outer)
    }

    /// Which cards stand inside `card`, however deep, each at its revision,
    /// in 16 hexadecimal digits: another once any of them is another, comes
    /// or goes. A dismissal drops them all, so it names them.
    pub(crate) fn holds(&self, card: ThreadCardId) -> String {
        let inside = self.cards.iter().filter(|it| self.is_inside(it, card));
        let said: String = inside
            .map(|it| format!("{}:{}\n", it.id, it.revision))
            .collect();
        let mut digest = Digest::of(said.as_bytes()).hex();
        digest.truncate(16);
        digest
    }

    /// Whether it was dismissed, or a card it is inside of was.
    pub(crate) fn is_dismissed(&self, card: &StandsRow) -> bool {
        card.dismissed || self.around(card).any(|it| it.dismissed)
    }

    /// How it stands: as it was marked, or dropped once it was dismissed.
    pub(crate) fn stands(&self, card: &StandsRow) -> Mark {
        if self.is_dismissed(card) {
            Mark::Dropped
        } else {
            card.mark
        }
    }

    /// Whether it waits for its person.
    pub(crate) fn waits(&self, card: &StandsRow) -> bool {
        card.asks && self.stands(card) == Mark::Open
    }

    /// Of every card that holds a task, however deep: how many of them are
    /// done, and how many there are. One that was dropped is none.
    pub(crate) fn tasks(&self) -> BTreeMap<ThreadCardId, (u64, u64)> {
        let mut held = BTreeMap::new();
        for card in self.cards.iter().filter(|card| card.is_task) {
            let stands = self.stands(card);
            if stands == Mark::Dropped {
                continue;
            }
            for outer in self.around(card) {
                let (done, of) = held.entry(outer.id).or_insert((0, 0));
                *done += u64::from(stands == Mark::Done);
                *of += 1;
            }
        }
        held
    }

    /// What the card is called by: its number, and of another day than this
    /// one's that day as well.
    pub(crate) fn key(&self, card: &StandsRow) -> String {
        match card.day.filter(|day| Some(*day) != self.day) {
            Some(day) => format!("{}/C{}", dated(day), card.number),
            None => format!("C{}", card.number),
        }
    }

    /// The whole of a card this reaches.
    pub(crate) fn whole(
        &self,
        rows: &impl ScopedRead,
        card: ThreadCardId,
    ) -> Result<Option<CardRow>, Refusal> {
        if self.get(card).is_none() {
            return Ok(None);
        }
        let id = card.to_string();
        Ok(rows.one(CARD, [("card", Value::Text(&id))])?)
    }
}

/// A card as it is after it was written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Written {
    pub(crate) card: ThreadCardId,
    pub(crate) key: String,
    pub(crate) revision: u64,
}

/// What putting cards came to.
#[derive(Debug, PartialEq)]
pub(crate) enum Put {
    /// Each, in the order of its entry.
    Done(Vec<Written>),
    /// The entry at `at` is of a card that is at another revision than it
    /// was read at, and nothing was written.
    Stale {
        at: usize,
        card: ThreadCardId,
        revision: u64,
    },
    /// The entry at `at` cannot be written, and nothing was.
    Refused { at: usize, why: Refusal },
}

/// What acting on cards came to.
pub(crate) enum Acted {
    Done(Done),
    /// The act at `at` was on a card, or on a question, that is another by
    /// now, and nothing was done.
    Stale {
        at: usize,
        revision: u64,
    },
}

pub(crate) struct Done {
    /// Each, in the order of its act.
    pub(crate) cards: Vec<(ThreadCardId, u64)>,
    /// What an Aqua is told of it. None where only the `params` of the cards
    /// changed.
    pub(crate) said: Option<String>,
    /// All the cards were written from.
    pub(crate) read: ScopeSet,
}

pub(crate) struct Cards;

impl Cards {
    /// Puts cards in `thread`, for the turn `turn` of `person` that `standing`
    /// began, or they themselves, or changes ones that are there: all of
    /// them, or none.
    pub(crate) fn put(
        rows: &impl ScopedTx,
        thread: ThreadRef,
        (person, turn, standing): (PersonId, TurnId, Option<StandingId>),
        edits: &[CardEdit],
        read: &ScopeSet,
    ) -> Result<Put, Refusal> {
        let reach = Reach::of(rows, thread)?;
        let now = rows.now();
        let id = thread.to_string();
        let last: Option<CardRow> = rows.one(LAST_CARD, [("thread", Value::Text(&id))])?;
        let mut number = last.map_or(0, |last| last.number);
        let mut seq = threads::next(rows, thread)?;
        let mut names = BTreeMap::new();
        let mut cards: Vec<(CardRow, bool)> = Vec::new();
        for (at, edit) in edits.iter().enumerate() {
            let card = match &edit.of {
                CardOf::Known { card, base } => {
                    let Some(known) = reach.get(*card) else {
                        return Ok(Put::Refused { at, why: NO_CARD });
                    };
                    if known.revision != *base {
                        return Ok(Put::Stale {
                            at,
                            card: *card,
                            revision: known.revision,
                        });
                    }
                    if reach.is_dismissed(known) {
                        return Ok(Put::Refused { at, why: DISMISSED });
                    }
                    (reach.whole(rows, *card)?.ok_or(NO_CARD)?, false)
                }
                CardOf::New { name } => {
                    let card = ThreadCardId::mint(now.0, threads::random()?);
                    if let Some(name) = name {
                        names.insert(name.as_str(), card);
                    }
                    number += 1;
                    let new = CardRow {
                        id: card,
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
            cards.push(card);
        }
        for (at, edit) in edits.iter().enumerate() {
            let card = &mut cards[at].0;
            card.source_scopes.absorb(read);
            card.is_changed_from(standing);
            if let Err(why) = edited(card, edit, &names, now) {
                return Ok(Put::Refused { at, why });
            }
        }
        if let Some((at, why)) = unlinked(&reach, &cards) {
            return Ok(Put::Refused { at, why });
        }
        let mut done = Vec::new();
        for (card, is_new) in &mut cards {
            if *is_new {
                card.write(rows, true)?;
                rows.signal(EVENTS);
                rows.signal(LISTED.within(rows.scope()));
            } else {
                card.save(rows)?;
            }
            done.push(Written {
                card: card.id,
                key: reach
                    .get(card.id)
                    .map_or_else(|| format!("C{}", card.number), |it| reach.key(it)),
                revision: card.revision,
            });
        }
        Ok(Put::Done(done))
    }

    /// Does `acts` on cards of `thread`, for someone who reads it: all of
    /// them, or none. It gives nobody a right.
    pub(crate) fn act(
        rows: &impl ScopedTx,
        thread: ThreadRef,
        acts: &[Act],
    ) -> Result<Acted, Refusal> {
        let mut reach = Reach::of(rows, thread)?;
        let now = rows.now();
        let mut cards: Vec<CardRow> = Vec::new();
        let mut said = Vec::new();
        for (at, act) in acts.iter().enumerate() {
            let id = match act {
                Act::Answer(of) => of.card,
                Act::Change(of) => of.card,
                Act::Dismiss(of) => of.card,
            };
            if cards.iter().any(|it| it.id == id) {
                return Err(TWICE);
            }
            let mut card = reach.whole(rows, id)?.ok_or(NO_CARD)?;
            let stands = reach.get(id).ok_or(NO_CARD)?;
            if reach.stands(stands) != Mark::Open {
                return Err(CLOSED);
            }
            let key = reach.key(stands);
            let stale = Ok(Acted::Stale {
                at,
                revision: card.revision,
            });
            match act {
                Act::Answer(answer) => {
                    if card.question().as_ref() != Some(&answer.question) {
                        return stale;
                    }
                    if card.answer.is_some() {
                        return Err(ANSWERED);
                    }
                    card.answer = Some(answered(&card, answer, now)?);
                    said.push(told_answer(&key, &card));
                }
                Act::Change(change) => {
                    if card.revision != change.base {
                        return stale;
                    }
                    card.is_changed_from(None);
                    if changed(&mut card, change)? {
                        said.push(told_change(&key, &card, change));
                    }
                }
                Act::Dismiss(dismiss) => {
                    if card.revision != dismiss.seen || reach.holds(id) != dismiss.holds {
                        return stale;
                    }
                    card.dismissed_at = Some(now);
                    said.push((format!("Dismissed {key}"), quoted(&card.title)));
                }
            }
            let place = reach.at[&id];
            reach.cards[place].dismissed = card.dismissed_at.is_some();
            cards.push(card);
        }
        let mut read = ScopeSet::new();
        for card in &mut cards {
            card.save(rows)?;
            read.absorb(&card.source_scopes);
        }
        Ok(Acted::Done(Done {
            cards: cards.iter().map(|it| (it.id, it.revision)).collect(),
            said: told(&said),
            read,
        }))
    }

    /// The cards that were put in `thread` after `after`, in order.
    pub(crate) fn after(
        rows: &impl ScopedRead,
        thread: ThreadRef,
        after: Seq,
        limit: u64,
    ) -> Result<Vec<CardRow>, Refusal> {
        let thread = thread.to_string();
        let of = [
            ("thread", Value::Text(&thread)),
            ("after", integer(after.0)),
            ("limit", integer(limit)),
        ];
        Ok(rows.many(CARDS_AFTER, of)?)
    }
}

/// Sets on `card` what `edit` has, each of it whole.
fn edited(
    card: &mut CardRow,
    edit: &CardEdit,
    names: &BTreeMap<&str, ThreadCardId>,
    now: WallTime,
) -> Result<(), Refusal> {
    let linked = |link: &CardLink| match link {
        CardLink::Card(card) => Ok(*card),
        CardLink::New(name) => names.get(name.as_str()).copied().ok_or(ELSEWHERE),
    };
    let was = card.question();
    let text = |of: &mut String, to: &Option<String>| {
        if let Some(to) = to {
            of.clone_from(to);
        }
    };
    text(&mut card.kind, &edit.kind);
    text(&mut card.title, &edit.title);
    text(&mut card.text, &edit.text);
    card.asks = edit.asks.unwrap_or(card.asks);
    if let Some(choices) = &edit.choices {
        card.choices.clone_from(choices);
    } else if !card.asks.picks() {
        card.choices.clear();
    }
    if card.asks.picks() == card.choices.is_empty() {
        return Err(NO_CHOICES);
    }
    if let Some(mark) = edit.mark {
        card.mark = mark;
        card.closed_at = match mark {
            Mark::Open => None,
            Mark::Done | Mark::Dropped => card.closed_at.or(Some(now)),
        };
    }
    match &edit.inside {
        Inside::Keep => {}
        Inside::Clear => card.inside = None,
        Inside::Set(link) => card.inside = Some(linked(link)?),
    }
    if let Some(after) = &edit.after {
        card.follows = after.iter().map(linked).collect::<Result<_, _>>()?;
    }
    if let Some(params) = &edit.params {
        card.params = kept(params.value());
    }
    card.asks_anew(was.as_deref());
    Ok(())
}

/// A card's `params` as their text. Nothing is what an empty object says.
fn kept(params: &Json) -> Option<String> {
    let is_empty = params.as_object().is_some_and(json::Members::is_empty);
    (!is_empty).then(|| json::write(params))
}

/// The first of `cards` that is linked to no card of its thread, or to one
/// that was dismissed, or inside itself.
fn unlinked(reach: &Reach, cards: &[(CardRow, bool)]) -> Option<(usize, Refusal)> {
    let written: BTreeMap<_, _> = cards.iter().map(|(card, _)| (card.id, card)).collect();
    // The thread of a card, and what it is inside of, as this leaves it.
    let now = |id: ThreadCardId| {
        let written = written.get(&id).map(|it| (it.thread, it.inside));
        written.or_else(|| reach.get(id).map(|it| (it.thread, it.inside)))
    };
    let refused = cards.iter().map(|(card, _)| {
        let is_beside = |id: &ThreadCardId| {
            *id != card.id && now(*id).is_some_and(|(thread, _)| thread == card.thread)
        };
        if !card.follows.iter().chain(&card.inside).all(is_beside) {
            return Some(if card.inside == Some(card.id) {
                LOOPS
            } else {
                ELSEWHERE
            });
        }
        let inside = |id: ThreadCardId| now(id).and_then(|(_, inside)| inside);
        let mut outer = card.inside;
        // No walk that ends is longer than there are cards.
        for _ in 0..=reach.cards.len() + cards.len() {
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

/// `answer`, if it is one to what `card` asks.
fn answered(card: &CardRow, answer: &Answer, at: WallTime) -> Result<Answered, Refusal> {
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
    let most = match card.asks {
        Asks::None | Asks::Words => 0,
        Asks::One => 1,
        Asks::Many => card.choices.len(),
    };
    let is_there = picked.iter().all(|at| *at < card.choices.len());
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

/// Sets on `card` what `change` has, and answers whether it is any of its
/// words.
fn changed(card: &mut CardRow, change: &Change) -> Result<bool, Refusal> {
    let (was, set) = (card.question(), &change.set);
    if let Some(title) = &set.title {
        if !is_line(title, MAX_TITLE_CHARS) {
            return Err(NO_CHANGE);
        }
        card.title.clone_from(title);
    }
    if let Some(text) = &set.text {
        if !is_text(text) {
            return Err(NO_CHANGE);
        }
        card.text.clone_from(text);
    }
    if let Some(text) = &set.params {
        card.params = kept(params(text).ok_or(NO_CHANGE)?.value());
    }
    card.asks_anew(was.as_deref());
    let says = set.title.is_some() || set.text.is_some();
    if says || set.params.is_some() {
        Ok(says)
    } else {
        Err(NO_CHANGE)
    }
}

/// The most of what was done an Aqua is told word for word, in bytes. Past
/// it, it is told of which cards, and reads them itself.
const MAX_TOLD_BYTES: usize = 16 * 1024;

/// Words that are nobody's instruction: one line, in quotes.
fn quoted(text: &str) -> String {
    json::write(&text.into())
}

/// What was done, and what of it is in someone's words.
type Told = (String, String);

fn told_answer(key: &str, card: &CardRow) -> Told {
    let mut words = card
        .labels()
        .iter()
        .map(|it| quoted(it))
        .collect::<Vec<_>>();
    let said = card.answer.iter().map(|it| it.words.as_str());
    words.extend(said.filter(|it| !it.is_empty()).map(quoted));
    let asked = quoted(&card.title);
    (
        format!("Answered {key}"),
        format!("{asked}: {}", words.join(", ")),
    )
}

fn told_change(key: &str, card: &CardRow, change: &Change) -> Told {
    let set = [("title", &change.set.title), ("text", &change.set.text)];
    let set = set.into_iter().filter_map(|(name, to)| {
        let to = quoted(to.as_deref()?);
        Some(format!("{name} {to}"))
    });
    let set: Vec<_> = set.collect();
    (
        format!("Changed {key}"),
        format!("at revision {} to {}", card.revision + 1, set.join(", ")),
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
    Some(format!("{short}\nRead what they say with card.list."))
}
