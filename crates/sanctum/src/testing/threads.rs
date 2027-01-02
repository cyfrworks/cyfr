// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of seats, and what a test does to the shared
//! threads of a home that decides by its rows.

use std::collections::btree_map::Entry;
use std::ops::Range;

use super::*;
use crate::gate::CallKey;
use crate::ops::settings::Caps;
use crate::ops::shared_thread::{Sitting, SittingKind};
use crate::rows::{AthanorRow, PersonRow, SharedThreadRow, ThreadKind, ThreadState};
use crate::settings::Settings;
use crate::shared_threads::{
    Manner, NO_PERSON, OTHERS, PAIR_OF_ONE, PAIR_STAYS, SHARED_THREADS, Seated, Seats, Unseated,
    changes, drawn, rises_for, seat_changed, unseat_everywhere,
};
use crate::tables::paired;

/// The shared threads of a test's home: those of `people()`, and each that a
/// test makes. A change of them is so at once, whatever comes of the
/// transaction it is asked in.
pub(super) struct Threads(BTreeMap<SharedThreadId, Room>);

/// One of them.
struct Room {
    /// The two it is of, for a pair.
    pair: Option<(PersonId, PersonId)>,
    /// The call that made it, by its key.
    made_under: Option<CallKey>,
    /// Everyone who sits there, and the revision that seated them.
    seats: BTreeMap<PersonId, u64>,
    /// Rises whenever who sits there changes.
    rev: u64,
}

impl Room {
    fn seat(&mut self, person: PersonId) {
        if let Entry::Vacant(seat) = self.seats.entry(person) {
            self.rev += 1;
            seat.insert(self.rev);
        }
    }

    fn unseat(&mut self, person: PersonId) {
        self.rev += u64::from(self.seats.remove(&person).is_some());
    }

    fn standing(&self) -> StandingRev {
        StandingRev(Revision(self.rev))
    }
}

impl Default for Threads {
    fn default() -> Self {
        let People {
            seated,
            thread,
            pair,
            ..
        } = people();
        let [one, other, _] = seated;
        let room = |pair, seats: &[PersonId]| Room {
            pair,
            made_under: None,
            seats: seats.iter().map(|it| (*it, REV.0.0)).collect(),
            rev: REV.0.0,
        };
        let group = (thread, room(None, &seated));
        let pair = (pair, room(Some(paired(one, other)), &[one, other]));
        Self([group, pair].into())
    }
}

impl Threads {
    pub(super) fn seat(&mut self, person: PersonId, thread: SharedThreadId) {
        if let Some(room) = self.0.get_mut(&thread) {
            room.seat(person);
        }
    }

    pub(super) fn unseat(&mut self, person: PersonId, thread: SharedThreadId) -> Revision {
        let room = self.0.get_mut(&thread).expect("the thread is one");
        room.unseat(person);
        Revision(room.rev)
    }

    pub(super) fn sits(&self, person: PersonId, thread: SharedThreadId) -> bool {
        let room = self.0.get(&thread);
        room.is_some_and(|room| room.seats.contains_key(&person))
    }

    fn between(&self, one: PersonId, other: PersonId) -> Option<SharedThreadId> {
        let two = Some(paired(one, other));
        let mut rooms = self.0.iter();
        rooms.find_map(|(id, room)| (room.pair == two).then_some(*id))
    }
}

impl Allow {
    /// Whose `athanor` is.
    fn owner(&self, athanor: AthanorId) -> Result<PersonId, Refusal> {
        let mut all = self.people.all();
        let owner = all.find(|person| athanor_of(*person) == athanor);
        owner.ok_or(NOT_SEATED)
    }

    fn lets_in(&self, person: PersonId) -> Result<(), Refusal> {
        let known = self.people.all().any(|it| it == person);
        if known && !lock(&self.rights.0).denied.contains(&person) {
            Ok(())
        } else {
            Err(NO_PERSON)
        }
    }

    /// Changes the group `thread`. Nobody is added to a pair, nor taken out
    /// of one.
    fn group<T>(
        &self,
        thread: SharedThreadId,
        change: impl FnOnce(&mut Room) -> T,
    ) -> Result<T, Refusal> {
        let mut taken = lock(&self.rights.0);
        let room = taken.threads.0.get_mut(&thread).ok_or(NOT_SEATED)?;
        if room.pair.is_some() {
            return Err(PAIR_STAYS);
        }
        Ok(change(room))
    }
}

/// Lets everyone do with a thread they sit in what a home would, and caps
/// nothing.
impl Seats for Allow {
    fn seated(
        &self,
        _rows: &Rows<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        let taken = lock(&self.rights.0);
        let room = taken.threads.0.get(&thread);
        let room = room.filter(|room| room.seats.contains_key(&person));
        room.map(Room::standing).ok_or(NOT_SEATED)
    }

    fn sits_in(
        &self,
        _rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<(SharedThreadId, StandingRev)>, Refusal> {
        let taken = lock(&self.rights.0);
        let rooms = taken.threads.0.iter();
        let rooms = rooms.filter(|(_, room)| room.seats.contains_key(&person));
        Ok(rooms.map(|(id, room)| (*id, room.standing())).collect())
    }

    fn seats_of(
        &self,
        rows: &Rows<'_, '_>,
        person: PersonId,
    ) -> Result<Vec<SharedThreadId>, Refusal> {
        let sits_in = self.sits_in(rows, person)?.into_iter();
        Ok(sits_in.map(|(thread, _)| thread).collect())
    }

    fn sitting(
        &self,
        _rows: &Rows<'_, '_>,
        thread: SharedThreadId,
    ) -> Result<Vec<(Seated, StandingRev)>, Refusal> {
        let taken = lock(&self.rights.0);
        let Some(room) = taken.threads.0.get(&thread) else {
            return Ok(Vec::new());
        };
        // Whoever is let in no more sits nowhere.
        let seats = room.seats.iter();
        let seats = seats.filter(|(person, _)| !taken.denied.contains(person));
        let seated = |(person, since): (&PersonId, &u64)| Seated {
            person: *person,
            since: Revision(*since),
        };
        Ok(seats.map(|it| (seated(it), room.standing())).collect())
    }

    fn how(
        &self,
        rows: &Rows<'_, '_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<Sitting, Refusal> {
        let seats = self.sitting(rows, thread)?;
        let others = seats.iter().map(|(seated, _)| seated.person);
        let taken = lock(&self.rights.0);
        let room = taken.threads.0.get(&thread).ok_or(NOT_SEATED)?;
        Ok(Sitting {
            aqua_listens: taken.listens.contains(&(person, thread)),
            archived: false,
            kind: match room.pair {
                None => SittingKind::Group,
                Some(_) => SittingKind::Pair,
            },
            others: others.filter(|it| *it != person).take(OTHERS).collect(),
            seated: seats.len() as u64,
            thread,
            // Whatever a test calls one is not kept.
            title: room.pair.is_none().then(|| "A shared thread".to_owned()),
        })
    }

    fn make(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        maker: AthanorId,
        _title: &str,
        key: Option<&CallKey>,
    ) -> Result<SharedThreadId, Refusal> {
        let (maker, id) = (self.owner(maker)?, drawn(tx)?);
        let room = Room {
            pair: None,
            made_under: key.cloned(),
            seats: [(maker, REV.0.0)].into(),
            rev: REV.0.0,
        };
        lock(&self.rights.0).threads.0.insert(id, room);
        seat_changed(&core.rows_mut(tx), (id, REV.0.0), maker, true)?;
        Ok(id)
    }

    fn pair(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        one: AthanorId,
        other: PersonId,
    ) -> Result<SharedThreadId, Refusal> {
        let one = self.owner(one)?;
        if one == other {
            return Err(PAIR_OF_ONE);
        }
        self.lets_in(other)?;
        let mut taken = lock(&self.rights.0);
        let id = match taken.threads.between(one, other) {
            Some(id) => id,
            None => drawn(tx)?,
        };
        let room = taken.threads.0.entry(id).or_insert_with(|| Room {
            pair: Some(paired(one, other)),
            made_under: None,
            seats: BTreeMap::new(),
            rev: REV.0.0,
        });
        // One both sit in is open, and is found as it is.
        let rows = core.rows_mut(tx);
        for person in [one, other] {
            if !room.seats.contains_key(&person) {
                room.seat(person);
                seat_changed(&rows, (id, room.rev), person, true)?;
            }
        }
        Ok(id)
    }

    fn rename(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        _title: &str,
    ) -> Result<(), Refusal> {
        changes(&core.rows_mut(tx), thread);
        Ok(())
    }

    fn arrange(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        _thread: SharedThreadId,
        person: PersonId,
        _manner: Manner,
    ) -> Result<(), Refusal> {
        let rows = core.rows_mut(tx);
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
        self.group(thread, |_| ())?;
        self.lets_in(person)?;
        let rose = self.group(thread, |room| {
            let before = room.rev;
            room.seat(person);
            (room.rev > before).then_some(room.rev)
        })?;
        if let Some(rev) = rose {
            seat_changed(&core.rows_mut(tx), (thread, rev), person, true)?;
        }
        Ok(())
    }

    fn unseat(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        thread: SharedThreadId,
        person: PersonId,
    ) -> Result<Unseated, Refusal> {
        let (rose, open) = self.group(thread, |room| {
            let before = room.rev;
            room.unseat(person);
            let rose = (room.rev > before).then_some(room.rev);
            (rose, !room.seats.is_empty())
        })?;
        if let Some(rev) = rose {
            core.rights.end_seat(tx, person, thread);
            seat_changed(&core.rows_mut(tx), (thread, rev), person, false)?;
        }
        Ok(Unseated { open })
    }

    fn made_under(
        &self,
        _rows: &Rows<'_, '_>,
        key: &CallKey,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        let taken = lock(&self.rights.0);
        let mut rooms = taken.threads.0.iter();
        let made = |room: &Room| room.made_under.as_ref() == Some(key);
        Ok(rooms.find_map(|(id, room)| made(room).then_some(*id)))
    }

    fn between(
        &self,
        _rows: &Rows<'_, '_>,
        one: PersonId,
        other: PersonId,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        Ok(lock(&self.rights.0).threads.between(one, other))
    }
}

impl Seats for Refuse {
    fn seated(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        Err(self.why.clone())
    }

    fn sits_in(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
    ) -> Result<Vec<(SharedThreadId, StandingRev)>, Refusal> {
        Err(self.why.clone())
    }

    fn seats_of(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
    ) -> Result<Vec<SharedThreadId>, Refusal> {
        Err(self.why.clone())
    }

    fn sitting(
        &self,
        _rows: &Rows<'_, '_>,
        _thread: SharedThreadId,
    ) -> Result<Vec<(Seated, StandingRev)>, Refusal> {
        Err(self.why.clone())
    }

    fn how(
        &self,
        _rows: &Rows<'_, '_>,
        _thread: SharedThreadId,
        _person: PersonId,
    ) -> Result<Sitting, Refusal> {
        Err(self.why.clone())
    }

    fn make(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _maker: AthanorId,
        _title: &str,
        _key: Option<&CallKey>,
    ) -> Result<SharedThreadId, Refusal> {
        Err(self.why.clone())
    }

    fn pair(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _one: AthanorId,
        _other: PersonId,
    ) -> Result<SharedThreadId, Refusal> {
        Err(self.why.clone())
    }

    fn rename(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _thread: SharedThreadId,
        _title: &str,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn arrange(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _thread: SharedThreadId,
        _person: PersonId,
        _manner: Manner,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn add(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _thread: SharedThreadId,
        _person: PersonId,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn unseat(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _thread: SharedThreadId,
        _person: PersonId,
    ) -> Result<Unseated, Refusal> {
        Err(self.why.clone())
    }

    fn made_under(
        &self,
        _rows: &Rows<'_, '_>,
        _key: &CallKey,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        Err(self.why.clone())
    }

    fn between(
        &self,
        _rows: &Rows<'_, '_>,
        _one: PersonId,
        _other: PersonId,
    ) -> Result<Option<SharedThreadId>, Refusal> {
        Err(self.why.clone())
    }
}

/// A shared thread as a home's rows have it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeptThread {
    pub pair: bool,
    pub title: String,
    pub open: bool,
    pub closed_at: Option<u64>,
    pub audience_rev: u64,
    pub rev: u64,
    /// Everyone who sits there, whether their Aqua listens, and whether they
    /// put the thread away.
    pub seats: Vec<(PersonId, bool, bool)>,
}

/// Every one of `threads` that `sanctum` keeps.
pub async fn kept_threads(
    sanctum: &Sanctum,
    threads: Vec<SharedThreadId>,
) -> BTreeMap<SharedThreadId, KeptThread> {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let (rows, mut kept) = (core.rows(tx), BTreeMap::new());
        for id in threads {
            let Some(row) = rows.thread(id)? else {
                continue;
            };
            let seats = rows.seats(id)?.into_iter();
            let thread = KeptThread {
                pair: row.kind == ThreadKind::Pair,
                title: row.title,
                open: row.state == ThreadState::Open,
                closed_at: row.closed_at,
                audience_rev: row.audience_rev,
                rev: row.rev,
                seats: seats
                    .map(|seat| (seat.person, seat.aqua_listens, seat.archived))
                    .collect(),
            };
            kept.insert(id, thread);
        }
        Ok::<_, Refusal>(kept)
    });
    read.await.expect("the threads are read")
}

/// The account `person`, whom the home knows, is of.
pub async fn account(sanctum: &Sanctum, person: PersonId) -> String {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let known = core.rows(tx).person(person)?;
        Ok::<_, Refusal>(known.map(|row| row.account))
    });
    let known = read.await.expect("the home's people are read");
    known.expect("they are of the home")
}

/// The revision whoever came in by `account` is at, as an administrator is shown
/// it, or 0 where nobody has.
pub async fn revision(sanctum: &Sanctum, account: &str) -> u64 {
    let (core, account) = (sanctum.core.clone(), account.to_owned());
    let read = sanctum.core.store.read(move |tx| {
        let known = core.rows(tx).person_of(&account)?;
        Ok::<_, Refusal>(known.map_or(0, |row| row.rev))
    });
    read.await.expect("the home's people are read")
}

/// The account of `neighbour`'s `number`.
pub fn neighbours_account(number: u64) -> String {
    format!("per_{number:064x}")
}

/// Someone the home lets in, with an athanor of their own, who never signed
/// in: what the door's rows come to, without the door. Each `number` is
/// another person.
pub async fn neighbour(sanctum: &Sanctum, number: u64) -> PersonId {
    let core = sanctum.core.clone();
    let id = PersonId::mint(1, numbered(number));
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        rows.add_person(&PersonRow {
            id,
            account: neighbours_account(number),
            administrator: false,
            admitted: true,
            rev: 1,
            log: "[]".to_owned(),
            read_at: tx.now().0,
            paused: crate::rows::Paused::No,
            closed_after: None,
            unread: false,
        })?;
        rows.add_athanor(&AthanorRow {
            id: athanor_of(id),
            person: id,
            name: ATHANOR.to_owned(),
            state: AthanorState::Live,
            rev: 1,
            archived_at: None,
        })
        .map_err(Refusal::from)
    });
    written.await.expect("the person's rows are written");
    id
}

/// `person`, by a device of theirs.
pub fn by_device(person: PersonId) -> Caller {
    let caller = PersonCaller {
        person,
        ingress: Ingress::Loopback,
        session: None,
        device: None,
    };
    caller.into()
}

/// The most of each the home lets anyone have, from here on.
pub async fn cap(sanctum: &Sanctum, caps: Caps) {
    let core = sanctum.core.clone();
    let kept = sanctum.core.store.write(Lane::Normal, move |tx| {
        Settings::keep(&core.rows_mut(tx), &caps).map(drop)
    });
    kept.await.expect("the settings are written");
}

/// `thread` is being erased from here on, whoever its rows still seat.
pub async fn erasing(sanctum: &Sanctum, thread: SharedThreadId) {
    let core = sanctum.core.clone();
    let begun = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.thread(thread)? {
            row.state = ThreadState::Purging;
            rows.set_thread(&row)?;
        }
        Ok::<_, Refusal>(())
    });
    begun.await.expect("the thread's row is written");
}

/// Takes every seat of `person`'s away, as the commit in which they leave
/// the home does.
pub async fn unseated(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let left = sanctum.core.store.write(Lane::Control, move |tx| {
        unseat_everywhere(&core, tx, person)
    });
    left.await.expect("the seats' rows are written");
}

/// `person` has a closed pair for each of `numbers`, with someone the home
/// does not know. Their ids come before that of any thread made since.
pub async fn closed_pairs(
    sanctum: &Sanctum,
    person: PersonId,
    numbers: Range<u64>,
) -> Vec<SharedThreadId> {
    let core = sanctum.core.clone();
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let pairs = numbers.map(|number| {
            let id = SharedThreadId::mint(0, numbered(number));
            rows.add_thread(&SharedThreadRow {
                id,
                kind: ThreadKind::Pair,
                title: String::new(),
                pair_of: Some(paired(person, PersonId::mint(0, numbered(number)))),
                creator: person,
                state: ThreadState::Closed,
                audience_rev: 1,
                rev: 1,
                closed_at: Some(tx.now().0),
                made_under: None,
            })?;
            Ok::<_, arca::StoreError>(id)
        });
        pairs.collect::<Result<Vec<_>, _>>()
    });
    written.await.expect("the pairs are written")
}
