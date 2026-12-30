// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of shares, and the people and the seats a test
//! of a home's own gate shares among.

use prima::identity::State;
use prima::json;

use super::*;
use crate::handlers::audience_of;
use crate::ops::ShareCreateArgs;
use crate::people::{Belief, Curves};
use crate::rows::{
    AthanorRow, EntryRow, PersonRow, SeatRow, ShareRow, SharedThreadRow, Subject, ThreadKind,
    ThreadState,
};
use crate::shares::Sharing;
use crate::tables::RowsMut;

/// A share a test made: whose it is, what it is of where the test said, and
/// whom it is with.
pub(super) struct Lent {
    owner: PersonId,
    subject: Option<Subject>,
    with: BTreeSet<PersonId>,
}

impl Rights {
    /// Has `owner` share `share` with each of `with`: `Shares::enter` lets
    /// them into the owner's athanor by it, and nobody else.
    pub fn share(&self, share: ShareId, owner: PersonId, with: impl IntoIterator<Item = PersonId>) {
        self.lend(share, owner, None, with);
    }

    /// The same, of what `subject` names: it ends when that does, as
    /// `Shares::revoke_of` and `Vault::revoke` have it.
    pub fn share_of(
        &self,
        share: ShareId,
        owner: PersonId,
        subject: &str,
        with: impl IntoIterator<Item = PersonId>,
    ) {
        let subject = Subject::parse(subject).expect("a test shares a thing that has a name");
        self.lend(share, owner, Some(subject), with);
    }

    fn lend(
        &self,
        share: ShareId,
        owner: PersonId,
        subject: Option<Subject>,
        with: impl IntoIterator<Item = PersonId>,
    ) {
        let lent = Lent {
            owner,
            subject,
            with: with.into_iter().collect(),
        };
        lock(&self.0).shares.insert(share, lent);
    }

    /// `share` is revoked.
    pub fn end_share(&self, share: ShareId) {
        lock(&self.0).shares.remove(&share);
    }
}

impl Allow {
    /// The owner of `share`, if a test has it be with `person`.
    fn lent(&self, person: PersonId, share: ShareId) -> Result<Found, Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.shares.get(&share).filter(|lent| {
            lent.with.contains(&person)
                && !taken.denied.contains(&lent.owner)
                && !taken.denied.contains(&person)
        });
        let owner = held.ok_or(NOT_SEATED)?.owner;
        Ok(Found {
            person: owner,
            athanor: athanor_of(owner),
            via: None,
            standing: REV,
        })
    }
}

impl Sharing for Allow {
    fn shared(
        &self,
        _rows: &Rows<'_, '_>,
        _belief: Belief,
        person: PersonId,
        share: ShareId,
    ) -> Result<Found, Refusal> {
        self.lent(person, share)
    }

    /// A test's shares have no caps.
    fn count(
        &self,
        _rows: &RowsMut<'_, '_>,
        share: ShareId,
        person: PersonId,
        _day: u64,
    ) -> Result<(), Refusal> {
        self.lent(person, share).map(drop)
    }

    fn end_of(
        &self,
        _rows: &RowsMut<'_, '_>,
        athanor: AthanorId,
        subject: &Subject,
    ) -> Result<(), Refusal> {
        let ends = |lent: &Lent| {
            let of = lent.subject.as_ref();
            athanor_of(lent.owner) == athanor && of.is_some_and(|of| subject.holds(of))
        };
        lock(&self.rights.0).shares.retain(|_, lent| !ends(lent));
        Ok(())
    }

    fn end_all(&self, _rows: &RowsMut<'_, '_>, athanor: AthanorId) -> Result<(), Refusal> {
        let mut taken = lock(&self.rights.0);
        taken
            .shares
            .retain(|_, lent| athanor_of(lent.owner) != athanor);
        Ok(())
    }

    /// A test's lines are answered by its script, which is offered nothing.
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
        _subject: &Subject,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn end_all(&self, _rows: &RowsMut<'_, '_>, _athanor: AthanorId) -> Result<(), Refusal> {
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
        let subject = Subject::parse(&asked.subject).expect("a thing has a name");
        let caps = asked.caps.as_ref();
        rows.add_share(&ShareRow {
            id: share,
            athanor: athanor.id,
            subject,
            audience: audience_of(&asked.audience),
            cap_each: caps.and_then(|caps| caps.each_person),
            cap_all: caps.and_then(|caps| caps.everyone),
            live: true,
            made_at: tx.now().0,
        })?;
        Ok::<_, Refusal>(share)
    });
    made.await.expect("the share's row is written")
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
