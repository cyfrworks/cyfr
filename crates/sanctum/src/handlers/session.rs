// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sessions: where a person is signed in, signing out here and elsewhere, and
//! what a device unlocks and locks.

use arca::{EitherRead, Lane, ReadTx};
use prima::confirm::Detail;
use prima::device::unlock::{Unlock, challenged, read_lock};
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::json::{self, Document, Value, object};
use prima::link::is_private_host;
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::words::time;
use prima::{Class, OpDecl, Operation, PersonId, Reason, Refusal, ScopeId, Seq, SessionId, Stage};

use crate::called::quoted;
use crate::cards::{Also, Arguments, Called, Says};
use crate::deck;
use crate::devices::{begins, locks, proves};
use crate::gate::malformed;
use crate::ops::session::{Device, DeviceState as State, Others, Session, SessionChangesSubject};
use crate::ops::{
    SessionChanges, SessionEnd, SessionEndAnswer, SessionHandlers, SessionList, SessionListAnswer,
    SessionLock, SessionLockAnswer, SessionRevoke, SessionRevokeAnswer, SessionRevokeOthers,
    SessionRevokeOthersAnswer, SessionUnlock, SessionUnlockAnswer, SessionWhose,
    SessionWhoseAnswer,
};
use crate::people::{SESSIONS, Sessions, end_session, end_sessions_where};
use crate::projection::{Picture, Telling, projects};
use crate::rows::{DeviceState, Kept, SessionRow, Through};
use crate::tables::Rows;
use crate::{Admitted, Event, Grant, Repeat, Sanctum, Source};

/// The most sessions, and the most devices, one page says.
pub(super) const MAX_LISTED: usize = 64;

const NO_SESSION: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("no_session"),
    "You aren't signed in with a browser here.",
);
const NOT_THIS_ONE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("not_this_session"),
    "That isn't where you are signed in now. To sign out somewhere else, open Security.",
);
const NOT_THERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("session_not_found"),
    "You aren't signed in there.",
);
const NOWHERE_ELSE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("no_other_session"),
    "You aren't signed in anywhere else.",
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

/// The devices of `person`, with when each was last here: `now`, if it `is_here`.
fn listed(
    rows: &Rows<'_, '_>,
    person: PersonId,
    is_here: impl Fn(&Digest) -> bool,
    now: u64,
) -> Result<Vec<Device>, Refusal> {
    let devices = rows.devices_of(person)?.into_iter().map(|row| Device {
        at: row.at,
        calls_itself: row.calls_itself,
        device: row.kid.to_string(),
        here_at: if is_here(&row.kid) { now } else { row.here_at },
        name: row.name,
        state: match row.state {
            DeviceState::Admitted => State::Admitted,
            DeviceState::Suspended => State::Suspended,
            DeviceState::Removed => State::Removed,
        },
    });
    Ok(devices.collect())
}

/// The sessions of `person` that go on, as `held` knows of each, the newest
/// first.
fn going_on(
    rows: &Rows<'_, '_>,
    person: PersonId,
    held: &Sessions,
) -> Result<Vec<SessionRow>, Refusal> {
    let mut sessions = rows.sessions_of(person)?;
    sessions.retain(|row| held.goes_on(row));
    sessions.sort_by_key(|row| std::cmp::Reverse((row.opened_at, row.id)));
    Ok(sessions)
}

/// Where a call is made: the session it is made in, where there is one, and
/// those that go on.
pub(crate) type At<'a> = (Option<SessionId>, &'a Sessions);

/// Where `person` is signed in but for `here`, the newest first.
pub(crate) fn elsewhere(
    rows: &Rows<'_, '_>,
    person: PersonId,
    (here, held): At<'_>,
) -> Result<Vec<SessionRow>, Refusal> {
    let mut sessions = going_on(rows, person, held)?;
    sessions.retain(|row| Some(row.id) != here);
    Ok(sessions)
}

/// The one of `elsewhere` that is `named`. The session it is asked from, one
/// that is over and anybody else's are no such place.
fn there(
    rows: &Rows<'_, '_>,
    person: PersonId,
    at: At<'_>,
    named: SessionId,
) -> Result<SessionRow, Refusal> {
    let mut others = elsewhere(rows, person, at)?.into_iter();
    others.find(|row| row.id == named).ok_or(NOT_THERE)
}

/// Where `session` is, as its person knows it: with the device that opened it,
/// by the name they let that in by, or in a browser, and at which address. The
/// name the home has by its link says nothing to anybody.
fn placed(rows: &Rows<'_, '_>, session: &SessionRow) -> Kept<String> {
    let device = session.device.map(|kid| rows.device(&kid)).transpose()?;
    let by = match device.flatten() {
        Some(device) => quoted(&device.name),
        None => "A browser".to_owned(),
    };
    let at = Home::parse(&session.address);
    Ok(if at.is_some_and(|home| is_private_host(home.host())) {
        format!("{by} by the private link")
    } else {
        format!("{by} at {}", session.address)
    })
}

/// What a card calls the place that a call of `decl` signs out.
pub(crate) fn place(
    rows: &Rows<'_, '_>,
    person: PersonId,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Kept<Called> {
    let mut called = Called::new();
    if decl.name == SessionRevoke::NAME
        && let Some(named) = named_by(asked)
        && let Some(row) = rows.session(named)?.filter(|row| row.person == person)
    {
        called.insert("session", Says::Name(placed(rows, &row)?));
    }
    Ok(called)
}

fn named_by(asked: Arguments<'_>) -> Option<SessionId> {
    let named = asked.get("session").and_then(Value::as_text)?;
    SessionId::parse(named).ok()
}

/// What a confirmation shows of what a call of `decl`, asked `at` a session,
/// ends: since when its person is signed in there, or each place, as far as a
/// card has room for them. Nothing for any other operation, and nobody
/// is asked to sign where there is nothing to end.
pub(crate) fn ended(
    rows: &Rows<'_, '_>,
    person: PersonId,
    at: At<'_>,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Vec<Also>, Refusal> {
    const MOST: usize = 10;
    let fresh = |why: Refusal| why.at(Stage::Fresh);
    if decl.name == SessionRevoke::NAME {
        let named = named_by(asked).ok_or(fresh(NOT_THERE))?;
        let row = there(rows, person, at, named).map_err(fresh)?;
        return Ok(vec![Also::says("since", "Signed in", time(row.opened_at))]);
    }
    if decl.name != SessionRevokeOthers::NAME {
        return Ok(Vec::new());
    }
    let others = elsewhere(rows, person, at).map_err(fresh)?;
    if others.is_empty() {
        return Err(fresh(NOWHERE_ELSE));
    }
    let each = others.iter().take(MOST).map(|row| {
        let since = time(row.opened_at);
        Ok(format!("{}, since {since}", placed(rows, row)?))
    });
    let mut places: Vec<_> = each.collect::<Kept<_>>()?;
    if let more @ 1.. = others.len().saturating_sub(MOST) {
        places.push(format!("and {more} more"));
    }
    Ok(vec![Also {
        name: "places",
        label: "Where",
        value: Detail::List(places),
    }])
}

impl SessionHandlers for Sanctum {
    fn end(&self, call: Admitted<SessionEnd>) -> BoxFuture<'_, Result<SessionEndAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.enter(tx)?);
            // A device is in none: it locks what it unlocked.
            let own = call.session().ok_or(NO_SESSION)?.id();
            if call.args().session != own {
                return Err(NOT_THIS_ONE);
            }
            let row = core.rows(tx).session(own)?.ok_or(NO_SESSION)?;
            end_session(&core, tx, row)?;
            Ok(SessionEndAnswer::Ended {})
        }))
    }

    fn revoke(
        &self,
        call: Admitted<SessionRevoke>,
    ) -> BoxFuture<'_, Result<SessionRevokeAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.consume_confirmation(tx)?);
            let at = (call.session().map(|it| it.id()), &*core.sessions);
            let session = call.args().session;
            let row = there(&core.rows(tx), call.person(), at, session)?;
            let there = row.through();
            end_session(&core, tx, row)?;
            // What was allowed once there and nobody did yet is asked about again. Whoever
            // signs out there themselves leaves it as it is.
            let (rows, athanor) = (core.rows_mut(tx), call.found().athanor);
            deck::lapse_at(&rows, athanor, there)?;
            Ok(SessionRevokeAnswer::Revoked { session })
        }))
    }

    fn revoke_repeat(
        &self,
        call: Repeat<SessionRevoke>,
    ) -> BoxFuture<'_, Result<SessionRevokeAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            call.read(tx)?;
            let session = call.args().session;
            let at = (None, &*core.sessions);
            match there(&core.rows(tx), call.person(), at, session) {
                Err(why) if why == NOT_THERE => Ok(SessionRevokeAnswer::Revoked { session }),
                Ok(_) => Err(Repeat::<SessionRevoke>::unanswerable()),
                Err(why) => Err(why),
            }
        }))
    }

    fn revoke_others(
        &self,
        call: Admitted<SessionRevokeOthers>,
    ) -> BoxFuture<'_, Result<SessionRevokeOthersAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.consume_confirmation(tx)?);
            // Also one whose time has come, so that no clock opens it again.
            let here = call.session().map(|it| it.id());
            end_sessions_where(&core, tx, call.person(), |row| Some(row.id) != here)?;
            let (rows, found) = (core.rows_mut(tx), call.found());
            // Nobody is signed out of a chat by it.
            deck::lapse_where(&rows, found.athanor, |card| {
                let at = card.allowed_once_at();
                let at = at.filter(|at| !matches!(at, Through::Chat(_)));
                Ok(at.is_some() && at != found.through)
            })?;
            Ok(SessionRevokeOthersAnswer::RevokedOthers {})
        }))
    }

    fn revoke_others_repeat(
        &self,
        call: Repeat<SessionRevokeOthers>,
    ) -> BoxFuture<'_, Result<SessionRevokeOthersAnswer, Refusal>> {
        Box::pin(self.core.store.read(move |tx| {
            // Whoever signed in since is of no call that was made before.
            call.read(tx)?;
            Ok(SessionRevokeOthersAnswer::RevokedOthers {})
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
            let mut sessions = going_on(&rows, call.person(), &core.sessions)?;
            // The one that asks is said however many there are after it.
            if let Some(at) = sessions.iter().position(|row| Some(row.id) == here)
                && at >= MAX_LISTED
            {
                sessions.swap(at, MAX_LISTED - 1);
            }
            sessions.truncate(MAX_LISTED);
            let sessions = sessions.into_iter().map(|row| Session {
                address: row.address,
                at_latest: row.at_latest,
                device: row.device.map(|kid| kid.to_string()),
                expires_at: row.expires_at,
                here: Some(row.id) == here,
                opened_at: row.opened_at,
                session: row.id,
            });
            let is_here = |kid: &Digest| core.connections.has(kid);
            let mut devices = listed(&rows, call.person(), is_here, now)?;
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
        // A home whose storage is depleted does it too, as it lets in whoever signs in.
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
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
            let sessions = going_on(&core.rows(tx), person, &core.sessions)?;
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
