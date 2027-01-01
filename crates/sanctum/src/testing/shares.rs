// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of shares, and the people and the seats a test
//! of a home's own gate shares among.

use prima::identity::State;
use prima::json;

use super::*;
use crate::handlers::audience_of;
use crate::ops::{ShareAudienceArgs, ShareCreateArgs};
use crate::people::{Belief, Curves};
use crate::rows::{
    AthanorRow, EntryRow, PersonRow, SeatRow, ShareRow, SharedThreadRow, ThreadKind, ThreadState,
};
use crate::shares::{self, NOT_SHARED, Sharing};
use crate::tables::RowsMut;

/// A test's lines are answered by its script, which is offered nothing:
/// nobody shares anything there.
impl Sharing for Allow {
    fn shared(
        &self,
        _rows: &Rows<'_, '_>,
        _belief: Belief,
        _person: PersonId,
        _share: ShareId,
    ) -> Result<Found, Refusal> {
        Err(NOT_SHARED)
    }

    fn count(
        &self,
        _rows: &RowsMut<'_, '_>,
        _share: ShareId,
        _person: PersonId,
        _day: u64,
    ) -> Result<(), Refusal> {
        Err(NOT_SHARED)
    }

    fn end_of(
        &self,
        _rows: &RowsMut<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
    ) -> Result<(), Refusal> {
        Ok(())
    }

    fn end_all(&self, _rows: &RowsMut<'_, '_>, _athanor: AthanorId) -> Result<(), Refusal> {
        Ok(())
    }

    fn end_with(&self, _rows: &RowsMut<'_, '_>, _person: PersonId) -> Result<(), Refusal> {
        Ok(())
    }

    fn offered(
        &self,
        _rows: &Rows<'_, '_>,
        _belief: Belief,
        _person: PersonId,
    ) -> Result<Vec<(ShareRow, EntryRow)>, Refusal> {
        Ok(Vec::new())
    }
}

impl Sharing for Refuse {
    fn shared(
        &self,
        _rows: &Rows<'_, '_>,
        _belief: Belief,
        _person: PersonId,
        _share: ShareId,
    ) -> Result<Found, Refusal> {
        Err(self.why.clone())
    }

    fn count(
        &self,
        _rows: &RowsMut<'_, '_>,
        _share: ShareId,
        _person: PersonId,
        _day: u64,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn end_of(
        &self,
        _rows: &RowsMut<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn end_all(&self, _rows: &RowsMut<'_, '_>, _athanor: AthanorId) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn end_with(&self, _rows: &RowsMut<'_, '_>, _person: PersonId) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn offered(
        &self,
        _rows: &Rows<'_, '_>,
        _belief: Belief,
        _person: PersonId,
    ) -> Result<Vec<(ShareRow, EntryRow)>, Refusal> {
        Err(self.why.clone())
    }
}

/// Makes `account` a person of a home's own rows, with their athanor: who
/// they are once its door let them in. They sign in as anyone does.
pub async fn let_in(sanctum: &Sanctum, account: &Account) -> PersonId {
    static MADE: AtomicU64 = AtomicU64::new(0);
    let person = PersonId::mint(1, numbered(MADE.fetch_add(1, Ordering::Relaxed)));
    let entries = account.log.iter();
    let log: Vec<_> = entries
        .map(|entry| json::read(entry.as_bytes()).expect("a test's log reads"))
        .collect();
    let state = State::walk(&log, &Curves).expect("a test's log is true");
    let log = json::write(&state.to_json());
    admitted(sanctum, person, account.identifier.clone(), log).await;
    person
}

/// Makes `person` one of a home's own rows, with their athanor
/// (`athanor_of`), of an account nobody signs in with.
pub async fn resident(sanctum: &Sanctum, person: PersonId) {
    admitted(sanctum, person, format!("of {person}"), String::new()).await;
}

/// All of `person`'s waits from here on, as once their account could not be
/// read for too long.
pub async fn pauses(sanctum: &Sanctum, person: PersonId) {
    paused(sanctum, person, crate::rows::Paused::All).await;
}

/// The same, of somebody nobody else reaches but by a chat or a webhook: what
/// comes by those waits, and they themselves go on.
pub async fn pauses_from_outside(sanctum: &Sanctum, person: PersonId) {
    paused(sanctum, person, crate::rows::Paused::Reached).await;
}

async fn paused(sanctum: &Sanctum, person: PersonId, how: crate::rows::Paused) {
    let core = sanctum.core.clone();
    let paused = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.person(person)? {
            row.paused = how;
            rows.set_person(&row)?;
        }
        Ok::<_, Refusal>(())
    });
    paused.await.expect("the person's row is written");
}

/// `person`'s account is read again and believed, and what waited goes on.
pub async fn resumes(sanctum: &Sanctum, person: PersonId) {
    let core = sanctum.core.clone();
    let resumed = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        match rows.person(person)? {
            Some(mut row) => {
                row.read_at = tx.now().0;
                crate::people::resume(&rows, row)
            }
            None => Ok(()),
        }
    });
    resumed.await.expect("the person's row is written");
}

/// The home last read `person`'s account `ago_ms` before now.
pub async fn read_before(sanctum: &Sanctum, person: PersonId, ago_ms: u64) {
    let core = sanctum.core.clone();
    let written = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.person(person)? {
            row.read_at = tx.now().0 - ago_ms;
            rows.set_person(&row)?;
        }
        Ok::<_, Refusal>(())
    });
    written.await.expect("the person's row is written");
}

async fn admitted(sanctum: &Sanctum, person: PersonId, account: String, log: String) {
    let core = sanctum.core.clone();
    let made = sanctum.core.store.write(Lane::Normal, move |tx| {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        rows.add_person(&PersonRow {
            id: person,
            account,
            administrator: false,
            admitted: true,
            rev: 1,
            log,
            read_at: now,
            paused: crate::rows::Paused::No,
            closed_after: None,
            unread: false,
        })?;
        rows.add_athanor(&AthanorRow {
            id: athanor_of(person),
            person,
            name: ATHANOR.to_owned(),
            state: AthanorState::Live,
            rev: 1,
            archived_at: None,
        })
    });
    made.await.expect("the person's rows are written");
}

/// Has a home's own rows say that `owner` shares what `asked` names as it
/// says, without anyone's signature and whatever of theirs it is.
pub async fn lend(sanctum: &Sanctum, owner: PersonId, asked: ShareCreateArgs) -> ShareId {
    static MADE: AtomicU64 = AtomicU64::new(0);
    let share = ShareId::mint(1, numbered(MADE.fetch_add(1, Ordering::Relaxed)));
    let core = sanctum.core.clone();
    let made = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let athanor = rows.athanor_of(owner)?.expect("the owner is of the home");
        let caps = asked.caps.as_ref();
        rows.add_share(&ShareRow {
            id: share,
            athanor: athanor.id,
            entry: asked.subject,
            audience: audience_of(&asked.audience),
            cap_each: caps.and_then(|caps| caps.each_person),
            cap_all: caps.and_then(|caps| caps.everyone),
            live: true,
            made_at: tx.now().0,
            revision: 1,
        })?;
        Ok::<_, Refusal>(share)
    });
    made.await.expect("the share's row is written")
}

/// Has a home's own rows share what `asked` names with whom it says from here
/// on, without anyone's signature.
pub async fn lends_to(sanctum: &Sanctum, asked: ShareAudienceArgs) {
    let core = sanctum.core.clone();
    let changed = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let row = rows.share(asked.share)?.expect("the share is there");
        shares::share_with(&rows, row, audience_of(&asked.audience))
    });
    changed.await.expect("the share's row is written");
}

/// Seats `person` in `thread` of a home's own rows, which they open where
/// there is none of that id.
pub async fn seat(sanctum: &Sanctum, thread: SharedThreadId, person: PersonId) {
    let core = sanctum.core.clone();
    let seated = sanctum.core.store.write(Lane::Normal, move |tx| {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let there = rows.thread(thread)?;
        if there.is_none() {
            rows.add_thread(&SharedThreadRow {
                id: thread,
                kind: ThreadKind::Group,
                title: "A thread".to_owned(),
                pair_of: None,
                creator: person,
                state: ThreadState::Open,
                audience_rev: 1,
                rev: 1,
                closed_at: None,
                made_under: None,
            })?;
        }
        rows.add_seat(&SeatRow {
            thread,
            person,
            aqua_listens: false,
            archived: false,
            seated_at: now,
            since: there.map_or(1, |row| row.rev),
        })?;
        Ok::<_, Refusal>(())
    });
    seated.await.expect("the seat's row is written");
}

/// Takes that seat away again. The thread closes with the last of them.
pub async fn unseat(sanctum: &Sanctum, thread: SharedThreadId, person: PersonId) {
    let core = sanctum.core.clone();
    let left = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        rows.drop_seat(thread, person)?;
        let emptied = rows.seats(thread)?.is_empty();
        if let Some(mut row) = rows.thread(thread)?.filter(|_| emptied) {
            (row.state, row.closed_at) = (ThreadState::Closed, Some(tx.now().0));
            rows.set_thread(&row)?;
        }
        Ok::<_, Refusal>(())
    });
    left.await.expect("the seat's row is dropped");
}
