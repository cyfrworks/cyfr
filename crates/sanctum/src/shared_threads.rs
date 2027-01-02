// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shared threads as places people sit in: which there are, and who has a
//! seat in each. What is said in one is its owner's to keep.
//!
//! Every seat is equal. Whoever sits in a thread renames it, seats someone
//! of the home, takes a seat away or leaves, and nobody closes it for the
//! others: it closes when the last of them has gone. A pair is of two
//! people, who both sit in it for as long as the home lets both in.

use std::sync::Arc;

use arca::{
    AthanorGrant, Domain, End, EndingCap, Head, ReadTx, SeatCheck, StandingRev, Tx, WriteTx,
};
use prima::{
    AthanorId, Class, Operation, PersonId, Reason, Refusal, Revision, ScopeId, SharedThreadId,
    ThreadRef,
};

use crate::entropy;
use crate::events::{self, SeatChanged};
use crate::gate::{CallKey, NOWHERE};
use crate::live::{Live, whose};
use crate::ops::shared_thread::{Sitting, SittingKind};
use crate::rows::{Kept, SeatRow, SharedThreadRow, ThreadKind, ThreadState};
use crate::settings::Settings;
use crate::tables::{Rows, RowsMut, paired};
use crate::{Admitted, Core, called, shares};

/// Rises whenever a shared thread, or how someone sits in one, changes.
pub const SHARED_THREADS: Head = Head::new("sanctum.shared_thread.changed");

/// Someone the home does not let in and someone it never knew, said alike.
pub(crate) const NO_PERSON: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("person_not_found"),
    "There is no such person on this CYFR.",
);
pub(crate) const PAIR_OF_ONE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("pair_of_one"),
    "Choose someone other than yourself.",
);
pub(crate) const PAIR_STAYS: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("pair_is_of_two"),
    "This thread is between two people. Nobody can be added or removed.",
);
/// How many of the others who sit in a thread its row in a list names.
pub(crate) const OTHERS: usize = 8;

/// What stands for the title of two people's thread that nobody titled.
const UNTITLED_PAIR: &str = "Two people";

const CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("seats_changed"),
    "The people in this thread changed. Look at it again.",
);
const NOT_LISTENING: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("aqua_not_listening"),
    "Your person doesn't have you listen in that thread. They can ask you about it beside it.",
);
const ERASING: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("thread_being_erased"),
    "Your last thread together is still being erased. Try again later.",
);
const MADE_ENOUGH: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("shared_threads_at_cap"),
    "You have started as many shared threads as this CYFR allows.",
);
const FULL: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("seats_at_cap"),
    "This thread has as many people as this CYFR allows.",
);
const PAIRED_ENOUGH: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("pairs_at_cap"),
    "One of you has as many threads with one other person as this CYFR allows.",
);

/// Someone who sits in a shared thread.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Seated {
    pub person: PersonId,
    /// The revision of the thread that gave them the seat. What was begun
    /// there at an older one was not begun beside them, also where they had a
    /// seat then: they have left since.
    pub since: Revision,
}

/// What taking a seat away left.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unseated {
    /// Whether anyone still sits there. A thread nobody sits in is closed.
    pub open: bool,
}

/// How a person sits in a thread, which is theirs alone to say. What is
/// left out stays as it is.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Manner {
    /// Whether what is said there reaches their Aqua.
    pub(crate) aqua_listens: Option<bool>,
    /// Whether they have put the thread away.
    pub(crate) archived: Option<bool>,
}

pub struct SharedThreads {
    core: Arc<Core>,
}

impl SharedThreads {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Makes a thread with its maker seated in it and each of `people`
    /// beside them, in the transaction that holds the maker's athanor open.
    /// One of them who cannot be seated fails it all. The thread keeps the
    /// `key` of the call that makes it, so that the same call again is
    /// answered with it.
    pub fn make<'x>(
        &self,
        tx: &WriteTx<'x>,
        maker: &AthanorGrant<'x>,
        title: &str,
        people: &[PersonId],
        key: Option<&CallKey>,
    ) -> Result<SharedThreadId, Refusal> {
        let (maker, judge) = (maker.athanor(), &self.core.judge);
        let thread = judge.make(&self.core, tx, maker, title, key)?;
        for person in people {
            judge.add(&self.core, tx, thread, *person)?;
        }
        Ok(thread)
    }

    /// The one thread two people have between them: made when they have
    /// none, and opened again when it had closed.
    pub fn pair<'x>(
        &self,
        tx: &WriteTx<'x>,
        one: &AthanorGrant<'x>,
        other: PersonId,
    ) -> Result<SharedThreadId, Refusal> {
        self.core.judge.pair(&self.core, tx, one.athanor(), other)
    }

    pub fn rename<'x>(
        &self,
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        title: &str,
    ) -> Result<(), Refusal> {
        self.held(tx, seat)?;
        let judge = &self.core.judge;
        judge.rename(&self.core, tx, seat.thread(), title)
    }

    /// Changes how whoever has `seat` sits there.
    pub(crate) fn arrange<'x>(
        &self,
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        manner: Manner,
    ) -> Result<(), Refusal> {
        self.held(tx, seat)?;
        let judge = &self.core.judge;
        judge.arrange(&self.core, tx, seat.thread(), seat.person(), manner)
    }

    /// Seats someone the home lets in. Whoever is seated there from now on
    /// is another audience: the thread's audience revision rises, and `seat`
    /// is good for nothing more. Someone who sits there already is seated,
    /// and nothing changes.
    pub fn add<'x>(
        &self,
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        person: PersonId,
    ) -> Result<(), Refusal> {
        self.held(tx, seat)?;
        let judge = &self.core.judge;
        judge.add(&self.core, tx, seat.thread(), person)
    }

    /// Takes `person`'s seat away. They read nothing written after this
    /// commit. Someone who has none there has none after.
    pub fn remove<'x>(
        &self,
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        person: PersonId,
    ) -> Result<Unseated, Refusal> {
        self.held(tx, seat)?;
        let judge = &self.core.judge;
        judge.unseat(&self.core, tx, seat.thread(), person)
    }

    /// Gives up the seat, which is used up with it.
    pub fn leave<'x>(&self, tx: &WriteTx<'x>, seat: SeatCheck<'x>) -> Result<Unseated, Refusal> {
        self.remove(tx, &seat, seat.person())
    }

    /// Everyone seated in the thread of `seat`, as `tx` has them: the
    /// readers a write into it is cleared against (`Flow::clear`).
    pub fn people<'x>(
        &self,
        tx: &impl Tx<'x>,
        seat: &SeatCheck<'x>,
    ) -> Result<Vec<PersonId>, Refusal> {
        let seats = self.seats(tx, seat)?.into_iter();
        Ok(seats.map(|seated| seated.person).collect())
    }

    /// The same, each with since when they sit there.
    pub fn seats<'x>(
        &self,
        tx: &impl Tx<'x>,
        seat: &SeatCheck<'x>,
    ) -> Result<Vec<Seated>, Refusal> {
        self.held(tx, seat)?;
        let rows = self.core.rows(tx);
        let sitting = self.core.judge.sitting(&rows, seat.thread())?;
        Ok(sitting.into_iter().map(|(seated, _)| seated).collect())
    }

    /// The thread of `seat`, and how its person sits there.
    pub(crate) fn sitting<'x>(
        &self,
        tx: &impl Tx<'x>,
        seat: &SeatCheck<'x>,
    ) -> Result<Sitting, Refusal> {
        let (rows, judge) = (self.core.rows(tx), &self.core.judge);
        judge.how(&rows, seat.thread(), seat.person())
    }

    /// Whether whoever has `seat` has put its thread away, for themselves alone.
    pub fn is_put_away<'x>(&self, tx: &impl Tx<'x>, seat: &SeatCheck<'x>) -> Result<bool, Refusal> {
        Ok(self.sitting(tx, seat)?.archived)
    }

    /// Whether whoever has `seat` has their Aqua hear what is said there by
    /// itself. What they ask it beside the thread it is told all the same.
    pub fn aqua_listens<'x>(
        &self,
        tx: &impl Tx<'x>,
        seat: &SeatCheck<'x>,
    ) -> Result<bool, Refusal> {
        Ok(self.sitting(tx, seat)?.aqua_listens)
    }

    /// Fails for a turn that reads what is in the thread of `seat` where its
    /// person does not have their Aqua listen there. One they asked beside the
    /// thread was asked about it, and a person who reads it themselves is no
    /// Aqua.
    pub fn hears<'x, O: Operation>(
        &self,
        tx: &impl Tx<'x>,
        call: &Admitted<O>,
        seat: &SeatCheck<'x>,
    ) -> Result<(), Refusal> {
        let there = ThreadRef::Shared(seat.thread());
        match call.place(tx)? {
            Some(place) if !place.is_of(there) => {
                let listens = self.aqua_listens(tx, seat)?;
                listens.then_some(()).ok_or(NOT_LISTENING)
            }
            _ => Ok(()),
        }
    }

    /// What stands where `thread` is titled, as `person`, who sits there,
    /// has it: what someone titled it, or of two people's that nobody
    /// titled, that it is theirs. Whom it is with is no title, and is told by
    /// nothing here: neither a name nor an account.
    pub fn title<'x>(
        &self,
        tx: &impl Tx<'x>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<String, Refusal> {
        let sits = self.core.judge.how(&self.core.rows(tx), thread, person)?;
        let untitled = matches!(sits.kind, SittingKind::Pair).then(|| UNTITLED_PAIR.to_owned());
        Ok(sits.title.or(untitled).unwrap_or_default())
    }

    /// What `person`, who sits in a thread with `reader`, is called to them: by the
    /// name everyone here reads, as where one is chosen on a page.
    pub fn called<'x>(
        &self,
        tx: &impl Tx<'x>,
        person: PersonId,
        reader: PersonId,
    ) -> Result<String, Refusal> {
        Ok(called::person(&self.core.rows(tx), person, reader)?)
    }

    /// Leave to end `thing`, which `person` began in `thread`, once its time has
    /// come, whether or not they still sit there. Its own rows say in `tx` whose
    /// it is, that it is open and that it is due. None where they say otherwise,
    /// and of a thread that is not there or is being erased.
    pub fn due<'x, D: Domain>(
        &self,
        tx: &WriteTx<'x>,
        end: &'static End<D>,
        (thread, person): (SharedThreadId, PersonId),
        thing: &str,
    ) -> Result<Option<EndingCap<'x, D>>, Refusal> {
        let core = &self.core;
        if !core.judge.ends(&core.rows(tx), thread, person)? {
            return Ok(None);
        }
        let due = EndingCap::due(&core.cap, tx, end, (thread, person), thing);
        Ok(due?)
    }

    /// The thread that was made by the call of `key`.
    pub(crate) fn made_under(
        &self,
        tx: &ReadTx<'_>,
        key: &CallKey,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        self.core.judge.made_under(&self.core.rows(tx), key)
    }

    /// The thread `one` and `other` have between them, open or closed.
    pub(crate) fn between(
        &self,
        tx: &ReadTx<'_>,
        one: PersonId,
        other: PersonId,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        self.core.judge.between(&self.core.rows(tx), one, other)
    }

    /// Whether `seat` is what `tx` has of that seat. A check that was taken
    /// before who sits there changed is good for nothing after.
    fn held<'x>(&self, tx: &impl Tx<'x>, seat: &SeatCheck<'x>) -> Result<(), Refusal> {
        let rows = self.core.rows(tx);
        let standing = self
            .core
            .judge
            .seated(&rows, seat.person(), seat.thread())?;
        if standing == seat.standing() {
            Ok(())
        } else {
            Err(CHANGED)
        }
    }
}

/// The id of a thread made in `tx`.
pub(crate) fn drawn(tx: &WriteTx<'_>) -> Result<SharedThreadId, Refusal> {
    Ok(SharedThreadId::mint(tx.now().0, entropy::bytes()?))
}

/// Says that `person` was given a seat in `thread`, or that theirs was taken
/// away, in the commit that does it. `rev` is the thread's from then on.
pub(crate) fn seat_changed(
    rows: &RowsMut<'_, '_>,
    (thread, rev): (SharedThreadId, u64),
    person: PersonId,
    seated: bool,
) -> Kept<()> {
    let changed = SeatChanged {
        thread,
        person,
        seated,
    };
    events::seat_changed(rows, changed, rev)?;
    changes(rows, thread);
    // They watch no thread before they know that they sit there.
    rises_for(rows, person, Head::of(events::SEAT_CHANGED))
}

/// Raises `head` within the athanor of `person`: it is theirs alone to hear.
pub(crate) fn rises_for(rows: &RowsMut<'_, '_>, person: PersonId, head: Head) -> Kept<()> {
    if let Some(theirs) = rows.athanor_of(person)? {
        rows.signal(head.within(ScopeId::Athanor(theirs.id)));
    }
    Ok(())
}

/// Tells whoever watches shared threads, and whoever watches `thread`, that
/// it or who sits there is another.
pub(crate) fn changes(rows: &RowsMut<'_, '_>, thread: SharedThreadId) {
    rows.signal(SHARED_THREADS);
    rows.signal(SHARED_THREADS.within(ScopeId::Shared(thread)));
}

/// What is decided of seats: the judge that ships reads the home's rows, and a
/// test's answers what the test told it. A change is asked for by someone
/// whose seat, or whose athanor, was read in the same transaction.
pub(crate) trait Seats: Send + Sync {
    /// Whether `person` sits in `thread`, as `rows` have it, and how who
    /// sits there stands.
    fn seated(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal>;

    /// Every thread `person` sits in, in the order of their ids, each as
    /// `seated` answers of it.
    fn sits_in(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<(SharedThreadId, StandingRev)>, Refusal>;

    /// Every thread `person` has a seat in, open or closed: what they may
    /// hear a change of.
    fn seats_of(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<SharedThreadId>, Refusal>;

    /// Everyone who sits in `thread`, in the order of their ids. Nobody sits
    /// in one that is closed, or that is not there.
    fn sitting(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
    ) -> Result<Vec<(Seated, StandingRev)>, Refusal>;

    /// The thread, as `person`, who sits there, has it.
    fn how(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<Sitting, Refusal>;

    fn make(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        maker: AthanorId,
        title: &str,
        key: Option<&CallKey>,
    ) -> Result<SharedThreadId, Refusal>;

    fn pair(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        one: AthanorId,
        other: PersonId,
    ) -> Result<SharedThreadId, Refusal>;

    fn rename(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        title: &str,
    ) -> Result<(), Refusal>;

    fn arrange(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        person: PersonId,
        manner: Manner,
    ) -> Result<(), Refusal>;

    fn add(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<(), Refusal>;

    fn unseat(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<Unseated, Refusal>;

    fn made_under(
        &self,
        rows: &Rows<'_, '_>,
        key: &CallKey,
    ) -> Result<Option<SharedThreadId>, Refusal>;

    fn between(
        &self,
        rows: &Rows<'_, '_>,
        one: PersonId,
        other: PersonId,
    ) -> Result<Option<SharedThreadId>, Refusal>;
}

/// The thread, if it is open.
fn open(rows: &Rows<'_, '_>, thread: SharedThreadId) -> Result<Option<SharedThreadRow>, Refusal> {
    let row = rows.thread(thread)?;
    Ok(row.filter(|row| row.state == ThreadState::Open))
}

const fn standing(row: &SharedThreadRow) -> StandingRev {
    StandingRev(Revision(row.rev))
}

/// Whether the home lets `person` in, with their athanor live.
fn let_in(rows: &Rows<'_, '_>, person: PersonId) -> Result<(), Refusal> {
    match whose(rows, person, None) {
        Ok(_) => Ok(()),
        Err(why) if why.class == Class::Unauthenticated => Err(NO_PERSON),
        Err(why) => Err(why),
    }
}

/// Whether one more than `held` is past `cap`. One that is left out caps
/// nothing.
fn at(cap: Option<u64>, held: u64) -> bool {
    cap.is_some_and(|cap| held >= cap)
}

/// A thread of `creator`'s that nobody sits in yet.
fn fresh(
    tx: &WriteTx<'_>,
    creator: PersonId,
    kind: ThreadKind,
    title: &str,
) -> Result<SharedThreadRow, Refusal> {
    Ok(SharedThreadRow {
        id: drawn(tx)?,
        kind,
        title: title.to_owned(),
        pair_of: None,
        creator,
        state: ThreadState::Open,
        audience_rev: 0,
        rev: 0,
        closed_at: None,
        made_under: None,
    })
}

/// Gives `person` a seat in `row`'s thread, where they have none. It is
/// another audience from here on, and a closed one is open again.
fn give(
    core: &Core,
    tx: &WriteTx<'_>,
    row: &mut SharedThreadRow,
    person: PersonId,
) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    row.audience_rev += 1;
    row.rev += 1;
    rows.add_seat(&SeatRow {
        thread: row.id,
        person,
        // What others say there is told to nobody's Aqua, and to whatever it
        // thinks with, before its person says so.
        aqua_listens: false,
        archived: false,
        seated_at: tx.now().0,
        since: row.rev,
    })?;
    (row.state, row.closed_at) = (ThreadState::Open, None);
    rows.set_thread(row)?;
    seat_changed(&rows, (row.id, row.rev), person, true)?;
    Ok(())
}

/// Takes `person`'s seat in `row`'s thread away, with the streams they read
/// it by and what they share with it. The last seat closes the thread.
fn take(
    core: &Core,
    tx: &WriteTx<'_>,
    row: &mut SharedThreadRow,
    person: PersonId,
) -> Result<Unseated, Refusal> {
    let rows = core.rows_mut(tx);
    rows.drop_seat(row.id, person)?;
    shares::unseated(&rows, row.id, person)?;
    core.rights.end_seat(tx, person, row.id);
    row.rev += 1;
    let open = !rows.seats(row.id)?.is_empty();
    if !open {
        (row.state, row.closed_at) = (ThreadState::Closed, Some(tx.now().0));
    }
    rows.set_thread(row)?;
    seat_changed(&rows, (row.id, row.rev), person, false)?;
    Ok(Unseated { open })
}

/// Takes every seat of `person`'s away, for the commit in which the home
/// lets them in no more. A pair they were of closes, and so does a group
/// nobody is left in.
pub(crate) fn unseat_everywhere(
    core: &Core,
    tx: &WriteTx<'_>,
    person: PersonId,
) -> Result<(), Refusal> {
    let rows = core.rows(tx);
    for seat in rows.seats_of(person)? {
        let mut row = rows.thread(seat.thread)?.ok_or(NOWHERE)?;
        take(core, tx, &mut row, person)?;
        if row.kind == ThreadKind::Pair {
            for left in rows.seats(row.id)? {
                take(core, tx, &mut row, left.person)?;
            }
        }
    }
    Ok(())
}

impl Seats for Live {
    fn seated(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        // Both are read whatever the first finds: a thread that is not there
        // and one the person has no seat in are told apart by nothing.
        let (row, seat) = (open(rows, thread)?, rows.seat(thread, person)?);
        let (row, _) = row.zip(seat).ok_or(NOWHERE)?;
        Ok(standing(&row))
    }

    fn sits_in(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<(SharedThreadId, StandingRev)>, Refusal> {
        let mut sits_in = Vec::new();
        for seat in rows.seats_of(person)? {
            // One that has closed may have its seats still.
            if let Some(row) = open(rows, seat.thread)? {
                sits_in.push((seat.thread, standing(&row)));
            }
        }
        Ok(sits_in)
    }

    fn seats_of(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<SharedThreadId>, Refusal> {
        let seats = rows.seats_of(person)?.into_iter();
        Ok(seats.map(|seat| seat.thread).collect())
    }

    fn sitting(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
    ) -> Result<Vec<(Seated, StandingRev)>, Refusal> {
        let Some(row) = open(rows, thread)? else {
            return Ok(Vec::new());
        };
        let seats = rows.seats(thread)?.into_iter();
        let seated = |seat: SeatRow| Seated {
            person: seat.person,
            since: Revision(seat.since),
        };
        Ok(seats.map(|seat| (seated(seat), standing(&row))).collect())
    }

    fn how(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<Sitting, Refusal> {
        let row = open(rows, thread)?.ok_or(NOWHERE)?;
        let seat = rows.seat(thread, person)?.ok_or(NOWHERE)?;
        let seats = rows.seats(thread)?;
        let others = seats.iter().map(|seat| seat.person);
        Ok(Sitting {
            aqua_listens: seat.aqua_listens,
            archived: seat.archived,
            kind: match row.kind {
                ThreadKind::Group => SittingKind::Group,
                ThreadKind::Pair => SittingKind::Pair,
            },
            others: others.filter(|it| *it != person).take(OTHERS).collect(),
            seated: seats.len() as u64,
            thread,
            title: Some(row.title).filter(|title| !title.is_empty()),
        })
    }

    fn make(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        maker: AthanorId,
        title: &str,
        key: Option<&CallKey>,
    ) -> Result<SharedThreadId, Refusal> {
        let rows = core.rows_mut(tx);
        let maker = rows.athanor(maker)?.ok_or(NOWHERE)?.person;
        let cap = Settings::of(&rows)?.caps.shared_threads_made;
        if at(cap, rows.threads_made(maker)?) {
            return Err(MADE_ENOUGH);
        }
        let mut row = SharedThreadRow {
            made_under: key.map(|key| key.key().to_owned()),
            ..fresh(tx, maker, ThreadKind::Group, title)?
        };
        rows.add_thread(&row)?;
        give(core, tx, &mut row, maker)?;
        Ok(row.id)
    }

    fn pair(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        one: AthanorId,
        other: PersonId,
    ) -> Result<SharedThreadId, Refusal> {
        let rows = core.rows_mut(tx);
        let one = rows.athanor(one)?.ok_or(NOWHERE)?.person;
        if one == other {
            return Err(PAIR_OF_ONE);
        }
        let_in(&rows, other)?;
        let held = match rows.thread_of_pair(one, other)? {
            Some(row) if row.state == ThreadState::Open => return Ok(row.id),
            Some(row) if row.state == ThreadState::Purging => return Err(ERASING),
            closed => closed,
        };
        let cap = Settings::of(&rows)?.caps.pairs_per_person;
        for person in [one, other] {
            if at(cap, rows.pairs_of(person)?) {
                return Err(PAIRED_ENOUGH);
            }
        }
        let mut row = match held {
            Some(row) => row,
            None => {
                let row = SharedThreadRow {
                    pair_of: Some(paired(one, other)),
                    ..fresh(tx, one, ThreadKind::Pair, "")?
                };
                rows.add_thread(&row)?;
                row
            }
        };
        for person in [one, other] {
            give(core, tx, &mut row, person)?;
        }
        Ok(row.id)
    }

    fn rename(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        title: &str,
    ) -> Result<(), Refusal> {
        let rows = core.rows_mut(tx);
        let mut row = open(&rows, thread)?.ok_or(NOWHERE)?;
        title.clone_into(&mut row.title);
        rows.set_thread(&row)?;
        changes(&rows, thread);
        Ok(())
    }

    fn arrange(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        person: PersonId,
        manner: Manner,
    ) -> Result<(), Refusal> {
        let rows = core.rows_mut(tx);
        let mut seat = rows.seat(thread, person)?.ok_or(NOWHERE)?;
        seat.aqua_listens = manner.aqua_listens.unwrap_or(seat.aqua_listens);
        seat.archived = manner.archived.unwrap_or(seat.archived);
        rows.set_seat(&seat)?;
        // How they sit there is theirs alone.
        rows.signal(SHARED_THREADS);
        Ok(rises_for(&rows, person, SHARED_THREADS)?)
    }

    fn add(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<(), Refusal> {
        let rows = core.rows_mut(tx);
        let mut row = open(&rows, thread)?.ok_or(NOWHERE)?;
        if row.kind == ThreadKind::Pair {
            return Err(PAIR_STAYS);
        }
        let_in(&rows, person)?;
        let seats = rows.seats(thread)?;
        if seats.iter().any(|seat| seat.person == person) {
            return Ok(());
        }
        let cap = Settings::of(&rows)?.caps.seats_per_thread;
        if at(cap, seats.len() as u64) {
            return Err(FULL);
        }
        give(core, tx, &mut row, person)
    }

    fn unseat(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<Unseated, Refusal> {
        let rows = core.rows(tx);
        let mut row = open(&rows, thread)?.ok_or(NOWHERE)?;
        if row.kind == ThreadKind::Pair {
            return Err(PAIR_STAYS);
        }
        match rows.seat(thread, person)? {
            Some(_) => take(core, tx, &mut row, person),
            None => Ok(Unseated { open: true }),
        }
    }

    fn made_under(
        &self,
        rows: &Rows<'_, '_>,
        key: &CallKey,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        let made = rows.thread_made_under(key.person(), key.key())?;
        Ok(made.map(|row| row.id))
    }

    fn between(
        &self,
        rows: &Rows<'_, '_>,
        one: PersonId,
        other: PersonId,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        Ok(rows.thread_of_pair(one, other)?.map(|row| row.id))
    }
}
