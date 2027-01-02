// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether something may be said where others read, decided in the
//! transaction that says it.

use std::collections::BTreeSet;
use std::marker::PhantomData;
use std::sync::Arc;

use arca::{ScopedRead, SharedTx, StoreError};
use prima::digest::Digest;
use prima::flow::{Reader, Widening, wider};
use prima::words::shortened;
use prima::{
    Actor, AthanorId, Class, Generation, PersonId, Reason, Refusal, Revision, ScopeId, ScopeSet,
    SharedThreadId,
};

use crate::Core;
use crate::called;
use crate::cards::{Chain, Fact, Line, LineKind};
use crate::deck::{self, MAX_VALUE_CHARS, NOT_A_LINE};
use crate::gate::NOWHERE;
use crate::live::Live;
use crate::rows::{CardRow, CardState, Grantee, SharedThreadRow, ThreadState};
use crate::tables::{Rows, RowsMut};

/// What a run or a turn is about to write into a shared thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Said {
    pub by: Actor,
    /// The fence of the attempt or the step that says it: what a run was
    /// allowed once is one attempt's.
    pub fence: Generation,
    /// Who says it, as the line that asks for it names them.
    pub chain: Chain,
    /// Everything it drew on.
    pub read_scopes: ScopeSet,
    /// Of exactly what is written.
    pub digest: Digest,
    /// The number this step of a run was asked about under, where it is known.
    /// Another that says the same is a step of its own, and what its person refused
    /// of one is held against no other. What a turn says again is the same question
    /// for as long as the turn goes on, and has none.
    pub asked: Option<u64>,
}

/// This may be said here, in this transaction. What writes into a shared
/// thread for a run or a turn takes one, by value.
#[must_use]
pub struct Cleared<'x> {
    thread: SharedThreadId,
    digest: Digest,
    _brand: PhantomData<fn(&'x ()) -> &'x ()>,
}

impl Cleared<'_> {
    pub fn thread(&self) -> SharedThreadId {
        self.thread
    }

    /// Of what was cleared. The writer compares it with what it writes.
    pub fn digest(&self) -> Digest {
        self.digest
    }
}

#[must_use]
pub enum Clearance<'x> {
    Cleared(Cleared<'x>),
    /// Someone seated there could not have read it. Nothing is written, and
    /// the person is asked.
    Wider(Widening),
    /// Its person said no to this on its card, or nothing in its time. Nothing is
    /// written, and nobody is asked.
    Refused(Refusal),
}

pub struct Flow {
    core: Arc<Core>,
}

impl Flow {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Decides against whoever sits there in `tx`, which is the transaction
    /// that writes. What everyone seated could have read themselves is
    /// cleared. So is what its person allowed: these very words in this
    /// thread, drawing on no more than they were shown, to nobody seated
    /// since. An answer given for once is to the code and the attempt or the
    /// turn that asked, lapses as a signature does, and is used up by the
    /// clearance. One given for good stands for that caller and that
    /// audience until it is taken back. What they said no to on the card of this very
    /// step, or left unanswered there, comes before that, as it does for any step
    /// (`deck::refused_by`), and holds whoever was seated since.
    ///
    /// What is wider is asked about with a line of `LineKind::Aloud` that
    /// has the same digest (`Cards::check`), under a number of its own: words
    /// that were asked about before and have another audience are another
    /// question.
    ///
    /// What a person writes there themselves is not asked about, and neither
    /// is what is written into their own athanor.
    pub fn clear<'x>(&self, tx: &SharedTx<'_, 'x>, said: &Said) -> Result<Clearance<'x>, Refusal> {
        let ScopeId::Shared(thread) = tx.scope() else {
            return Err(NOWHERE);
        };
        let person = match said.by {
            Actor::Run { principal, .. } => principal,
            Actor::Turn { person, .. } => person,
            Actor::Person(_) | Actor::Standing { .. } | Actor::Home => return Err(NOT_A_LINE),
        };
        // The seat it is said from is its own person's.
        if person != tx.person() {
            return Err(NOWHERE);
        }
        let rows = RowsMut::of(tx.security(&self.core.cap));
        let spoken = Spoken {
            person,
            thread,
            said,
            now: tx.now().0,
        };
        Ok(match self.core.judge.wider(&rows, &spoken)? {
            Heard::Wider(widening) => Clearance::Wider(widening),
            Heard::Refused(why) => Clearance::Refused(why),
            Heard::Clear => Clearance::Cleared(Cleared {
                thread,
                digest: said.digest,
                _brand: PhantomData,
            }),
        })
    }
}

/// What is said, by whose rights, where and when.
pub(crate) struct Spoken<'a> {
    pub(crate) person: PersonId,
    pub(crate) thread: SharedThreadId,
    pub(crate) said: &'a Said,
    pub(crate) now: u64,
}

/// What is decided of something that would be said where others read.
pub(crate) enum Heard {
    /// It may be said, and an answer that was for once is used up.
    Clear,
    /// What it would tell someone seated there that they could not have read and
    /// that its person did not allow.
    Wider(Widening),
    /// Why it is not said, where its person was asked about this very step.
    Refused(Refusal),
}

/// What is decided of what is said where others read.
pub(crate) trait Speaking: Send + Sync {
    fn wider(&self, rows: &RowsMut<'_, '_>, spoken: &Spoken<'_>) -> Result<Heard, Refusal>;
}

impl Speaking for Live {
    fn wider(&self, rows: &RowsMut<'_, '_>, spoken: &Spoken<'_>) -> Result<Heard, Refusal> {
        let Spoken {
            person,
            thread,
            said,
            now,
        } = *spoken;
        let audience_rev = open(rows, thread)?.ok_or(NOWHERE)?.audience_rev;
        let athanor = rows.athanor_of(person)?.ok_or(NOWHERE)?.id;
        let card = card_of(rows, athanor, thread, said)?;
        let card = card
            .map(|card| deck::current(rows, card, now))
            .transpose()?;
        if let Some(why) = card.as_ref().and_then(|card| deck::refused_by(card, now)) {
            return Ok(Heard::Refused(why));
        }
        let readers = readers(rows, thread, &said.read_scopes)?;
        let sources = wider(&said.read_scopes, thread, &readers);
        if sources.is_empty() {
            card.map(|card| deck::done_unasked(rows, card, now))
                .transpose()?;
            return Ok(Heard::Clear);
        }

        let there = (thread, audience_rev);
        let caller = said.chain.grantee();
        let always = always(rows, athanor, caller.as_ref(), there, now)?;
        if holds(&always.0, &sources) {
            card.map(|card| deck::done_by_always(rows, card))
                .transpose()?;
            return Ok(Heard::Clear);
        }
        // Whoever was seated since was not among those they said yes for.
        let allows = |card: &CardRow| {
            deck::allows_once(card, now) && card.audience_rev == Some(audience_rev)
        };
        if let Some(mut card) = card.filter(allows) {
            let shown = drawn_on(card.line.as_deref().unwrap_or_default())?;
            if holds(&shown, &sources) {
                card.state = CardState::Spent;
                deck::keep(rows, &mut card)?;
                return Ok(Heard::Clear);
            }
        }
        Ok(Heard::Wider(Widening {
            thread,
            sources,
            audience_rev: Revision(audience_rev),
        }))
    }
}

/// The card its person was asked on about the step that says `said` in `thread`,
/// whoever read there by then: the one that was made last, where they were asked
/// about it more than once. Of a run that names no number there is none: another of
/// its steps may have said the same.
fn card_of(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    thread: SharedThreadId,
    said: &Said,
) -> Result<Option<CardRow>, Refusal> {
    let asker = deck::asker(said.by, said.fence).ok_or(NOT_A_LINE)?;
    let asked = match (said.asked, said.by) {
        (Some(number), _) => Vec::from_iter(rows.card_asked(athanor, &asker, number)?),
        (None, Actor::Run { .. }) => Vec::new(),
        (None, _) => rows.cards_about(athanor, &asker, said.digest)?,
    };
    let is_it = |card: &CardRow| {
        card.is_by(&said.chain) && card.digest == said.digest && card.thread == Some(thread)
    };
    Ok(asked.into_iter().find(is_it))
}

/// All that may be drawn on in what is said somewhere, since its person always allows
/// that.
pub(crate) struct Always(ScopeSet);

impl Always {
    /// Whether that lets on what a card of the line `asked` is about.
    pub(crate) fn covers(&self, asked: &str) -> Result<bool, Refusal> {
        Ok(holds(&self.0, &drawn_on(asked)?))
    }
}

/// What `athanor`'s person always allows `caller` to draw on for those who read in
/// `thread` at the revision `audience_rev` of them: by all the answers together that
/// stand at `now`.
pub(crate) fn always(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    caller: Option<&Grantee>,
    (thread, audience_rev): (SharedThreadId, u64),
    now: u64,
) -> Result<Always, Refusal> {
    let mut all = ScopeSet::new();
    let Some(caller) = caller else {
        return Ok(Always(all));
    };
    for answer in rows.answers_aloud(athanor, caller, thread)? {
        let stands = answer.until.is_none_or(|until| now < until);
        if stands && answer.audience_rev == Some(audience_rev) {
            all.absorb(&drawn_on(&answer.line)?);
        }
    }
    Ok(Always(all))
}

/// The shared thread `id`, if anyone may read there.
fn open(rows: &Rows<'_, '_>, id: SharedThreadId) -> Result<Option<SharedThreadRow>, Refusal> {
    let thread = rows.thread(id)?;
    Ok(thread.filter(|thread| thread.state == ThreadState::Open))
}

fn holds(all: &ScopeSet, some: &ScopeSet) -> bool {
    some.iter().all(|scope| all.contains(scope))
}

/// Everyone seated in `thread`, each with what of `read` they could open.
fn readers(
    rows: &Rows<'_, '_>,
    thread: SharedThreadId,
    read: &ScopeSet,
) -> Result<Vec<Reader>, Refusal> {
    let mut places = BTreeSet::new();
    for scope in read.iter() {
        if let ScopeId::Shared(source) = scope
            && open(rows, *source)?.is_some()
        {
            places.insert(*source);
        }
    }
    let mut readers = Vec::new();
    for seat in rows.seats(thread)? {
        let athanor = rows.athanor_of(seat.person)?;
        let athanor = athanor.ok_or(StoreError::Corrupt { statement: "SEATS" })?;
        let seats = rows.seats_of(seat.person)?.into_iter();
        readers.push(Reader {
            athanor: athanor.id,
            seats: seats
                .map(|seat| seat.thread)
                .filter(|thread| places.contains(thread))
                .collect(),
        });
    }
    Ok(readers)
}

/// The thread changed under what was about to be said.
const MOVED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("audience_changed"),
    "Someone else can read this thread now. Look again before you send it.",
);

/// How a card and a standing answer name what they are about: the thread,
/// how its audience stood, and every source. Another audience is another
/// line, so an answer for good is to this one alone.
fn named(widening: &Widening) -> String {
    let sources: Vec<_> = widening.sources.iter().map(ToString::to_string).collect();
    let Revision(audience) = widening.audience_rev;
    format!("aloud:{}:{audience}:{}", widening.thread, sources.join(","))
}

/// The sources a line that `named` wrote names.
fn drawn_on(line: &str) -> Result<ScopeSet, Refusal> {
    const UNREAD: StoreError = StoreError::Corrupt { statement: "ALOUD" };
    let sources = line.rsplit(':').next().unwrap_or_default().split(',');
    let sources: Result<ScopeSet, _> = sources.map(ScopeId::parse).collect();
    Ok(sources.map_err(|_| UNREAD)?)
}

/// What a line that asks to say something aloud is named, for the card it is
/// asked on: it asks about the audience there is, from a seat among it.
pub(crate) fn asked(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    widening: &Widening,
) -> Result<String, Refusal> {
    let person = rows.athanor(athanor)?.ok_or(NOWHERE)?.person;
    let thread = open(rows, widening.thread)?.ok_or(NOWHERE)?;
    if rows.seat(widening.thread, person)?.is_none() {
        return Err(NOWHERE);
    }
    if Revision(thread.audience_rev) != widening.audience_rev || widening.sources.is_empty() {
        return Err(MOVED);
    }
    Ok(named(widening))
}

/// Where a line would speak, and how its audience stood when it asked.
pub(crate) fn audience(kind: &LineKind) -> Option<(SharedThreadId, u64)> {
    match kind {
        LineKind::Aloud { widening } => Some((widening.thread, widening.audience_rev.0)),
        LineKind::Http { .. }
        | LineKind::Credential { .. }
        | LineKind::Storage { .. }
        | LineKind::Move { .. }
        | LineKind::Operation { .. }
        | LineKind::Secret { .. }
        | LineKind::Ask { .. }
        | LineKind::Tool { .. } => None,
    }
}

/// What somebody has for themselves, which nobody else could have read.
const OWN: &str = "own threads, files and memory";

/// Whether `athanor` is `person`'s.
fn is_of(rows: &Rows<'_, '_>, athanor: AthanorId, person: PersonId) -> Result<bool, Refusal> {
    Ok(rows.athanor(athanor)?.is_some_and(|it| it.person == person))
}

/// What `thread` is called to `reader`.
fn place(rows: &Rows<'_, '_>, thread: SharedThreadId, reader: PersonId) -> Result<String, Refusal> {
    Ok(match rows.thread(thread)? {
        Some(_) => called::thread(rows, thread, reader)?,
        None => "A thread that no longer exists".to_owned(),
    })
}

/// How many characters of what is drawn on an answer for good names.
const ROOM_FOR_SOURCES: usize = 1_024;

/// What `reader` allows for good on the card of `widening`, said by `who`. It is
/// read again in a list of what they allowed, with no card around it, and is
/// whole whatever the threads are called: when it ends stands first, and of what
/// is drawn on as much is named as there is room for and the rest counted. The
/// answer is for all of it. It ends as somebody is seated there, whoever that is,
/// and not as somebody leaves.
pub(crate) fn for_good(
    rows: &Rows<'_, '_>,
    widening: &Widening,
    reader: PersonId,
    who: &str,
) -> Result<String, Refusal> {
    let there = place(rows, widening.thread, reader)?;
    let there = shortened(&deck::inert(&there), MAX_VALUE_CHARS);
    let (mut own, mut threads) = (Vec::new(), Vec::new());
    for scope in widening.sources.iter() {
        match scope {
            ScopeId::Shared(thread) => threads.push(place(rows, *thread, reader)?),
            ScopeId::Athanor(athanor) if is_of(rows, *athanor, reader)? => {
                own.push(format!("your {OWN}"));
            }
            ScopeId::Athanor(_) => own.push(format!("someone else's {OWN}")),
        }
    }
    own.append(&mut threads);
    let from = deck::in_room(&own, ROOM_FOR_SOURCES).join("; ");
    Ok(format!(
        "Anything {who} says in this thread until someone joins it: {there}. Based on: {from}."
    ))
}

/// `line` with what the home itself knows of what it would say aloud, before
/// whatever its asker shows of the words: where, everybody who reads there, and
/// what was drawn on that some of them could not have read, all by the names a
/// page has for them. Any other line is as it was.
pub(crate) fn told(rows: &Rows<'_, '_>, mut line: Line) -> Result<Line, Refusal> {
    let LineKind::Aloud { widening } = &line.kind else {
        return Ok(line);
    };
    let reader = line.by.person().ok_or(NOT_A_LINE)?;
    let place = |label: &str, thread: SharedThreadId| {
        let called = place(rows, thread, reader)?;
        Ok::<_, Refusal>(Fact {
            untrusted: called::has_title(&called),
            ..Fact::said(label, called)
        })
    };
    let mut facts = vec![place("In", widening.thread)?];
    let readers = called::readers(rows, widening.thread, reader)?;
    facts.extend(Fact::everybody(READ_BY, readers));
    for scope in widening.sources.iter() {
        facts.push(match scope {
            ScopeId::Shared(thread) => place("Based on", *thread)?,
            ScopeId::Athanor(athanor) => {
                let whose = if is_of(rows, *athanor, reader)? {
                    "Your"
                } else {
                    "Someone else's"
                };
                Fact::said("Based on", format!("{whose} {OWN}"))
            }
        });
    }
    facts.append(&mut line.facts);
    line.facts = facts;
    Ok(line)
}

/// What a card names whoever reads what is said by.
pub(crate) const READ_BY: &str = "Read by";
