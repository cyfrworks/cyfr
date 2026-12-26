// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What acts for a person who is not there: a schedule, a webhook, a feed, a
//! key or a channel. Others keep its id and never a right.

use std::sync::Arc;

use arca::{Access, AthanorGrant, WriteTx};
use prima::digest::Digest;
use prima::op::{Effect, Fresh};
use prima::secret::{Secret, eq_ct};
use prima::teller::CredentialKind;
use prima::{AthanorId, Class, EntryId, Ingress, PersonId, Reason, Refusal, Stage, StandingId};

use crate::Core;
use crate::authority::{self, CallerKind, Machine, StandingKind};
use crate::cards::Confirmed;
use crate::entropy;
use crate::events::{self, StandingChange, StandingChanged};
use crate::gate::{Caller, Found, NOBODY, StandingCaller};
use crate::live::{Live, whose};
use crate::people::known_by;
use crate::rates::{Client, Kind, Tried};
use crate::rows::{StandingRow, StandingState};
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
    "There is no such thing here that acts for you.",
);
const NOT_SO: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("standing_not_moved"),
    "This cannot be done to it as it stands.",
);
const NOT_THEIRS_TO_GIVE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("standing_not_given_back"),
    "This is not given back this way.",
);
const UNSIGNED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("standing_needs_confirmation"),
    "A restore suspended this. It acts again once you confirm it.",
);
const MADE_BY_ITS_OWN: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("standing_made_by_its_own_operation"),
    "This is not made this way.",
);
const NOT_ITS_PERSON: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("standing_not_its_person"),
    "Only its person can do this.",
);
const TAKES_NOTHING_SIGNED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("standing_takes_nothing_signed"),
    "Nothing signed is sent to this.",
);
const NO_SIGNING_SECRET: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("signing_credential_not_found"),
    "There is no such signing secret in your vault.",
);

/// The most a standing does, whatever its person may: its kind's own
/// ceiling, and of that what this one was made with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ceiling {
    pub kind: StandingKind,
    /// The effects it may have.
    pub effects: Vec<Effect>,
}

/// A standing that is live in this transaction.
#[must_use]
pub struct StandingLive<'x> {
    person: PersonId,
    ceiling: Ceiling,
    grant: AthanorGrant<'x>,
}

impl<'x> StandingLive<'x> {
    pub fn person(&self) -> PersonId {
        self.person
    }

    /// What it may do at most. What it does is that and what its person
    /// may, and never more than either.
    pub fn ceiling(&self) -> &Ceiling {
        &self.ceiling
    }

    /// Their athanor.
    pub fn grant(&self) -> &AthanorGrant<'x> {
        &self.grant
    }
}

pub struct Standings {
    core: Arc<Core>,
    client: Client,
}

impl Standings {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        let client = Client::default();
        Self { core, client }
    }

    /// The same for whoever reaches the home from `client`: the keys they
    /// present that are none are counted by it.
    pub fn at(self, client: Client) -> Self {
        Self { client, ..self }
    }

    /// Makes a standing of `owner`'s, under `ceiling`, which acts from this
    /// commit on. Whoever keeps a schedule, a webhook or a feed keeps the
    /// id it answers, and no right. It holds the ceiling's effects as far as
    /// its kind may have them. A key and a chat are made by the operations
    /// their person signs for, and not here.
    pub fn mint<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        ceiling: Ceiling,
    ) -> Result<StandingId, Refusal> {
        let core = &self.core;
        core.judge.mint(core, tx, own(owner)?, ceiling)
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
            .turn(core, tx, own(owner)?, id, Turn::Suspend(PAUSED))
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
            .turn(core, tx, own(owner)?, id, Turn::GiveBack(by))
    }

    /// Ends it for good. One that has ended stays so.
    pub fn revoke<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        id: StandingId,
    ) -> Result<(), Refusal> {
        let core = &self.core;
        core.judge.turn(core, tx, own(owner)?, id, Turn::Revoke)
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
        core.judge.sign_with(core, tx, own(owner)?, standing, entry)
    }

    /// Whoever calls with the API key `token`, presented at `ingress`: its
    /// person, by that key's standing, while it acts and the home lets them
    /// in. A text that is no key, a key nobody has, and one that is
    /// suspended or revoked are refused alike. Whoever presented too many of
    /// those is refused before the next is looked at, whichever it is.
    pub async fn key(&self, token: &Secret<String>, ingress: Ingress) -> Result<Caller, Refusal> {
        let given = known_by(token);
        let (core, tried) = (self.core.clone(), Tried::from(self.client, Kind::Key));
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            core.judge.may(&rows, &tried, tx.now())?;
            core.judge.key(&rows, &given).map_err(alike)
        });
        let (standing, person) = match found.await {
            Err(why) if why.class == Class::Unauthenticated => {
                self.core.count(vec![tried]).await?;
                return Err(why);
            }
            found => found?,
        };
        Ok(Caller::Standing(StandingCaller {
            standing,
            person,
            ingress: Some(ingress),
        }))
    }

    /// Joins the caller's transaction: live now, or refused. Whoever claims
    /// a schedule's fire, a delivery or a feed's item does so in the
    /// transaction this is asked in, and so starts nothing for a standing
    /// that has ended. The standing, its person and their athanor are all
    /// read here.
    pub fn hold<'x>(&self, tx: &WriteTx<'x>, id: StandingId) -> Result<StandingLive<'x>, Refusal> {
        let core = &self.core;
        let (found, ceiling) = core.judge.hold(&core.rows(tx), id)?;
        let grant = AthanorGrant::mint(&core.cap, tx, found.athanor, Access::Own, found.standing);
        Ok(StandingLive {
            person: found.person,
            ceiling,
            grant,
        })
    }
}

/// Everyone who is nobody by the key they present, said alike. Trouble of
/// the home's own says nothing of the key.
fn alike(why: Refusal) -> Refusal {
    if why.class == Class::Unauthenticated {
        NOBODY
    } else {
        why
    }
}

/// The athanor of `owner`, whose own person acts there. Whoever visits it by
/// a share makes and ends nothing that acts for its owner.
fn own(owner: &AthanorGrant<'_>) -> Result<AthanorId, Refusal> {
    match owner.access() {
        Access::Own => Ok(owner.athanor()),
        Access::Share => Err(NOT_ITS_PERSON),
    }
}

/// The caller a standing of `kind` is. None for one that calls nothing by
/// name: what it starts is started by its owner.
pub(crate) fn caller_of(kind: StandingKind) -> Option<CallerKind> {
    let of = |caller: &CallerKind| authority::tables().standing(*caller) == Some(kind);
    CallerKind::ALL.into_iter().find(of)
}

/// `ceiling` with the effects its kind may have at most, each named once.
fn narrowed(ceiling: &Ceiling) -> Ceiling {
    let mut effects = authority::tables().effects(ceiling.kind);
    effects.retain(|effect| ceiling.effects.contains(effect));
    Ceiling {
        kind: ceiling.kind,
        effects,
    }
}

/// The most the standing of `row` does.
pub(crate) fn ceiling_of(row: &StandingRow) -> Ceiling {
    narrowed(&Ceiling {
        kind: row.kind,
        effects: row.effects.clone(),
    })
}

/// What a standing made under `ceiling` holds. One that calls by name has an
/// operation of its own that makes it.
pub(crate) fn made(ceiling: &Ceiling) -> Result<Ceiling, Refusal> {
    match caller_of(ceiling.kind) {
        Some(_) => Err(MADE_BY_ITS_OWN),
        None => Ok(narrowed(ceiling)),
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
/// started or opened ends.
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
        && rows.channel(row.id)?.is_none_or(|it| it.chat.is_none())
    {
        return Err(NOT_THEIRS_TO_GIVE);
    }
    row.state = state;
    row.rev += 1;
    rows.set_standing(&row)?;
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
            && let Some(mut channel) = rows.channel(row.id)?.filter(|it| it.code.is_some())
        {
            channel.code = None;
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
    /// found now, and the most it does (`Standings::hold`).
    fn hold(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, Ceiling), Refusal>;

    /// Makes a standing of `owner`'s (`Standings::mint`).
    fn mint(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        ceiling: Ceiling,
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

    /// The standing and the person of the API key whose token hashes to
    /// `token`, if it acts (`Standings::key`).
    fn key(&self, rows: &Rows<'_, '_>, token: &Digest) -> Result<(StandingId, PersonId), Refusal>;
}

/// Whether what is sent to a standing of `kind` is signed: a webhook's
/// deliveries and a chat platform's pushes are, and nothing else is sent to
/// any.
pub(crate) const fn takes_signed(kind: StandingKind) -> Result<(), Refusal> {
    match kind {
        StandingKind::Webhook | StandingKind::Channel => Ok(()),
        StandingKind::Key | StandingKind::Schedule | StandingKind::Feed => {
            Err(TAKES_NOTHING_SIGNED)
        }
    }
}

/// The standing `id` of `owner`'s. Anyone else's is not found, as one that
/// never was.
fn theirs(rows: &Rows<'_, '_>, owner: AthanorId, id: StandingId) -> Result<StandingRow, Refusal> {
    let row = rows.standing(id)?.filter(|row| row.athanor == owner);
    row.ok_or(NOT_FOUND)
}

impl Acting for Live {
    fn hold(&self, rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        const NOT_LIVE: Refusal = NOBODY.at(Stage::Whose);
        let row = rows.standing(id)?.ok_or(NOT_LIVE)?;
        let athanor = rows.athanor(row.athanor)?.ok_or(NOT_LIVE)?;
        let found = whose(rows, athanor.person, Some(id))?;
        crate::people::unpaused(rows, athanor.person, Some(id))?;
        Ok((found, ceiling_of(&row)))
    }

    fn mint(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        ceiling: Ceiling,
    ) -> Result<StandingId, Refusal> {
        let Ceiling { kind, effects } = made(&ceiling)?;
        let now = tx.now().0;
        let row = StandingRow {
            id: StandingId::mint(now, entropy::bytes()?),
            athanor: owner,
            kind,
            state: StandingState::Active,
            effects,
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
        if row.state == StandingState::Revoked {
            return Err(NOT_SO);
        }
        let signs = rows.entry(entry)?.filter(|entry| {
            entry.athanor == owner && entry.live() && entry.kind == CredentialKind::Signing
        });
        row.signing = Some(signs.ok_or(NO_SIGNING_SECRET)?.id);
        row.rev += 1;
        Ok(rows.set_standing(&row)?)
    }

    fn key(&self, rows: &Rows<'_, '_>, token: &Digest) -> Result<(StandingId, PersonId), Refusal> {
        let row = rows
            .api_key_by(token)?
            .filter(|row| eq_ct(row.token.as_bytes(), token.as_bytes()));
        let (found, ceiling) = self.hold(rows, row.ok_or(NOBODY)?.standing)?;
        match (ceiling.kind, found.via) {
            (StandingKind::Key, Some(standing)) => Ok((standing, found.person)),
            _ => Err(NOBODY),
        }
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

    /// A key and a chat call by name, and answer cards each from a surface of
    /// its own. Nothing else that acts for a person does either.
    #[test]
    fn a_standing_calls_and_answers_as_its_kind_does() {
        use crate::authority::Surface;

        let kinds = StandingKind::ALL.map(|kind| {
            let caller = caller_of(kind);
            let surface = caller.and_then(|caller| authority::tables().surface(caller));
            (kind, caller, surface)
        });
        let expected = [
            (StandingKind::Key, Some(CallerKind::Key), Some(Surface::Key)),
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
    fn a_standing_is_made_with_no_more_than_its_kind_may() {
        for kind in StandingKind::ALL {
            let ceiling = Ceiling {
                kind,
                effects: authority::EFFECTS.to_vec(),
            };
            let expected = match kind {
                StandingKind::Key | StandingKind::Channel => Err(MADE_BY_ITS_OWN),
                StandingKind::Schedule | StandingKind::Webhook | StandingKind::Feed => {
                    Ok(Ceiling {
                        kind,
                        effects: authority::tables().effects(kind),
                    })
                }
            };
            assert_eq!(made(&ceiling), expected);
        }
        // What was asked for twice is held once, and nothing else with it.
        let twice = Ceiling {
            kind: StandingKind::Key,
            effects: vec![Effect::Write, Effect::Read, Effect::Write],
        };
        assert_eq!(narrowed(&twice).effects, [Effect::Read, Effect::Write]);
    }
}
