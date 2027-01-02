// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What acts for a person who is not there: a schedule, a webhook, a feed or
//! a chat. Others keep its id and never a right.

use std::sync::Arc;

use arca::{AthanorGrant, Tx, WriteTx};
use prima::digest::Digest;
use prima::op::Fresh;
use prima::secret::eq_ct;
use prima::teller::CredentialKind;
use prima::{
    AthanorId, Class, EntryId, OpDecl, PersonId, Reason, Refusal, Revision, Stage, StandingId, json,
};

use crate::Core;
use crate::authority::{self, CallerKind, Machine, StandingKind};
use crate::called::quoted;
use crate::cards::{Also, Arguments, Confirmed};
use crate::channels;
use crate::deck;
use crate::entropy;
use crate::events::{self, StandingChange, StandingChanged};
use crate::gate::{Basis, Found, NOBODY};
use crate::live::{Live, whose};
use crate::rows::{Carried, ChannelRow, EntryRow, EntryState, StandingRow, StandingState, Through};
use crate::tables::Rows;

/// Why a standing is suspended, by the words `contracts/authority.json`
/// gives the reasons: it waits for its chat to send its code,
pub(crate) const UNPAIRED: &str = "unpaired";
/// its person paused it,
pub(crate) const PAUSED: &str = "paused";
/// the home lets its person in no more,
pub(crate) const PERSON_DENIED: &str = "person_denied";
/// their athanor was archived,
pub(crate) const ATHANOR_ARCHIVED: &str = "athanor_archived";
/// or the home was restored, which suspends whatever acts by itself.
pub(crate) const RESTORE: &str = "restore";

const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("standing_not_found"),
    "Nothing of yours has that ID.",
);
const NOT_SO: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("standing_not_moved"),
    "This can't be done to it in its current state.",
);
const NOT_THEIRS_TO_GIVE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("standing_not_given_back"),
    "This can't be used again this way.",
);
const UNSIGNED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("standing_needs_confirmation"),
    "A restore suspended this. Open Security and press Use again.",
);
const MADE_BY_ITS_OWN: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("standing_made_by_its_own_operation"),
    "This can't be created this way.",
);
const NOT_ITS_PERSON: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("standing_not_its_person"),
    "Only the person it belongs to can do this.",
);
const TAKES_NOTHING_SIGNED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("standing_takes_nothing_signed"),
    "This doesn't take signed deliveries.",
);
pub(crate) const NO_SIGNING_SECRET: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("signing_credential_not_found"),
    "You have no such signing secret under Settings → Credentials.",
);

/// A standing that is live in this transaction.
#[must_use]
pub struct StandingLive<'x> {
    person: PersonId,
    kind: StandingKind,
    revision: Revision,
    grant: AthanorGrant<'x>,
}

impl<'x> StandingLive<'x> {
    pub fn person(&self) -> PersonId {
        self.person
    }

    /// What it is, and by that the most it does whatever its person may.
    pub fn kind(&self) -> StandingKind {
        self.kind
    }

    /// Which of its own revisions acts here (`Standings::acting`).
    pub fn revision(&self) -> Revision {
        self.revision
    }

    /// Their athanor.
    pub fn grant(&self) -> &AthanorGrant<'x> {
        &self.grant
    }
}

pub struct Standings {
    core: Arc<Core>,
}

impl Standings {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Makes a standing of `kind` of `owner`'s, which acts from this commit
    /// on. Whoever keeps a schedule, a webhook or a feed keeps the id it
    /// answers, and no right. A chat is made by the operations its person
    /// signs for, and not here.
    pub fn mint<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        kind: StandingKind,
    ) -> Result<StandingId, Refusal> {
        let core = &self.core;
        core.judge.mint(core, tx, owner.athanor(), kind)
    }

    /// Its person pauses it. Nothing acts by it until they give it back.
    /// One they paused already stays so.
    pub fn suspend<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        id: StandingId,
    ) -> Result<(), Refusal> {
        let core = &self.core;
        core.judge
            .turn(core, tx, owner.athanor(), id, Turn::Suspend(PAUSED))
    }

    /// Its person gives it back. One that a restore suspended is given back
    /// only with `signed`: the signature the call that asks for it used up
    /// in this transaction. One that was suspended with its person's place
    /// in the home is theirs to give back once the home lets them in again:
    /// nothing acts for them again by itself. One that waits for its chat
    /// acts once that sends its code, and is not given back here.
    pub fn reenable<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        id: StandingId,
        signed: Option<Confirmed<'x>>,
    ) -> Result<(), Refusal> {
        let core = &self.core;
        let by = match signed {
            Some(signed) => By::Signed(signed.person()),
            None => By::Person,
        };
        core.judge
            .turn(core, tx, owner.athanor(), id, Turn::GiveBack(by))
    }

    /// Ends it for good. One that has ended stays so.
    pub fn revoke<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        id: StandingId,
    ) -> Result<(), Refusal> {
        let core = &self.core;
        core.judge.turn(core, tx, owner.athanor(), id, Turn::Revoke)
    }

    /// Has the secret of `entry` be what signs whatever is sent to
    /// `standing`, in the place of any before: a webhook's deliveries, and
    /// what a chat's platform pushes (`Custody::verify`). It is a signing
    /// credential of the owner's own vault, and the standing is theirs.
    pub fn sign_with<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        standing: StandingId,
        entry: EntryId,
    ) -> Result<(), Refusal> {
        let core = &self.core;
        core.judge
            .sign_with(core, tx, owner.athanor(), standing, entry)
    }

    /// Joins the caller's transaction: live now, or refused. Whoever claims
    /// a schedule's fire, a delivery or a feed's item does so in the
    /// transaction this is asked in, and so starts nothing for a standing
    /// that has ended. The standing, its person and their athanor are all
    /// read here.
    pub fn hold<'x>(&self, tx: &WriteTx<'x>, id: StandingId) -> Result<StandingLive<'x>, Refusal> {
        let core = &self.core;
        let rows = core.rows(tx);
        let (found, kind) = core.judge.hold(&rows, id)?;
        let revision = core.judge.acting(&rows, id)?;
        let revision = revision.ok_or(NOBODY.at(Stage::Whose))?;
        let grant = AthanorGrant::mint(&core.cap, tx, found.athanor, found.standing);
        Ok(StandingLive {
            person: found.person,
            kind,
            revision,
            grant,
        })
    }

    /// The revision of the standing `id` while it acts in `tx`, and none once
    /// it does not. One that was suspended and given back since acts by a
    /// later one: whoever keeps what was made by it keeps this too, and what is
    /// of an earlier one is of a right that was gone in between. It is no
    /// right itself, and is told of a person who waits for their account as of
    /// anyone.
    pub fn acting<'x>(
        &self,
        tx: &impl Tx<'x>,
        id: StandingId,
    ) -> Result<Option<Revision>, Refusal> {
        let core = &self.core;
        core.judge.acting(&core.rows(tx), id)
    }

    /// The revision of the standing `id` in `tx`, whether or not it acts: it is
    /// another each time that one is suspended, given back or ended, and stays
    /// for as long as the standing does. None where there is no such standing.
    pub fn revision<'x>(
        &self,
        tx: &impl Tx<'x>,
        id: StandingId,
    ) -> Result<Option<Revision>, Refusal> {
        let core = &self.core;
        core.judge.revision(&core.rows(tx), id)
    }
}

/// The caller a standing of `kind` is. None for one that calls nothing by
/// name: what it starts is started by its owner.
pub(crate) fn caller_of(kind: StandingKind) -> Option<CallerKind> {
    let of = |caller: &CallerKind| authority::tables().standing(*caller) == Some(kind);
    CallerKind::ALL.into_iter().find(of)
}

/// Refuses a kind of standing that calls by name: an operation of its own
/// makes one.
pub(crate) fn made(kind: StandingKind) -> Result<(), Refusal> {
    match caller_of(kind) {
        Some(_) => Err(MADE_BY_ITS_OWN),
        None => Ok(()),
    }
}

/// What happens to a standing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Turn {
    /// It acts no more, for this reason, until it is given back.
    Suspend(&'static str),
    GiveBack(By),
    Revoke,
}

/// Who gives a standing back.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum By {
    /// Its person, by asking for it.
    Person,
    /// Whoever signed for it, which has to be its person.
    Signed(PersonId),
    /// The chat it waits for, by sending its code.
    Chat,
}

impl By {
    /// Whether a standing of `person`'s that is suspended for `reason` is
    /// this one's to give back.
    fn gives_back(self, person: PersonId, reason: &str) -> Result<(), Refusal> {
        let by = authority::tables().reenabled_by(reason);
        let signed_for = by.and_then(Fresh::of) == Some(Fresh::RestoreReenable);
        match self {
            Self::Signed(signer) if signer != person => Err(NOT_ITS_PERSON),
            Self::Signed(_) if signed_for => Ok(()),
            Self::Person if signed_for => Err(UNSIGNED),
            Self::Person | Self::Signed(_) if by == Some("person") => Ok(()),
            Self::Chat if by == Some("redeemed") => Ok(()),
            Self::Person | Self::Signed(_) | Self::Chat => Err(NOT_THEIRS_TO_GIVE),
        }
    }
}

/// Where `turn` takes a standing of `person`'s that is in `state`, as the
/// machine of `contracts/authority.json` moves it. None where what is asked
/// for is so already, which changes nothing.
pub(crate) fn next(
    state: &StandingState,
    turn: Turn,
    person: PersonId,
) -> Result<Option<StandingState>, Refusal> {
    let tables = authority::tables();
    let (on, there) = match turn {
        Turn::Suspend(reason) => {
            // A reason the tables do not have is one nobody could give the
            // standing back from.
            tables.reenabled_by(reason).ok_or(NOT_SO)?;
            let on = if reason == RESTORE {
                "restore"
            } else {
                "suspend"
            };
            (on, StandingState::Suspended(reason.to_owned()))
        }
        Turn::GiveBack(_) => ("reenable", StandingState::Active),
        Turn::Revoke => ("revoke", StandingState::Revoked),
    };
    match tables.moved(Machine::Standing, state.word(), on) {
        Some(to) if to == there.word() => {
            if let (Turn::GiveBack(by), StandingState::Suspended(reason)) = (turn, state) {
                by.gives_back(person, reason)?;
            }
            Ok(Some(there))
        }
        _ if *state == there => Ok(None),
        _ => Err(NOT_SO),
    }
}

/// Moves the standing of `row` as `turn` says, in the commit that asks for
/// it: whatever was admitted by it enters nothing afterwards, and what it
/// started or opened ends. So does what was allowed once in a chat that acts no more,
/// where nobody did it yet.
pub(crate) fn change(
    core: &Core,
    tx: &WriteTx<'_>,
    mut row: StandingRow,
    turn: Turn,
) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    let person = rows.athanor(row.athanor)?.ok_or(NOT_FOUND)?.person;
    let Some(state) = next(&row.state, turn, person)? else {
        return Ok(());
    };
    // A chat that never sent its code is paired with nobody, whatever it is
    // suspended for: only the code has it act.
    if matches!(turn, Turn::GiveBack(By::Person | By::Signed(_)))
        && row.kind == StandingKind::Channel
        && rows.channel(row.id)?.is_none_or(|it| !it.is_known())
    {
        return Err(NOT_THEIRS_TO_GIVE);
    }
    row.state = state;
    row.rev += 1;
    rows.set_standing(&row)?;
    if !matches!(turn, Turn::GiveBack(_)) {
        deck::lapse_at(&rows, row.athanor, Through::Chat(row.id))?;
    }
    let moved = Moved {
        person,
        athanor: row.athanor,
        standing: row.id,
        rev: row.rev,
    };
    told(core, tx, moved, turn)
}

/// A standing that was moved, whose it is, and its revision since.
pub(crate) struct Moved {
    pub(crate) person: PersonId,
    pub(crate) athanor: AthanorId,
    pub(crate) standing: StandingId,
    pub(crate) rev: u64,
}

/// Owes the record that `turn` moved a standing, and ends what it started
/// or opened, once `tx` commits.
pub(crate) fn told(core: &Core, tx: &WriteTx<'_>, moved: Moved, turn: Turn) -> Result<(), Refusal> {
    let changed = StandingChanged {
        person: moved.person,
        standing: Some(moved.standing),
        change: match turn {
            Turn::Suspend(_) => StandingChange::Suspended,
            Turn::GiveBack(_) => StandingChange::Reenabled,
            Turn::Revoke => StandingChange::Revoked,
        },
    };
    events::standing_changed(&core.rows_mut(tx), moved.athanor, changed, moved.rev)?;
    core.rights.end_standing(tx, moved.standing);
    Ok(())
}

/// Suspends every standing of `athanor`'s for `reason`, in the commit that
/// takes its person's place away or restores the home. What acts is
/// suspended, and what is suspended already keeps its own reason, but for a
/// restore's: that is given back by a signature alone, whatever it was
/// suspended for before. A code that a chat still waited to send pairs
/// nothing any more.
pub(crate) fn suspend_all(
    core: &Core,
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    reason: &'static str,
) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    let tables = authority::tables();
    tables.reenabled_by(reason).ok_or(NOT_SO)?;
    let person = rows.athanor(athanor)?.ok_or(NOT_FOUND)?.person;
    let turn = Turn::Suspend(reason);
    for row in rows.standings_of(athanor)? {
        if row.kind == StandingKind::Channel
            && let Some(mut channel) = rows.channel(row.id)?
            && let Carried::Bridge(bridged) = &mut channel.by
            && bridged.code.take().is_some()
        {
            rows.set_channel(&channel)?;
        }
        if matches!(next(&row.state, turn, person), Ok(Some(_))) {
            change(core, tx, row, turn)?;
        }
    }
    Ok(())
}

/// What is decided of what acts for a person who is not there.
pub(crate) trait Acting: Send + Sync {
    /// The standing `id`, if it acts as `rows` have it: whose it is, as
    /// found now, and what it is (`Standings::hold`).
    fn hold(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, StandingKind), Refusal>;

    /// Its revision, if it acts (`Standings::acting`).
    fn acting(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<Option<Revision>, Refusal>;

    /// Its revision, whether or not it acts (`Standings::revision`).
    fn revision(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<Option<Revision>, Refusal> {
        Ok(rows.standing(id)?.map(|row| Revision(row.rev)))
    }

    /// Makes a standing of `owner`'s (`Standings::mint`).
    fn mint(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        kind: StandingKind,
    ) -> Result<StandingId, Refusal>;

    /// Pauses, gives back or revokes a standing of `owner`'s.
    fn turn(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        id: StandingId,
        turn: Turn,
    ) -> Result<(), Refusal>;

    /// Binds a signing secret to a standing (`Standings::sign_with`).
    fn sign_with(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        standing: StandingId,
        entry: EntryId,
    ) -> Result<(), Refusal>;

    /// The standing and the person of the chat whose token hashes to `token`,
    /// if it acts (`Channels::token`).
    fn token(&self, rows: &Rows<'_, '_>, token: &Digest)
    -> Result<(StandingId, PersonId), Refusal>;
}

/// Whether what is sent to a standing of `kind` is signed: a webhook's
/// deliveries and a chat platform's pushes are, and nothing else is sent to
/// any.
pub(crate) const fn takes_signed(kind: StandingKind) -> Result<(), Refusal> {
    match kind {
        StandingKind::Webhook | StandingKind::Channel => Ok(()),
        StandingKind::Schedule | StandingKind::Feed => Err(TAKES_NOTHING_SIGNED),
    }
}

/// The standing `id` of `owner`'s. Anyone else's is not found, as one that
/// never was.
fn theirs(rows: &Rows<'_, '_>, owner: AthanorId, id: StandingId) -> Result<StandingRow, Refusal> {
    let row = rows.standing(id)?.filter(|row| row.athanor == owner);
    row.ok_or(NOT_FOUND)
}

/// What `owner` keeps to sign with, if `entry` is that.
fn signs_of(rows: &Rows<'_, '_>, owner: AthanorId, entry: EntryId) -> Result<EntryRow, Refusal> {
    let signs = channels::credential(rows, owner, entry, CredentialKind::Signing)?;
    signs.ok_or(NO_SIGNING_SECRET)
}

/// Fails for a call that makes a webhook to be signed with what signs
/// nothing: nobody is asked to sign for it. Any other operation is none of
/// this.
pub(crate) fn may_be_signed(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<(), Refusal> {
    let named = asked.get("signed_with").and_then(json::Value::as_text);
    let is_made = decl.fresh == Some(Fresh::CredentialIssuance);
    let Some(named) = named.filter(|_| is_made) else {
        return Ok(());
    };
    let named = EntryId::parse(named).map_err(|_| NO_SIGNING_SECRET);
    let signs = named.and_then(|entry| signs_of(rows, athanor, entry));
    signs.map(drop).map_err(|why| why.at(Stage::Fresh))
}

/// What the card of a change that gives a standing back calls it: by its kind
/// and by what its person calls it, and by its id too where they call another of
/// that kind the same. Beside it is each credential the thing does nothing
/// without, and that is not in use itself. Nothing for any other change.
pub(crate) fn given_back<'x>(
    core: &Core,
    tx: &impl Tx<'x>,
    basis: &Basis,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<(Option<Also>, Vec<Also>), Refusal> {
    const ITEM: &str = "item";
    let item = asked.get(ITEM).and_then(json::Value::as_text);
    let item = item.filter(|_| decl.fresh == Some(Fresh::RestoreReenable));
    let Some(id) = item.and_then(|item| StandingId::parse(item).ok()) else {
        return Ok(Default::default());
    };
    let (own, rows) = (core.enter(tx, basis)?, core.rows(tx));
    let owned = tx.read_athanor(&own);
    let named = |row: &StandingRow| match row.kind {
        StandingKind::Channel => Ok(rows.channel(row.id)?.and_then(|chat| chat.called())),
        StandingKind::Schedule | StandingKind::Webhook | StandingKind::Feed => {
            let called = core.definitions.called(&owned, row.id)?;
            Ok::<_, Refusal>(called.map(|called| quoted(&called)))
        }
    };
    let theirs = rows.standings_of(own.athanor())?;
    let Some(row) = theirs.iter().find(|row| row.id == id) else {
        return Ok(Default::default());
    };
    let chat = rows.channel(id)?;
    let bot = chat.as_ref().and_then(|chat| chat.bridged());
    let uses = bot.into_iter().flat_map(|it| [Some(it.bot), it.opener]);
    let mut needs = Vec::new();
    for entry in uses.chain([row.signing]).flatten() {
        let Some(entry) = rows.entry(entry)?.filter(|entry| !entry.live()) else {
            continue;
        };
        let stands = match entry.state {
            EntryState::Suspended => "suspended. Press Use again for it too",
            _ => "no longer in use",
        };
        let says = format!("{}, which is {stands}", quoted(&entry.name));
        needs.push(says);
    }
    let needs = needs.into_iter().zip(["needs", "needs_too", "needs_also"]);
    let needs = needs.map(|(says, name)| Also::says(name, "Needs", says));
    let needs = needs.collect();
    let Some(name) = named(row)? else {
        return Ok((None, needs));
    };
    let mut is_one = true;
    for other in &theirs {
        let is_there = other.kind == row.kind && other.state != StandingState::Revoked;
        if is_there && other.id != id && named(other)?.as_ref() == Some(&name) {
            is_one = false;
        }
    }
    let kind = match row.kind {
        StandingKind::Channel => "The chat",
        StandingKind::Schedule => "The schedule",
        StandingKind::Webhook => "The webhook",
        StandingKind::Feed => "The feed",
    };
    let says = format!("{kind} {name}");
    let says = if is_one {
        says
    } else {
        format!("{says} ({id})")
    };
    Ok((Some(Also::says(ITEM, "What", says)), needs))
}

impl Acting for Live {
    fn hold(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, StandingKind), Refusal> {
        const NOT_LIVE: Refusal = NOBODY.at(Stage::Whose);
        let row = rows.standing(id)?.ok_or(NOT_LIVE)?;
        let athanor = rows.athanor(row.athanor)?.ok_or(NOT_LIVE)?;
        let found = whose(rows, athanor.person, Some(id))?;
        crate::people::unpaused(rows, athanor.person, Some(id))?;
        Ok((found, row.kind))
    }

    fn acting(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<Option<Revision>, Refusal> {
        let Some(row) = rows.standing(id)? else {
            return Ok(None);
        };
        let Some(athanor) = rows.athanor(row.athanor)? else {
            return Ok(None);
        };
        match whose(rows, athanor.person, Some(id)) {
            Ok(_) => Ok(Some(Revision(row.rev))),
            Err(why) if why.class == Class::Unauthenticated => Ok(None),
            Err(why) => Err(why),
        }
    }

    fn mint(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        kind: StandingKind,
    ) -> Result<StandingId, Refusal> {
        made(kind)?;
        let now = tx.now().0;
        let row = StandingRow {
            id: StandingId::mint(now, entropy::bytes()?),
            athanor: owner,
            kind,
            state: StandingState::Active,
            signing: None,
            rev: 1,
            made_at: now,
        };
        core.rows_mut(tx).add_standing(&row)?;
        Ok(row.id)
    }

    fn turn(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        id: StandingId,
        turn: Turn,
    ) -> Result<(), Refusal> {
        let row = theirs(&core.rows(tx), owner, id)?;
        change(core, tx, row, turn)
    }

    fn sign_with(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        standing: StandingId,
        entry: EntryId,
    ) -> Result<(), Refusal> {
        let rows = core.rows_mut(tx);
        let mut row = theirs(&rows, owner, standing)?;
        takes_signed(row.kind)?;
        // Whoever holds a chat's token presents that, and signs nothing.
        let holds_token = |it: ChannelRow| matches!(it.by, Carried::Token { .. });
        if rows.channel(row.id)?.is_some_and(holds_token) {
            return Err(TAKES_NOTHING_SIGNED);
        }
        if row.state == StandingState::Revoked {
            return Err(NOT_SO);
        }
        row.signing = Some(signs_of(&rows, owner, entry)?.id);
        row.rev += 1;
        Ok(rows.set_standing(&row)?)
    }

    fn token(
        &self,
        rows: &Rows<'_, '_>,
        token: &Digest,
    ) -> Result<(StandingId, PersonId), Refusal> {
        let is_of = |row: &ChannelRow| match &row.by {
            Carried::Token { hash, .. } => eq_ct(hash.as_bytes(), token.as_bytes()),
            Carried::Bridge(_) => false,
        };
        let row = rows.channel_by(token)?.filter(is_of).ok_or(NOBODY)?;
        let (found, _) = self.hold(rows, row.standing)?;
        Ok((row.standing, found.person))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn person(n: u8) -> PersonId {
        PersonId::mint(1, [n; 10])
    }

    const REASONS: [&str; 5] = [UNPAIRED, PAUSED, PERSON_DENIED, ATHANOR_ARCHIVED, RESTORE];

    fn suspended(reason: &str) -> StandingState {
        StandingState::Suspended(reason.to_owned())
    }

    /// Every state a standing has, and everything that happens to one: it
    /// goes where the file's machine says, stays where it is when that is
    /// what was asked for, and is refused everything else.
    #[test]
    fn a_standing_moves_only_as_the_machine_says() {
        let tables = authority::tables();
        let mut states = vec![StandingState::Active, StandingState::Revoked];
        states.extend(REASONS.map(suspended));
        let words: std::collections::BTreeSet<_> = states.iter().map(StandingState::word).collect();
        let listed = tables.states(Machine::Standing).iter();
        assert_eq!(words, listed.map(String::as_str).collect());
        let mut turns = vec![Turn::Revoke];
        turns.extend(REASONS.map(Turn::Suspend));
        for state in &states {
            for turn in &turns {
                let (on, there) = match turn {
                    Turn::Suspend(RESTORE) => ("restore", suspended(RESTORE)),
                    Turn::Suspend(reason) => ("suspend", suspended(reason)),
                    _ => ("revoke", StandingState::Revoked),
                };
                let expected = match tables.moved(Machine::Standing, state.word(), on) {
                    Some(_) => Ok(Some(there)),
                    None if *state == there => Ok(None),
                    None => Err(NOT_SO),
                };
                assert_eq!(
                    next(state, *turn, person(1)),
                    expected,
                    "{state:?} {turn:?}"
                );
            }
        }
        // Nothing comes back from the end.
        for by in [By::Person, By::Signed(person(1)), By::Chat] {
            let back = next(&StandingState::Revoked, Turn::GiveBack(by), person(1));
            assert_eq!(back, Err(NOT_SO));
            let already = next(&StandingState::Active, Turn::GiveBack(by), person(1));
            assert_eq!(already, Ok(None));
        }
        // A reason the file does not have suspends nothing.
        let unknown = next(&StandingState::Active, Turn::Suspend("tired"), person(1));
        assert_eq!(unknown, Err(NOT_SO));
    }

    #[test]
    fn a_standing_is_given_back_by_whoever_its_reason_names() {
        let (me, other) = (person(1), person(2));
        let gives = |reason, by| next(&suspended(reason), Turn::GiveBack(by), me);
        let acts = || Ok(Some(StandingState::Active));
        for (reason, by, expected) in [
            (UNPAIRED, By::Person, Err(NOT_THEIRS_TO_GIVE)),
            (UNPAIRED, By::Signed(me), Err(NOT_THEIRS_TO_GIVE)),
            (UNPAIRED, By::Chat, acts()),
            (PAUSED, By::Person, acts()),
            (PAUSED, By::Signed(me), acts()),
            (PAUSED, By::Chat, Err(NOT_THEIRS_TO_GIVE)),
            (RESTORE, By::Person, Err(UNSIGNED)),
            (RESTORE, By::Signed(me), acts()),
            (RESTORE, By::Signed(other), Err(NOT_ITS_PERSON)),
            (RESTORE, By::Chat, Err(NOT_THEIRS_TO_GIVE)),
            (PERSON_DENIED, By::Person, acts()),
            (PERSON_DENIED, By::Signed(me), acts()),
            (PERSON_DENIED, By::Signed(other), Err(NOT_ITS_PERSON)),
            (PERSON_DENIED, By::Chat, Err(NOT_THEIRS_TO_GIVE)),
            (ATHANOR_ARCHIVED, By::Person, acts()),
            (ATHANOR_ARCHIVED, By::Signed(me), acts()),
            (ATHANOR_ARCHIVED, By::Signed(other), Err(NOT_ITS_PERSON)),
            (ATHANOR_ARCHIVED, By::Chat, Err(NOT_THEIRS_TO_GIVE)),
            ("anything", By::Person, Err(NOT_THEIRS_TO_GIVE)),
        ] {
            assert_eq!(gives(reason, by), expected, "{reason} {by:?}");
        }
    }

    /// A chat calls by name, and answers cards from a surface of its own.
    /// Nothing else that acts for a person does either.
    #[test]
    fn a_standing_calls_and_answers_as_its_kind_does() {
        use crate::authority::Surface;

        let kinds = StandingKind::ALL.map(|kind| {
            let caller = caller_of(kind);
            let surface = caller.and_then(|caller| authority::tables().surface(caller));
            (kind, caller, surface)
        });
        let expected = [
            (
                StandingKind::Channel,
                Some(CallerKind::Channel),
                Some(Surface::Channel),
            ),
            (StandingKind::Schedule, None, None),
            (StandingKind::Webhook, None, None),
            (StandingKind::Feed, None, None),
        ];
        assert_eq!(kinds, expected);
    }

    #[test]
    fn what_calls_by_name_is_made_by_an_operation_of_its_own() {
        for kind in StandingKind::ALL {
            let expected = match kind {
                StandingKind::Channel => Err(MADE_BY_ITS_OWN),
                StandingKind::Schedule | StandingKind::Webhook | StandingKind::Feed => Ok(()),
            };
            assert_eq!(made(kind), expected, "{kind:?}");
        }
    }
}
