// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is new at each home: the notice that somebody wrote, and the number at
//! the app's icon.
//!
//! The host hears of it from every home by itself, and no page does: a page can
//! neither raise a notice nor word one. **It says who wrote and never what.**
//! Each is one of a few sentences that are written here (`Told`), and the one
//! thing of a home's in it is a name, which is one that an account can hold or
//! none. So whatever a home says, no sentence of its own is ever shown.
//!
//! One notice stands for a home, the newest in the place of the one before, and
//! a home is told of again after a while at the earliest. So are they called
//! again for what a home asks.

use std::collections::BTreeMap;

use prima::identity::directory::Name;
use prima::identity::grammar::Home;
use prima::json::{Value, object};
use prima::op::Lane;
use prima::{PersonId, ThreadRef};

use super::{Act, Calls, Enrolled, Errands, Homes};
use crate::bridge::{Beside, Whereabouts};
use crate::outside::{Millis, Now, Steady};
use crate::refusals::Fault;
use crate::sync::frame::Answer;
use crate::sync::{self, Owner, Reading};
use crate::wire::Raw;

const CHANGES: &str = "thread.changes";
const UNREAD: &str = "thread.unread";
pub(super) const EVENTS: &str = "thread.events";
const EVERYONE: &str = "shared_thread.everyone";

/// Whose the reading is of what tells that something may be new, and that of
/// the last thing that is. They count down from the last number there is, which
/// nothing else of the host's own comes to.
pub(super) const CHANGES_OWNER: Owner = Owner::Host(u64::MAX);
pub(super) const LAST_OWNER: Owner = Owner::Host(u64::MAX - 1);

/// How long a home is not asked again what is new there, and how long where it
/// did not say.
const AGAIN_MS: Millis = 1_000;
const LATER_MS: Millis = 30_000;
/// How long after one notice the next of the same home comes at the earliest.
const QUIET_MS: Millis = 30_000;
/// How long a notice waits for the name of who wrote.
const WHO_MS: Millis = 5_000;
/// How many readings are given up in a session that had no answer for that long.
/// The next are waited for: each of them has one of the places for a call that a
/// home has on its line (`sync::MAX_CALLS`), until it is answered after all.
pub(super) const GIVES_UP: usize = 3;
/// How many pages of what is new are read, each of 500 threads at the most.
const MAX_PAGES: usize = 4;
/// The most that the icon says.
const MOST: usize = 99;

/// What a notice says. There is no other.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Told {
    /// Somebody wrote in a thread that they share, which need not be to them.
    Wrote(Option<Name>),
    /// Somebody's Aqua did.
    AquaWrote(Option<Name>),
    /// Somebody added a tile to one, or their Aqua did. A tile stands among the
    /// messages of its thread, which is where the notice leads.
    Added(Option<Name>),
    AquaAdded(Option<Name>),
    /// Something is there in a thread of their own: their Aqua, or one of their
    /// crew, has done what was asked.
    Answer,
    /// So many threads have something new.
    Several(usize),
}

impl Told {
    fn says(&self) -> String {
        match self {
            Self::Wrote(Some(name)) => format!("@{name} sent a message."),
            Self::AquaWrote(Some(name)) => format!("@{name}’s Aqua sent a message."),
            Self::Wrote(None) | Self::AquaWrote(None) | Self::Answer => "New message.".to_owned(),
            Self::Added(Some(name)) => format!("@{name} added a tile."),
            Self::AquaAdded(Some(name)) => format!("@{name}’s Aqua added a tile."),
            Self::Added(None) | Self::AquaAdded(None) => "New tile in a thread.".to_owned(),
            Self::Several(threads) => format!("New in {threads} threads."),
        }
    }
}

/// Who did the last thing in a thread, and what it was.
#[derive(Debug, Clone, Copy)]
struct Last {
    person: PersonId,
    told: fn(Option<Name>) -> Told,
}

impl Last {
    /// What an item of `thread.events` says of it. None where that is the
    /// home's own doing, or does not read.
    fn read(item: &Value) -> Option<Self> {
        let [(kind, what)] = one_of(item)?;
        let [(whose, person)] = one_of(what.get("author")?)?;
        let told: fn(_) -> _ = match (kind, whose) {
            ("message", "person") => Told::Wrote,
            ("tile", "person") => Told::Added,
            ("message", "aqua") => Told::AquaWrote,
            ("tile", "aqua") => Told::AquaAdded,
            _ => return None,
        };
        let person = PersonId::parse(person.as_text()?).ok()?;
        Some(Self { person, told })
    }
}

/// The one member of an object that has one.
fn one_of(value: &Value) -> Option<[(&str, &Value); 1]> {
    let members = value.as_object()?;
    let (name, value) = members.iter().next().filter(|_| members.len() == 1)?;
    Some([(name, value)])
}

/// The thread that its person is to be told of, while it is asked who did the
/// last thing there.
struct Asks {
    thread: ThreadRef,
    /// The place of that.
    seq: u64,
    /// Until when that is waited for.
    until: Steady,
    last: Option<Last>,
}

/// A reading of what is new, as far as it has come.
#[derive(Default)]
struct Pages {
    threads: BTreeMap<ThreadRef, u64>,
    count: usize,
    /// Until when the next page is waited for, where there is a reason to read
    /// it all again.
    until: Steady,
}

/// What the host has of what is new at one home.
#[derive(Default)]
pub(super) struct News {
    /// The threads that have something their person has not seen, and did not
    /// put away, with the place of the last of it.
    threads: BTreeMap<ThreadRef, u64>,
    /// How far they were told of each of these, or need not be.
    told: BTreeMap<ThreadRef, u64>,
    /// Whether that was read since this home is here. What is new by then is
    /// counted and not told: its person just opened the app, or added it.
    is_known: bool,
    /// It may be another than what was read last.
    is_heard: bool,
    /// Before when it is not read again.
    reads_at: Steady,
    reading: Option<Pages>,
    /// How many readings of this session were given up.
    given_up: usize,
    asks: Option<Asks>,
    /// Something is to be told once that is due.
    waits: bool,
    /// Before when nothing is told of this home again.
    tells_at: Steady,
    /// Where a press on the notice that stands leads, where one stands: to a
    /// thread, or to the home alone.
    stands: Option<Option<ThreadRef>>,
}

impl News {
    /// The session is over, and what was asked in it with that: nobody is told
    /// of what is not known yet.
    pub(super) fn session_over(&mut self) {
        (self.reading, self.asks, self.given_up) = (None, None, 0);
    }

    /// When it is read again, where it may be another than what was read.
    fn reads_next(&self) -> Option<Steady> {
        let at = match &self.reading {
            None => self.reads_at,
            Some(_) if self.given_up == GIVES_UP => return None,
            Some(reading) => self.reads_at.max(reading.until),
        };
        self.is_heard.then_some(at)
    }

    /// The threads with something that their person was not told of.
    fn untold(&self) -> Vec<Place> {
        let is_new = |(thread, seq): &(&ThreadRef, &u64)| {
            self.told.get(thread).is_none_or(|told| told < seq)
        };
        let new = self.threads.iter().filter(is_new);
        new.map(|(thread, seq)| (*thread, *seq)).collect()
    }

    /// When something is to be done, if nothing happens before.
    pub(super) fn due(&self) -> impl Iterator<Item = Steady> {
        let reads = self.reads_next();
        let asks = self.asks.as_ref().map(|it| it.until);
        let tells = self.waits.then_some(self.tells_at);
        [reads, asks, tells].into_iter().flatten()
    }
}

/// A thread, and the place of something in it.
type Place = (ThreadRef, u64);

/// What a page of `thread.unread` names, but for what its person put away, and
/// the last thread of it where another page follows.
fn page(answer: &Raw) -> Option<(Vec<Place>, Option<ThreadRef>)> {
    let answer = answer.value();
    let page = answer.get("unread")?;
    let row = |it: &Value| {
        let thread = ThreadRef::parse(it.get("thread")?.as_text()?).ok()?;
        let (seq, archived) = (it.get("seq")?, it.get("archived")?);
        Some((thread, seq.as_integer()?, archived.as_bool()?))
    };
    let rows: Option<Vec<_>> = page.get("threads")?.as_list()?.iter().map(row).collect();
    let rows = rows?;
    let more = page.get("more")?.as_bool()?;
    let last = rows.last().map(|(thread, ..)| *thread).filter(|_| more);
    let new = rows.into_iter().filter(|(.., archived)| !archived);
    Some((new.map(|(thread, seq, _)| (thread, seq)).collect(), last))
}

/// The id before `person`'s, in the order that `shared_thread.everyone` has
/// them: a page after that one begins with them. None where that is no id.
fn before(person: PersonId) -> Option<String> {
    let id = person.to_string();
    let (kind, uuid) = id.split_once('_')?;
    let number = u128::from_str_radix(&uuid.replace('-', ""), 16).ok()?;
    let hex = format!("{:032x}", number.checked_sub(1)?);
    let parts = [
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..],
    ];
    let id = format!("{kind}_{}", parts.join("-"));
    PersonId::parse(&id).ok().map(|_| id)
}

/// The name that `answer` says `person` holds, where it is one.
fn name_of(answer: &Raw, person: PersonId) -> Option<Name> {
    let (answer, id) = (answer.value(), person.to_string());
    let people = answer.get("everyone")?.get("people")?.as_list()?;
    let is_their = |it: &&Value| it.get("person").and_then(Value::as_text) == Some(&*id);
    Name::parse(people.iter().find(is_their)?.get("name")?.as_text()?)
}

impl Homes {
    /// Whether their person is told of what is new, and the icon says it.
    pub fn gives_notices(&self) -> bool {
        !self.kept.hushed
    }

    /// Whether its person is here, or pressed their way here. It decides what they
    /// need not be told of: what they have before them. Once they went no window of
    /// this app's is in front.
    pub fn attended(&mut self, is: bool, now: Now) -> Vec<Act> {
        self.is_attended = is;
        // Whoever comes has before them what asks. They are called anew for what
        // does once they went.
        if is {
            self.calls_later = false;
            self.callers.clear();
            return Vec::new();
        }
        self.came = None;
        self.called
            .take_if(|it| matches!(it, Calls::SignedIn | Calls::LetIn));
        self.is_left(now)
    }

    /// The surface's own window has the keyboard no more. Whether its person is at
    /// another of this app's then, or went, is told next.
    pub fn is_left(&mut self, now: Now) -> Vec<Act> {
        let told = self.surface.has_front(false, now.steady);
        self.surface_hears(told)
    }

    /// The keyboard is with a window of this app's: with the surface's own, or not.
    pub fn is_come(&mut self, is_at_surface: bool, now: Now) -> Vec<Act> {
        let mut acts = self.attended(true, now);
        let told = self.surface.has_front(is_at_surface, now.steady);
        acts.extend(self.surface_hears(told));
        self.is_told(now, &mut acts);
        acts
    }

    /// Whether `it` is another home than the one that is shown and has something
    /// new. No application says that of a home beside its own, so the host does,
    /// wherever it says that a card waits there. A notice may be gone by then,
    /// or its person wants none.
    pub(super) fn is_new_beside(&self, it: &Enrolled) -> bool {
        self.shown() != Some(&it.home) && !it.news.threads.is_empty()
    }

    /// Follows what may be new at a home, in the session that begins there.
    pub(super) fn follows_news(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let lane = self
            .catalog
            .stream(CHANGES)
            .map_or(Lane::Bulk, |it| it.lane);
        let enrolled = &mut self.homes[at];
        // What is being read goes on, and what is new by now is read after it.
        enrolled.news.asks = None;
        let mut out = enrolled.sync.unsub(CHANGES_OWNER);
        out.extend(enrolled.sync.unsub(LAST_OWNER));
        let reading = Reading {
            stream: CHANGES.to_owned(),
            args: Raw::of(&object([])),
            cursor: None,
            credit: 1,
        };
        out.extend(enrolled.sync.sub(CHANGES_OWNER, lane, reading));
        self.synced(home, out, now, acts);
    }

    /// The home says that something may be new there, as it does as the stream
    /// begins, and that this is all it has to say for now.
    pub(super) fn news(&mut self, home: &Home, said: &Raw, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        enrolled.news.is_heard |= said.value().get("item").is_some();
        let out = enrolled.sync.credit(CHANGES_OWNER, 1);
        self.synced(home, out, now, acts);
        self.reads_news(home, now, acts);
    }

    /// What tells of it ended. It begins again where the session goes on: the
    /// home only lost its place, or is on another catalog for now. Otherwise it
    /// does with the next one.
    pub(super) fn news_ended(&mut self, home: &Home, reason: &str, now: Now, acts: &mut Vec<Act>) {
        let goes_on = [
            sync::GAP,
            sync::ACTIVATION_CHANGED,
            Fault::CatalogMismatch.reason(),
        ];
        if goes_on.contains(&reason) {
            self.follows_news(home, now, acts);
        }
    }

    /// Reads what is new, where it may be another and is read no more, or was not
    /// answered for a while: nobody hears what that one comes to.
    fn reads_news(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        let news = &mut enrolled.news;
        if news.reads_next().is_none_or(|at| now.steady < at) {
            return;
        }
        if news.reading.is_some() {
            news.given_up += 1;
            let is_it = |(errand, _): &mut (Errands, _)| matches!(errand, Errands::Unread);
            for (number, _) in enrolled.errands.extract_if(.., |_, it| is_it(it)) {
                enrolled.sync.take_back(Owner::Host(number));
            }
        }
        (news.is_heard, news.reads_at) = (false, now.steady + AGAIN_MS);
        self.reads_page(home, Pages::default(), object([]), now, acts);
    }

    /// Reads the next page after those of `pages`.
    fn reads_page(
        &mut self,
        home: &Home,
        pages: Pages,
        args: Value,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if let Some(at) = self.at(home) {
            let until = now.steady + LATER_MS;
            self.homes[at].news.reading = Some(Pages { until, ..pages });
        }
        let call = self.fresh(UNREAD, Raw::of(&args));
        self.run(home, Errands::Unread, call, now, acts);
    }

    /// A page of it came.
    pub(super) fn took_unread(
        &mut self,
        home: &Home,
        answer: Answer,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        let news = &mut self.homes[at].news;
        let Some(mut pages) = news.reading.take() else {
            return;
        };
        let Some((new, more)) = answer.ok().as_ref().and_then(page) else {
            (news.is_heard, news.reads_at) = (true, now.steady + LATER_MS);
            return;
        };
        pages.threads.extend(new);
        pages.count += 1;
        if let Some(last) = more.filter(|_| pages.count < MAX_PAGES) {
            let after = object([("after", last.to_string().as_str().into())]);
            return self.reads_page(home, pages, after, now, acts);
        }
        news.threads = pages.threads;
        news.told
            .retain(|thread, _| news.threads.contains_key(thread));
        if !std::mem::replace(&mut news.is_known, true) {
            news.told.clone_from(&news.threads);
        }
        // What the notice is of was seen, here or elsewhere.
        let is_seen = match news.stands {
            Some(Some(thread)) => !news.threads.contains_key(&thread),
            Some(None) => news.threads.is_empty(),
            None => false,
        };
        if is_seen {
            self.takes_back(at, acts);
        }
        self.counts(acts);
        self.tells_news(home, now, acts);
        self.reads_news(home, now, acts);
    }

    /// Tells of what is new at a home, or asks first who did it.
    fn tells_news(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let (tells, is_open) = (self.gives_notices(), self.stands.is_open());
        let before_them = self.before_them(home);
        let news = &mut self.homes[at].news;
        news.waits = false;
        if !tells {
            news.told.clone_from(&news.threads);
        }
        for thread in before_them {
            if let Some(seq) = news.threads.get(&thread) {
                news.told.insert(thread, *seq);
            }
        }
        // Of what comes as the device is locked they are told once it is not.
        let new = news.untold();
        if new.is_empty() || !is_open || news.asks.is_some() {
            return;
        }
        if now.steady < news.tells_at {
            news.waits = true;
            return;
        }
        match new[..] {
            [(thread @ ThreadRef::Own(_), _)] => {
                self.told_of(at, Some(thread), &Told::Answer, now, acts);
            }
            [it] => self.asks_who(home, it, now.steady + WHO_MS, now, acts),
            _ => self.told_of(at, None, &Told::Several(new.len()), now, acts),
        }
    }

    /// The threads of `home` whose page its person has before them: nobody is
    /// told of what they see come.
    fn before_them(&self, home: &Home) -> Vec<ThreadRef> {
        let realm = self
            .realm()
            .filter(|it| self.is_attended && it.home == *home);
        realm.map_or_else(Vec::new, |it| it.reads.values().copied().collect())
    }

    /// Reads the last thing of a thread, of which its author alone is kept. It is
    /// waited for `until` then.
    fn asks_who(
        &mut self,
        home: &Home,
        (thread, seq): Place,
        until: Steady,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        let lane = self.catalog.stream(EVENTS).map_or(Lane::Bulk, |it| it.lane);
        let enrolled = &mut self.homes[at];
        enrolled.news.asks = Some(Asks {
            thread,
            seq,
            until,
            last: None,
        });
        let reading = Reading {
            stream: EVENTS.to_owned(),
            args: Raw::of(&object([("thread", thread.to_string().as_str().into())])),
            cursor: seq.checked_sub(1),
            credit: 1,
        };
        let out = enrolled.sync.sub(LAST_OWNER, lane, reading);
        self.synced(home, out, now, acts);
    }

    /// That came, or it does not: the name of whoever did it is asked next.
    pub(super) fn took_last(
        &mut self,
        home: &Home,
        item: Option<(u64, &Raw)>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        let out = enrolled.sync.unsub(LAST_OWNER);
        let last = enrolled.news.asks.as_mut().and_then(|asks| {
            let (_, item) = item.filter(|(seq, _)| *seq == asks.seq)?;
            asks.last = Last::read(&item.value());
            asks.last
        });
        self.synced(home, out, now, acts);
        let Some(Last { person, .. }) = last else {
            return self.knows_who(home, None, now, acts);
        };
        let args = match before(person) {
            Some(id) => object([("after", id.as_str().into())]),
            None => object([]),
        };
        let call = self.fresh(EVERYONE, Raw::of(&args));
        self.run(home, Errands::Named(person), call, now, acts);
    }

    /// What they are called, or that it does not say.
    pub(super) fn took_name(
        &mut self,
        home: &Home,
        person: PersonId,
        answer: &Answer,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let name = answer.as_ref().ok().and_then(|it| name_of(it, person));
        let news = self.at(home).map(|at| &self.homes[at].news);
        let asked = news.and_then(|it| it.asks.as_ref()?.last);
        // Nobody waits for it any more, or for somebody else's by now.
        if asked.is_some_and(|it| it.person == person) {
            self.knows_who(home, name, now, acts);
        }
    }

    /// All is known that is to be had of who did it, and it is told, unless it
    /// was seen meanwhile. Where another thing came there by then it is asked who
    /// did that, in what is left of the time: whoever is named did the last.
    fn knows_who(&mut self, home: &Home, name: Option<Name>, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let news = &mut self.homes[at].news;
        let Some(asked) = news.asks.take() else {
            return;
        };
        let thread = asked.thread;
        let new = news.untold().into_iter().find(|(it, _)| *it == thread);
        let is_seen = self.before_them(home).contains(&thread);
        if let Some(new) = new
            && !is_seen
            && self.gives_notices()
            && self.stands.is_open()
        {
            let is_last = new.1 == asked.seq;
            if !is_last && now.steady < asked.until {
                return self.asks_who(home, new, asked.until, now, acts);
            }
            let told = match asked.last.filter(|_| is_last) {
                Some(last) => (last.told)(name),
                None => Told::Wrote(None),
            };
            self.told_of(at, Some(thread), &told, now, acts);
        }
        // Another may have come meanwhile.
        self.tells_news(home, now, acts);
    }

    /// Gives the notice of a home, in the place of the one before. A press on it
    /// leads to `thread`, and where it is of several to the home alone.
    fn told_of(
        &mut self,
        at: usize,
        thread: Option<ThreadRef>,
        told: &Told,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let (place, title) = (self.homes[at].nth, self.told_apart(&self.homes[at]));
        let news = &mut self.homes[at].news;
        match thread {
            Some(thread) => {
                let seq = news.threads.get(&thread).copied().unwrap_or_default();
                news.told.insert(thread, seq);
            }
            None => news.told.clone_from(&news.threads),
        }
        news.stands = Some(thread);
        news.tells_at = now.steady + QUIET_MS;
        acts.push(Act::Tells {
            place,
            title,
            says: told.says(),
        });
    }

    fn takes_back(&mut self, at: usize, acts: &mut Vec<Act>) {
        if self.homes[at].news.stands.take().is_some() {
            let place = self.homes[at].nth;
            acts.push(Act::TellsNoMore { place });
        }
    }

    /// The home is left, or lets this device in no more: nothing is new there.
    pub(super) fn hushes(&mut self, at: usize, acts: &mut Vec<Act>) {
        self.takes_back(at, acts);
        self.homes[at].news = News::default();
        self.counts(acts);
    }

    /// Has the icon say how much waits for its person, where that is another
    /// number than it says: the threads with something new, and the cards.
    pub(super) fn counts(&mut self, acts: &mut Vec<Act>) {
        let threads = self.homes.iter().map(|it| it.news.threads.len());
        let waits = threads.sum::<usize>() + self.surface.cards() + self.surface.aside();
        let count = if self.gives_notices() {
            waits.min(MOST)
        } else {
            0
        };
        if std::mem::replace(&mut self.counted, count) != count {
            acts.push(Act::Counts(count));
        }
    }

    /// Their person wants to be told, or wants it no more. What is new by now
    /// they are not told of.
    pub(super) fn turns_telling(&mut self) -> Vec<Act> {
        let mut acts = Vec::new();
        self.keeps(|kept| kept.hushed = !kept.hushed, &mut acts);
        for at in 0..self.homes.len() {
            self.takes_back(at, &mut acts);
            let news = &mut self.homes[at].news;
            news.told.clone_from(&news.threads);
        }
        self.counts(&mut acts);
        acts
    }

    pub(super) fn tick_news(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        self.reads_news(home, now, acts);
        let news = self.at(home).map(|at| &self.homes[at].news);
        let Some((waits, asks)) = news.map(|it| (it.waits, it.asks.as_ref())) else {
            return;
        };
        if asks.is_some_and(|it| now.steady >= it.until) {
            let out = self
                .at(home)
                .map(|at| self.homes[at].sync.unsub(LAST_OWNER));
            self.synced(home, out.unwrap_or_default(), now, acts);
            self.knows_who(home, None, now, acts);
        } else if waits {
            self.tells_news(home, now, acts);
        }
    }

    // ----- What asks of its person.

    /// Calls them for what asks, or for nothing any more. Whoever is elsewhere
    /// is called once in half a minute at most for what one home asks: one that
    /// asks and takes that back, again and again, is told of no oftener. What
    /// they were called for before is taken back where it is so no more, and
    /// they are called for what asks by then as that is over. It ends before, as
    /// they come (`attended`).
    pub(super) fn calls_for(&mut self, was: Option<Calls>, now: Now, acts: &mut Vec<Act>) {
        self.calls_later = false;
        let is_asked = matches!(self.called, Some(Calls::Card | Calls::Word));
        if is_asked && !self.is_attended {
            let askers = self.surface.askers();
            self.callers.retain(|(_, until)| now.steady < *until);
            let is_late = |home| !self.callers.iter().any(|(its, _)| its == home);
            if !askers.iter().any(is_late) {
                self.calls_later = true;
                if was.is_some() && was != self.called {
                    acts.push(Act::Calls(None));
                }
                return;
            }
            for home in askers {
                self.callers.retain(|(its, _)| *its != home);
                self.callers.push((home, now.steady + QUIET_MS));
            }
        }
        acts.push(Act::Calls(self.called));
    }

    /// What they did in the browser or on another device came to `what`, and they
    /// may be there yet. Where something asks of them they are called for that.
    pub(super) fn calls_for_what_came(&mut self, what: Calls, acts: &mut Vec<Act>) {
        if self.surface.cards() + self.surface.pages() == 0 {
            self.came = Some(what);
            self.called = self.came;
            acts.push(Act::Calls(self.called));
        }
    }

    /// What they did in the browser came to something that the page says which stands there
    /// already, and they may be at the browser yet.
    pub(super) fn calls_back(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.surface.cards() == 0 && self.surface.pages() > 0 {
            let was = self.called.replace(Calls::Word);
            self.calls_for(was, now, acts);
        }
    }

    /// When they are called for what asks, where that waits.
    pub(super) fn calls_due(&self) -> Option<Steady> {
        let until = self.callers.iter().map(|(_, until)| *until);
        until.min().filter(|_| self.calls_later)
    }

    /// Whoever pressed their way here did not come after all: no window of this
    /// app's has the keyboard. What came to ask while they counted as here they
    /// are called for now.
    pub fn came_not(&mut self, now: Now) -> Vec<Act> {
        self.is_attended = false;
        let mut acts = self.is_left(now);
        self.calls_later = self.called.is_some();
        self.calls(now, &mut acts);
        acts
    }

    // ----- A press on a notice.

    /// The notice of `place` was pressed: the app shows that home and the thread
    /// it was of, and nothing else. While CYFR asks something that is before them
    /// instead, and the press leads nowhere by then or later: when that is over
    /// is not theirs alone to say.
    pub fn told_pressed(&mut self, place: u64, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        let Some(at) = self.homes.iter().position(|it| it.nth == place) else {
            return acts;
        };
        let Some(thread) = self.homes[at].news.stands else {
            return acts;
        };
        self.takes_back(at, &mut acts);
        acts.extend(self.reopens(now));
        if self.surface.busy().is_none() {
            self.leads(at, thread, now, &mut acts);
        }
        self.tell(&mut acts);
        acts
    }

    /// Leads them to the home `at`, and there to `thread`, where it is one.
    fn leads(&mut self, at: usize, thread: Option<ThreadRef>, now: Now, acts: &mut Vec<Act>) {
        // Its application is told as it comes, as it is of where its person was,
        // or at once where it is there.
        let place = thread.map(Whereabouts::in_thread);
        if place.is_some() {
            self.homes[at].place.clone_from(&place);
            self.homes[at].is_led = true;
        }
        let home = self.homes[at].home.clone();
        self.switch(&home, now, acts);
        let is_there = self.realm().is_some_and(|it| it.home == home && it.listens);
        if is_there && std::mem::take(&mut self.homes[at].is_led) {
            let says = super::says(&self.homes[at], self.state_of(at));
            let beside = Beside {
                place: place.as_ref(),
                led: true,
                ..Beside::default()
            };
            if let Some(realm) = self.realm() {
                realm.says([realm.bridge.home(&says, beside)], acts);
            }
        }
    }
}
