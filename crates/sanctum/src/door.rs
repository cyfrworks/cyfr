// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The door: which accounts the home lets in, who administers it, and what
//! ends when someone is let in no more.
//!
//! An administrator keeps the door, the invitations and the home's
//! settings, and erases what someone who was removed left behind. None of
//! it opens anyone's athanor: whoever administers a home is handed no grant
//! and no seat by doing so.

use std::sync::Arc;

use arca::{Tx, WriteTx};
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::{AthanorId, Class, Operation, PersonId, Reason, Refusal};

use crate::events::{StandingChange, StandingChanged, standing_changed};
use crate::gate::NOWHERE;
use crate::ops::door::DoorAllowArgsState;
use crate::people::{self, Drawn, draw};
use crate::purge::{self, RETENTION_MS};
use crate::rows::{AthanorRow, AthanorState, CardState, Door, DoorRow, PersonRow};
use crate::tables::RowsMut;
use crate::{Admitted, Core, Repeat, deck, entropy, shared_threads, standings};

/// How long an invitation waits for whoever it is for.
pub(crate) const INVITATION_MS: u64 = 7 * 24 * 60 * 60 * 1_000;

const NOT_AN_ACCOUNT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("not_an_account"),
    "That is no account.",
);
/// An account the home has not met, and one that is not what the change is
/// for, said alike.
const NO_PERSON: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("person_not_found"),
    "There is nobody of that account here.",
);
const LAST_ADMINISTRATOR: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("last_administrator"),
    "This CYFR keeps one administrator at least. Make someone else one first.",
);
const ERASING: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("athanor_erasing"),
    "What they kept here is being erased. Let them in once that is done.",
);
const KEPT_CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("athanor_changed"),
    "What they kept here changed. Look at them again.",
);
const NOT_REMOVED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("athanor_not_archived"),
    "Remove them from this CYFR first.",
);
const KEPT: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("athanor_kept"),
    "What someone left here is kept for 30 days before it can be erased.",
);
const NO_INVITATION: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("invitation_not_found"),
    "There is no such invitation.",
);

/// The account `text` names, in its one spelling.
pub(crate) fn account(text: &str) -> Result<String, Refusal> {
    let identifier = Identifier::parse(text).ok_or(NOT_AN_ACCOUNT)?;
    Ok(identifier.to_string())
}

/// The caller of a call that administers the home, if they still do in
/// `tx`: their right is read again there, and so is that they administer.
/// Whoever does not is told what anyone is of what is not there.
pub(crate) fn administrator<'x, O: Operation>(
    core: &Core,
    tx: &impl Tx<'x>,
    call: &Admitted<O>,
) -> Result<PersonRow, Refusal> {
    drop(call.enter(tx)?);
    let row = core.rows(tx).person(call.person())?;
    row.filter(PersonRow::administers).ok_or(NOWHERE)
}

/// The same for a call that is made again under its key.
pub(crate) fn administrator_again<'x, O: Operation>(
    core: &Core,
    tx: &impl Tx<'x>,
    call: &Repeat<O>,
) -> Result<PersonRow, Refusal> {
    call.stands(tx)?;
    let row = core.rows(tx).person(call.person())?;
    row.filter(PersonRow::administers).ok_or(NOWHERE)
}

/// Writes the rule of the door for `account`, in the place of any other. One
/// that is so already stays as it was made.
fn rule(
    rows: &RowsMut<'_, '_>,
    account: &str,
    door: Door,
    by: PersonId,
    at: u64,
) -> Result<(), Refusal> {
    if rows.door(account)?.is_some_and(|row| row.door == door) {
        return Ok(());
    }
    let row = DoorRow {
        id: account.to_owned(),
        door,
        by,
        at,
    };
    Ok(rows.put_door(&row)?)
}

/// Owes the record of what became of `person`'s own place in the home, by
/// their athanor. Someone who has none keeps nothing here that stands on it.
pub(crate) fn place_changed(
    rows: &RowsMut<'_, '_>,
    person: &PersonRow,
    athanor: AthanorId,
    change: StandingChange,
) -> Result<(), Refusal> {
    let changed = StandingChanged {
        person: person.id,
        standing: None,
        change,
    };
    Ok(standing_changed(rows, athanor, changed, person.rev)?)
}

/// Lets `named` in: it comes in when it next signs in. Someone the home had
/// removed is let in again, and their athanor opens as it was. Nothing that
/// ended when they left comes back. Where whoever lets them in was `told` how
/// what they kept stood, it stands so still, or nothing is changed.
pub(crate) fn allow(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    by: PersonId,
    (named, told): (&str, Option<DoorAllowArgsState>),
) -> Result<(String, Option<PersonId>), Refusal> {
    let (rows, now, named) = (core.rows_mut(tx), tx.now().0, account(named)?);
    let known = rows.person_of(&named)?;
    if let Some(told) = told {
        let kept = known.as_ref().map(|row| rows.athanor_of(row.id));
        let stands = match kept.transpose()?.flatten().map(|it| it.state) {
            None => told == DoorAllowArgsState::Erased,
            Some(AthanorState::Archived) => told == DoorAllowArgsState::Archived,
            Some(AthanorState::Live) => false,
            Some(AthanorState::Purging) => return Err(ERASING),
        };
        if !stands {
            return Err(KEPT_CHANGED);
        }
    }
    if let Some(mut person) = known.clone().filter(|row| !row.admitted) {
        let mut athanor = rows.athanor_of(person.id)?;
        if let Some(athanor) = &mut athanor {
            match athanor.state {
                AthanorState::Purging => return Err(ERASING),
                AthanorState::Archived | AthanorState::Live => {
                    (athanor.state, athanor.archived_at) = (AthanorState::Live, None);
                    athanor.rev += 1;
                    rows.set_athanor(athanor)?;
                }
            }
        }
        person.admitted = true;
        person.rev += 1;
        rows.set_person(&person)?;
        if let Some(athanor) = athanor {
            place_changed(&rows, &person, athanor.id, StandingChange::Reenabled)?;
        }
    }
    rule(&rows, &named, Door::Allow, by, now)?;
    Ok((named, known.map(|row| row.id)))
}

/// Whether the home would be left with nobody to administer it once
/// `person` did not.
fn is_last(rows: &RowsMut<'_, '_>, person: &PersonRow) -> Result<bool, Refusal> {
    Ok(person.administers() && rows.administrators()? <= 1)
}

/// Lets `named` in no more. One commit ends everything they had here:
/// `depart` says what. An account the home has not met is kept out from now
/// on.
pub(crate) fn deny(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    by: PersonId,
    named: &str,
) -> Result<(String, Option<PersonId>), Refusal> {
    let (rows, now, named) = (core.rows_mut(tx), tx.now().0, account(named)?);
    let known = rows.person_of(&named)?;
    if let Some(person) = &known {
        if is_last(&rows, person)? {
            return Err(LAST_ADMINISTRATOR);
        }
        if person.admitted {
            depart(core, tx, person.id)?;
        }
    }
    rule(&rows, &named, Door::Deny, by, now)?;
    Ok((named, known.map(|row| row.id)))
}

/// Ends, in the caller's transaction, everything `person` had in the home: what
/// a closed account's ends (`people::end_all`), their seats, their open cards
/// and the credentials their tool servers and programs were given, and
/// suspends every standing of theirs. A pair they were of closes, and so does a
/// group left empty. Their athanor is archived and stays as it is, unread. What
/// they said in shared threads stays there.
pub(crate) fn depart(core: &Arc<Core>, tx: &WriteTx<'_>, id: PersonId) -> Result<(), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let Some(mut person) = rows.person(id)? else {
        return Ok(());
    };
    person.admitted = false;
    person.administrator = false;
    person.rev += 1;
    rows.set_person(&person)?;
    // No installation is theirs any more: one that is let in again comes
    // back by none of them.
    rows.drop_link_peers_of(id)?;
    people::end_all(core, tx, id)?;
    shared_threads::unseat_everywhere(core, tx, id)?;
    if let Some(mut athanor) = rows.athanor_of(id)? {
        for mut card in rows.cards_waiting(athanor.id)? {
            card.state = CardState::Withdrawn;
            deck::close(&rows, &mut card)?;
        }
        standings::suspend_all(core, tx, athanor.id, standings::PERSON_DENIED)?;
        rows.drop_answers_signed(athanor.id)?;
        if athanor.state == AthanorState::Live {
            athanor.state = AthanorState::Archived;
            athanor.archived_at = Some(now);
        }
        athanor.rev += 1;
        rows.set_athanor(&athanor)?;
        place_changed(&rows, &person, athanor.id, StandingChange::Suspended)?;
    }
    Ok(())
}

/// Makes the person of `named` an administrator, or one no more: the
/// invitations they gave that nobody has used are taken back with it. The
/// home keeps one at least.
pub(crate) fn administers(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    named: &str,
    administers: bool,
) -> Result<(String, PersonId), Refusal> {
    let (rows, named) = (core.rows_mut(tx), account(named)?);
    let person = rows.person_of(&named)?.filter(|row| row.admitted);
    let mut person = person.ok_or(NO_PERSON)?;
    if !administers && is_last(&rows, &person)? {
        return Err(LAST_ADMINISTRATOR);
    }
    if person.administrator != administers {
        person.administrator = administers;
        // What they were admitted to before stands on the row as it was.
        person.rev += 1;
        rows.set_person(&person)?;
        if !administers {
            rows.drop_invitations_of(person.id)?;
            core.rights.end_person(tx, person.id);
            // Whoever was joining by an invitation of theirs joins no more.
            core.link.changed(tx);
        }
    }
    Ok((named, person.id))
}

/// An invitation, and the code that is said once.
pub(crate) struct Invited {
    pub(crate) id: String,
    pub(crate) code: String,
    pub(crate) expires_at: u64,
}

/// Invites whoever `label` is: the code lets one account in, once, until
/// its time. The home keeps its hash.
pub(crate) fn invite(
    core: &Core,
    tx: &WriteTx<'_>,
    by: PersonId,
    label: &str,
) -> Result<Invited, Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let named = Digest::of(&entropy::bytes::<16>()?).to_string();
    let named = named.rsplit(':').next().unwrap_or_default();
    let id = format!("inv_{}", &named[..named.len().min(32)]);
    let Drawn { said: code, hash } = draw()?;
    let expires_at = now + INVITATION_MS;
    let door = Door::Invitation {
        token: hash,
        label: label.to_owned(),
        expires_at,
    };
    rows.put_door(&DoorRow {
        id: id.clone(),
        door,
        by,
        at: now,
    })?;
    Ok(Invited {
        id,
        code,
        expires_at,
    })
}

/// Takes back an invitation nobody has used. One that was used, one whose
/// time is up and one that never was are not there alike.
pub(crate) fn uninvite(core: &Core, tx: &WriteTx<'_>, id: &str) -> Result<(), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    let waits = |row: &DoorRow| matches!(&row.door, Door::Invitation { expires_at, .. } if now < *expires_at);
    let invited = rows.door(id)?.filter(waits).ok_or(NO_INVITATION)?;
    rows.drop_door(&invited.id)?;
    // Whoever was joining by it joins no more.
    core.link.changed(tx);
    Ok(())
}

/// From when on `athanor`, which its person left behind, can be erased.
pub(crate) fn erasable_at(athanor: &AthanorRow) -> Option<u64> {
    let left = (athanor.state == AthanorState::Archived).then_some(athanor.archived_at)?;
    left.map(|at| at.saturating_add(RETENTION_MS))
}

/// Begins erasing what the person of `named` left behind: they were
/// removed, and their athanor has been archived for as long as the home
/// keeps one. Every domain deletes what it keeps there, unread, and Sanctum
/// the athanor last.
pub(crate) fn erase(core: &Core, tx: &WriteTx<'_>, named: &str) -> Result<String, Refusal> {
    let (rows, named) = (core.rows_mut(tx), account(named)?);
    let person = rows.person_of(&named)?.ok_or(NO_PERSON)?;
    let athanor = rows.athanor_of(person.id)?.ok_or(NO_PERSON)?;
    let archived = !person.admitted && athanor.state == AthanorState::Archived;
    if !archived {
        return Err(NOT_REMOVED);
    }
    if erasable_at(&athanor).is_none_or(|from| tx.now().0 < from) {
        return Err(KEPT);
    }
    purge::begin(&rows, athanor)?;
    Ok(named)
}
