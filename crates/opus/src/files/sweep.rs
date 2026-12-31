// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is done of transfers with nobody there: an offer whose time came is
//! ended, and an accepted file that whoever accepted it left on its way is
//! put in its place.
//!
//! The home's own list says which there are, and whose (`opus_file_sweeps`).
//! An offer is ended as its sender's wherever they sit by now, and an
//! acceptance goes on once its person's rows are entered.

use std::time::Duration;

use arca::{HomeTx, Lane, Record, Row, StoreError, Value};
use prima::task::{Exit, Work};
use prima::{Class, Generation, OfferId, PersonId, Reason, Refusal, Revision, RunId, ScopeId};

use super::offers::is_over;
use super::receipts::{CLAIM_MS, NOT_YOURS};
use super::{CORRUPT, Files, Transfers, id, natural, stored};
use crate::Opus;
use crate::rows::optional;
use crate::tables::{
    ADD_SWEEP, DROP_SWEEP, DUE_SWEEPS, END_OFFER, OFFERS_BEFORE, OpusTables, PUT_OFF,
};

/// How often the list is looked at.
const SWEEP_EVERY: Duration = Duration::from_secs(30);
/// How long what could not be done is left before it is tried again: its
/// person may be let in again, sit there again, or have made room.
const AGAIN_MS: u64 = 10 * 60 * 1_000;

/// How much of the list is taken at a time.
const AT_ONCE: usize = 64;

const NOT_ITS_PLACE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("transfer_misplaced"),
    "Something went wrong.",
);

/// What is waited for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    /// The end of an open offer.
    Offer,
    /// The files of an acceptance.
    Receipt,
}

impl Kind {
    const fn name(self) -> &'static str {
        match self {
            Self::Offer => "offer",
            Self::Receipt => "receipt",
        }
    }
}

/// What is due, and how it is seen to.
struct Due {
    offer: OfferId,
    scope: ScopeId,
    person: PersonId,
    /// As what the files of an acceptance go on. None for an offer.
    accepted: Option<Transfers>,
}

impl Due {
    const fn kind(&self) -> Kind {
        match self.accepted {
            Some(_) => Kind::Receipt,
            None => Kind::Offer,
        }
    }
}

impl Record for Due {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let person = id(row, "person_id", PersonId::parse)?;
        let accepted = match optional(row, "run_id")? {
            None => None,
            Some(run) => Some(Transfers {
                person,
                run: RunId::parse(&run).map_err(|_| CORRUPT)?,
                attempt: Generation::new(natural(row, "generation")?).ok_or(CORRUPT)?,
            }),
        };
        Ok(Self {
            offer: id(row, "offer_id", OfferId::parse)?,
            scope: id(row, "scope_id", ScopeId::parse)?,
            person,
            accepted,
        })
    }
}

/// Has the sweep end `offer` once its time comes, unless one of the two it is
/// `between`, its sender first, leaves `thread` before. That is at the
/// revision `at` as it is made.
pub(super) fn offered(
    home: &HomeTx<'_, '_, OpusTables>,
    offer: OfferId,
    (thread, at): (ScopeId, Revision),
    between: [PersonId; 2],
    due_at: u64,
) -> Result<(), StoreError> {
    let (offer, thread) = (offer.to_string(), thread.to_string());
    let [sender, recipient] = between.map(|it| it.to_string());
    let row = [
        ("kind", Value::Text(Kind::Offer.name())),
        ("offer_id", Value::Text(&offer)),
        ("scope_id", Value::Text(&thread)),
        ("person_id", Value::Text(&sender)),
        ("recipient", Value::Text(&recipient)),
        ("thread_rev", stored(at.0)),
        ("run_id", Value::Null),
        ("generation", Value::Null),
        ("due_at", stored(due_at)),
    ];
    home.run(ADD_SWEEP, row).map(drop)
}

/// Has the sweep put the files of `offer` in their place at `due_at`, which
/// `whose` person accepted into their athanor `own`.
pub(super) fn accepted(
    home: &HomeTx<'_, '_, OpusTables>,
    offer: OfferId,
    own: ScopeId,
    whose: &Transfers,
    due_at: u64,
) -> Result<(), StoreError> {
    let (offer, own) = (offer.to_string(), own.to_string());
    let (person, run) = (whose.person.to_string(), whose.run.to_string());
    let row = [
        ("kind", Value::Text(Kind::Receipt.name())),
        ("offer_id", Value::Text(&offer)),
        ("scope_id", Value::Text(&own)),
        ("person_id", Value::Text(&person)),
        ("recipient", Value::Null),
        ("thread_rev", Value::Null),
        ("run_id", Value::Text(&run)),
        ("generation", stored(whose.attempt.get())),
        ("due_at", stored(due_at)),
    ];
    home.run(ADD_SWEEP, row).map(drop)
}

/// There is nothing left to see to.
pub(super) fn settled(
    home: &HomeTx<'_, '_, OpusTables>,
    kind: Kind,
    offer: OfferId,
) -> Result<(), StoreError> {
    let offer = offer.to_string();
    let which = [
        ("kind", Value::Text(kind.name())),
        ("offer_id", Value::Text(&offer)),
    ];
    home.run(DROP_SWEEP, which).map(drop)
}

struct Named(OfferId);

impl Record for Named {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        id(row, "offer_id", OfferId::parse).map(Self)
    }
}

/// Up to `most` of the offers that are open in `thread`, to or by `person`,
/// and were made before the thread was at `until`.
pub(super) fn offers_before(
    home: &HomeTx<'_, '_, OpusTables>,
    (thread, until): (ScopeId, Revision),
    person: PersonId,
    most: usize,
) -> Result<Vec<OfferId>, StoreError> {
    let (thread, person) = (thread.to_string(), person.to_string());
    let which = [
        ("scope_id", Value::Text(&thread)),
        ("person_id", Value::Text(&person)),
        ("thread_rev", stored(until.0)),
        ("most", stored(most as u64)),
    ];
    let found: Vec<Named> = home.many(OFFERS_BEFORE, which)?;
    Ok(found.into_iter().map(|offer| offer.0).collect())
}

impl Opus {
    /// Sees to every transfer whose time has come, and to the runs that are
    /// over, now and every so often, until its token is
    /// cancelled.
    pub(crate) fn sweeps(&self) -> Work {
        let opus = self.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            Box::pin(async move {
                // Whose runs were looked after last.
                let mut last = None;
                loop {
                    let files = opus.files().sweep().await;
                    for swept in [files, opus.looks_after_runs(&mut last).await] {
                        // Another process has the home, and sees to it.
                        if swept.is_err_and(|why| why.class == Class::NotOwner) {
                            return Exit::Done;
                        }
                    }
                    let waits = tokio::time::timeout(SWEEP_EVERY, token.cancelled());
                    if waits.await.is_ok() {
                        return Exit::Done;
                    }
                }
            })
        })
    }
}

impl Files<'_> {
    /// Sees to everything that is due. What cannot be done is left for a
    /// while, and keeps nothing else waiting.
    pub(super) async fn sweep(&self) -> Result<(), Refusal> {
        let store = self.opus.sanctum.store();
        loop {
            let due = store.read(|tx| {
                let which = [
                    ("due_at", stored(tx.now().0)),
                    ("most", stored(AT_ONCE as u64)),
                ];
                Ok::<Vec<Due>, Refusal>(tx.home::<OpusTables>().many(DUE_SWEEPS, which)?)
            });
            let due = due.await?;
            let more = due.len() == AT_ONCE;
            for due in due {
                let done = match due.accepted {
                    None => self.expires(&due).await,
                    Some(whose) => self.land(whose, due.offer).await,
                };
                if let Err(why) = done {
                    // Whoever is at it is given the time they have.
                    let again = if why == NOT_YOURS { CLAIM_MS } else { AGAIN_MS };
                    self.put_off(due.kind(), due.offer, again).await?;
                }
            }
            if !more {
                return Ok(());
            }
        }
    }

    /// Ends an offer whose time came as its sender's, whether or not they sit
    /// in its thread or are let in here any more.
    async fn expires(&self, due: &Due) -> Result<(), Refusal> {
        let ScopeId::Shared(thread) = due.scope else {
            return Err(NOT_ITS_PLACE);
        };
        let (sender, offer) = (due.person, due.offer);
        let sanctum = self.opus.sanctum.clone();
        let ended = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let whose = (thread, sender);
            let threads = sanctum.shared_threads();
            // It is open and due by its own rows too: whatever ends one takes
            // it off the list.
            let due = threads.due(tx, END_OFFER, whose, &offer.to_string())?;
            tx.end(due.ok_or(NOT_ITS_PLACE)?)?;
            is_over(tx, offer)
        });
        ended.await
    }

    /// Leaves what could not be done for a while.
    async fn put_off(&self, kind: Kind, offer: OfferId, again: u64) -> Result<(), Refusal> {
        let put_off = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let offer = offer.to_string();
            let until = [
                ("due_at", stored(tx.now().0 + again)),
                ("kind", Value::Text(kind.name())),
                ("offer_id", Value::Text(&offer)),
            ];
            tx.home::<OpusTables>().run(PUT_OFF, until)?;
            Ok(())
        });
        put_off.await
    }
}
