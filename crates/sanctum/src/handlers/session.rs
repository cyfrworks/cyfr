// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sessions: where a person is signed in, signing out, and what a device
//! unlocks and locks.

use arca::{EitherRead, Lane, ReadTx};
use prima::device::unlock::{Unlock, challenged, read_lock};
use prima::json::{self, Document, Value, object};
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{Class, PersonId, Reason, Refusal, ScopeId, Seq};

use crate::devices::{begins, locks, proves};
use crate::gate::malformed;
use crate::ops::session::{Device, DeviceState as State, Others, Session, SessionChangesSubject};
use crate::ops::{
    SessionChanges, SessionEnd, SessionEndAnswer, SessionHandlers, SessionList, SessionListAnswer,
    SessionLock, SessionLockAnswer, SessionUnlock, SessionUnlockAnswer, SessionWhose,
    SessionWhoseAnswer,
};
use crate::people::{SESSIONS, end_session};
use crate::projection::{Picture, Telling, projects};
use crate::rows::{DeviceRow, DeviceState, SessionRow};
use crate::tables::Rows;
use crate::{Admitted, Event, Grant, Sanctum, Source};

/// The most sessions, and the most devices, one page says.
pub(super) const MAX_LISTED: usize = 64;

const NO_SESSION: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("no_session"),
    "You are not signed in by a session here.",
);
const UNSAID: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("answer_unwritable"),
    "Something went wrong.",
);

/// The arguments of a call as the device's own protocol reads them.
fn args(proof: Option<&Document>) -> Value {
    match proof {
        Some(proof) => object([("proof", proof.value().clone())]),
        None => object([]),
    }
}

/// What the device's own protocol answers, as the catalog declares it.
fn said(answer: &Value) -> Result<SessionUnlockAnswer, Refusal> {
    serde_json::from_str(&json::write(answer)).map_err(|_| UNSAID)
}

/// A device that is let in, is suspended or was removed. One that waits is
/// asked about elsewhere.
fn listed(row: DeviceRow) -> Option<Device> {
    let state = match row.state {
        DeviceState::Waiting => return None,
        DeviceState::Admitted => State::Admitted,
        DeviceState::Removed if row.suspended => State::Suspended,
        DeviceState::Removed => State::Removed,
    };
    Some(Device {
        at: row.at,
        calls_itself: row.calls_itself,
        device: row.kid.to_string(),
        name: row.name,
        state,
    })
}

/// The sessions of `person` that go on at `now`, the newest first.
fn going_on(rows: &Rows<'_, '_>, person: PersonId, now: u64) -> Result<Vec<SessionRow>, Refusal> {
    let mut sessions = rows.sessions_of(person)?;
    sessions.retain(|row| now < row.expires_at);
    sessions.sort_by_key(|row| std::cmp::Reverse((row.opened_at, row.id)));
    Ok(sessions)
}

impl SessionHandlers for Sanctum {
    fn end(&self, call: Admitted<SessionEnd>) -> BoxFuture<'_, Result<SessionEndAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.enter(tx)?);
            // A device is in none: it locks what it unlocked.
            call.session().ok_or(NO_SESSION)?;
            let row = core.rows(tx).session(call.args().session)?;
            // Anybody else's is no session to them.
            let own = row.filter(|row| row.person == call.person());
            let row = own.ok_or(NO_SESSION)?;
            end_session(&core, tx, row)?;
            Ok(SessionEndAnswer::Ended {})
        }))
    }

    fn whose(
        &self,
        call: Admitted<SessionWhose>,
    ) -> BoxFuture<'_, Result<SessionWhoseAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let person = core.rows(tx).person(call.person())?.ok_or(NO_SESSION)?;
            Ok(SessionWhoseAnswer::Whose {
                account: person.account,
            })
        }))
    }

    fn list(
        &self,
        call: Admitted<SessionList>,
    ) -> BoxFuture<'_, Result<SessionListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let (rows, now) = (core.rows(tx), tx.now().0);
            let here = call.session().map(|session| session.id());
            let mut sessions = going_on(&rows, call.person(), now)?;
            // The one that asks is said however many there are after it.
            if let Some(at) = sessions.iter().position(|row| Some(row.id) == here)
                && at >= MAX_LISTED
            {
                sessions.swap(at, MAX_LISTED - 1);
            }
            sessions.truncate(MAX_LISTED);
            let sessions = sessions.into_iter().map(|row| Session {
                address: row.address,
                device: row.device.map(|kid| kid.to_string()),
                expires_at: row.expires_at,
                here: Some(row.id) == here,
                opened_at: row.opened_at,
                session: row.id,
            });
            let devices = rows.devices_of(call.person())?.into_iter();
            let mut devices: Vec<_> = devices.filter_map(listed).collect();
            // What may act, or may again, is before what is only history.
            devices.sort_by(|one, other| {
                let place = |it: &Device| (it.state == State::Removed, std::cmp::Reverse(it.at));
                let (one_, other_) = (place(one), place(other));
                one_.cmp(&other_)
                    .then_with(|| one.device.cmp(&other.device))
            });
            if let Some(after) = &call.args().after {
                let last = devices.iter().position(|it| it.device == *after);
                devices.drain(..last.map_or(0, |at| at + 1));
            }
            let more = devices.len() > MAX_LISTED;
            devices.truncate(MAX_LISTED);
            Ok(SessionListAnswer::Listed {
                devices,
                more,
                sessions: sessions.collect(),
            })
        }))
    }

    fn lock(
        &self,
        call: Admitted<SessionLock>,
    ) -> BoxFuture<'_, Result<SessionLockAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let proof = read_lock(&args(Some(&call.args().proof))).map_err(|_| malformed())?;
            locks(&core, tx, &call, athanor, &proof)?;
            Ok(SessionLockAnswer::Locked {})
        }))
    }

    fn unlock(
        &self,
        call: Admitted<SessionUnlock>,
    ) -> BoxFuture<'_, Result<SessionUnlockAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            let (athanor, now) = (call.enter(tx)?.athanor(), tx.now().0);
            let asked = Unlock::read(&args(call.args().proof.as_ref()));
            match asked.map_err(|_| malformed())? {
                Unlock::Begin => said(&challenged(&begins(&core, &call, athanor, now)?)),
                Unlock::Prove(proof) => {
                    let ticket = proves(&core, &call, &proof, now)?;
                    said(&object([("ticketed", ticket)]))
                }
            }
        }))
    }

    fn changes(
        &self,
        grant: Grant<SessionChanges>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<Projected<Others>>>, Refusal>> {
        let (core, person) = (self.core.clone(), grant.person());
        let look = move |tx: &ReadTx<'_>, _: &EitherRead<'_, '_>, _: &SessionChangesSubject| {
            // Which they are tells one picture from the next, and is said to nobody.
            let sessions = going_on(&core.rows(tx), person, tx.now().0)?;
            let ids: Vec<_> = sessions.iter().map(|row| row.id.to_string()).collect();
            Ok(Picture {
                items: vec![(ids.join(" "), Others {})],
                revision: 0,
            })
        };
        let telling = Telling::Whole(Box::new(|_| Ok(Others {})));
        Box::pin(async move {
            let store = &self.core.store;
            let core = self.core.clone();
            // They hear of what is theirs, and are woken by nobody else's.
            let theirs = store
                .read(move |tx| core.rows(tx).athanor_of(person))
                .await?;
            let theirs = theirs.ok_or(NO_SESSION)?.id;
            let heads = [SESSIONS.within(ScopeId::Athanor(theirs))];
            projects(store, grant, heads, after, telling, look).await
        })
    }
}
