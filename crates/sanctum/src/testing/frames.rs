// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rows frames, seats and shares stand on, for a test that hands them
//! out itself, and what ends a frame, as its owner's commit has it.

use super::*;
use crate::frames;
use crate::rows::{
    AthanorRow, Audience, PersonRow, SeatRow, SessionRow, ShareRow, SharedThreadRow, Subject,
    ThreadKind, ThreadState,
};

/// What a commit of its owner's takes away, and frames end with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameEnd {
    Seat(SharedThreadId, PersonId),
    Thread(SharedThreadId),
    Share(ShareId),
    Person(PersonId),
}

/// The home knows each of `callers`: they are let in, their athanor is
/// `athanor_of` them and live, and the session they call in is a row.
pub async fn known(sanctum: &Sanctum, callers: &[&Caller]) {
    let people: Vec<_> = callers
        .iter()
        .filter_map(|caller| Some((caller.person()?, caller.session().cloned())))
        .collect();
    let core = sanctum.core.clone();
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        for (id, session) in people {
            if rows.person(id)?.is_none() {
                rows.add_person(&PersonRow {
                    id,
                    account: format!("@{id}"),
                    administrator: false,
                    admitted: true,
                    rev: 1,
                    log: "{}".to_owned(),
                    read_at: tx.now().0,
                    paused: crate::rows::Paused::No,
                })?;
                rows.add_athanor(&AthanorRow {
                    id: athanor_of(id),
                    person: id,
                    name: ATHANOR.to_owned(),
                    state: AthanorState::Live,
                    rev: 1,
                    archived_at: None,
                })?;
            }
            let Some(session) = session else { continue };
            if rows.session(session.id())?.is_none() {
                let of_its_id = Digest::of(session.id().to_string().as_bytes());
                rows.add_session(&SessionRow {
                    id: session.id(),
                    token: of_its_id,
                    person: id,
                    address: HOME.to_owned(),
                    signer: of_its_id,
                    ingress: Ingress::Loopback,
                    device: None,
                    opened_at: tx.now().0,
                    expires_at: session.expires_at().0,
                    ended: false,
                })?;
            }
        }
        Ok::<_, Refusal>(())
    });
    written.await.expect("the people are written");
}

/// `people`, whom the home knows, sit in `thread` and nobody else does. It is
/// another audience once anyone sits there who did not.
pub async fn sits(sanctum: &Sanctum, thread: SharedThreadId, people: &[PersonId]) {
    let (core, people) = (sanctum.core.clone(), people.to_vec());
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let mut row = match (rows.thread(thread)?, people.first()) {
            (Some(row), _) => row,
            (None, None) => return Ok(()),
            (None, Some(creator)) => {
                let row = SharedThreadRow {
                    id: thread,
                    kind: ThreadKind::Group,
                    title: "Studio".to_owned(),
                    pair_of: None,
                    creator: *creator,
                    state: ThreadState::Open,
                    audience_rev: 0,
                    rev: 1,
                    closed_at: None,
                    made_under: None,
                };
                rows.add_thread(&row)?;
                row
            }
        };
        for seat in rows.seats(thread)? {
            if !people.contains(&seat.person) {
                rows.drop_seat(thread, seat.person)?;
            }
        }
        for person in &people {
            if rows.seat(thread, *person)?.is_none() {
                rows.add_seat(&SeatRow {
                    thread,
                    person: *person,
                    aqua_listens: true,
                    archived: false,
                    seated_at: now,
                    since: row.rev,
                })?;
                row.audience_rev += 1;
            }
        }
        rows.set_thread(&row).map_err(Refusal::from)
    });
    written.await.expect("the seats are written");
}

/// `thread` closes, and whoever sat in it still has their seat, as a pair's
/// two do.
pub async fn closes(sanctum: &Sanctum, thread: SharedThreadId) {
    let core = sanctum.core.clone();
    let written = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        if let Some(mut row) = rows.thread(thread)? {
            row.state = ThreadState::Closed;
            row.closed_at = Some(tx.now().0);
            rows.set_thread(&row)?;
        }
        Ok::<_, Refusal>(())
    });
    written.await.expect("the thread's row is written");
}

/// `owner` shares their tincture `entry` as `share`, with whoever sits in
/// `thread` or, where none is named, with everyone.
pub async fn shares_tincture(
    sanctum: &Sanctum,
    share: ShareId,
    owner: PersonId,
    entry: EntryRef,
    thread: Option<SharedThreadId>,
) {
    let core = sanctum.core.clone();
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let row = ShareRow {
            id: share,
            athanor: athanor_of(owner),
            subject: Subject::Tincture(entry),
            audience: thread.map_or(Audience::Everyone, Audience::Thread),
            cap_each: None,
            cap_all: None,
            live: true,
            made_at: tx.now().0,
        };
        core.rows_mut(tx).add_share(&row)
    });
    written.await.expect("the share is written");
}

/// Ends the frames that end with `what`, in a commit of its own.
pub async fn frames_end(sanctum: &Sanctum, what: FrameEnd) {
    let core = sanctum.core.clone();
    let ended = sanctum.core.store.write(Lane::Control, move |tx| {
        let rows = core.rows_mut(tx);
        match what {
            FrameEnd::Seat(thread, person) => frames::end_of_seat(&rows, thread, person)?,
            // Whoever closes a thread takes each seat away.
            FrameEnd::Thread(thread) => {
                for seat in rows.seats(thread)? {
                    frames::end_of_seat(&rows, thread, seat.person)?;
                }
            }
            FrameEnd::Share(share) => frames::end_of_share(&rows, share, |_| Ok(true))?,
            FrameEnd::Person(person) => frames::end_of_person(&rows, person)?,
        }
        Ok::<_, Refusal>(())
    });
    ended.await.expect("the frames' rows are written");
}
