// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of standings, and what a test puts in the rows
//! of a home whose own Gate decides.
//!
//! `Allow` keeps its standings in memory: a change to one is so at once,
//! and stays so though the transaction that asked for it does not commit.

use super::*;
use crate::authority::StandingKind;
use crate::rows::{EntryRow, EntryState};
use crate::standings::{self as acting, Acting, Moved, Turn};

/// One standing of a test's gate.
pub(super) struct Stood {
    person: PersonId,
    kind: StandingKind,
    state: StandingState,
    /// Rises with every change to it.
    rev: u64,
}

impl Stood {
    pub(super) fn is_over(&self) -> bool {
        self.state != StandingState::Active
    }
}

impl Rights {
    /// Has `standing` act for `person` as one of `kind`: `Standings::hold`
    /// finds it live for as long as the home lets them in, and until a
    /// test ends it or its person suspends it.
    pub fn stand(&self, standing: StandingId, person: PersonId, kind: StandingKind) {
        let standings = &mut lock(&self.0).standings;
        let rev = standings.get(&standing).map_or(0, |held| held.rev) + 1;
        let stood = Stood {
            person,
            kind,
            state: StandingState::Active,
            rev,
        };
        standings.insert(standing, stood);
    }

    /// Has `token` be that of the chat `standing`, which a test has act:
    /// `Channels::token` finds its person by it.
    pub fn token(&self, standing: StandingId, token: &str) {
        let hash = Digest::of(token.as_bytes());
        lock(&self.0).tokens.push((hash, standing));
    }

    /// `standing` acts no more.
    pub fn end_standing(&self, standing: StandingId) {
        if let Some(held) = lock(&self.0).standings.get_mut(&standing) {
            held.state = StandingState::Revoked;
        }
    }
}

const NONE_OF_THEIRS: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("standing_not_found"),
    "There is no such thing here that acts for you.",
);

impl Acting for Allow {
    fn hold(&self, _rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, StandingKind), Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.standings.get(&id).filter(|held| {
            held.state == StandingState::Active && !taken.denied.contains(&held.person)
        });
        let held = held.ok_or(NOBODY.at(Stage::Whose))?;
        let found = Found {
            person: held.person,
            athanor: athanor_of(held.person),
            via: Some(id),
            through: None,
            let_in_at: None,
            standing: REV,
        };
        Ok((found, held.kind))
    }

    fn revision(&self, _rows: &Rows<'_, '_>, id: StandingId) -> Result<Option<Revision>, Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.standings.get(&id);
        Ok(Some(Revision(held.map_or(1, |held| held.rev))))
    }

    /// One that no test has said anything of acts, as it was made.
    fn acting(&self, _rows: &Rows<'_, '_>, id: StandingId) -> Result<Option<Revision>, Refusal> {
        let taken = lock(&self.rights.0);
        let Some(held) = taken.standings.get(&id) else {
            return Ok(Some(Revision(1)));
        };
        let acts = held.state == StandingState::Active && !taken.denied.contains(&held.person);
        Ok(acts.then_some(Revision(held.rev)))
    }

    fn mint(
        &self,
        _core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        kind: StandingKind,
    ) -> Result<StandingId, Refusal> {
        acting::made(kind)?;
        let person = self.people.all().find(|it| athanor_of(*it) == owner);
        let id = StandingId::mint(tx.now().0, crate::entropy::bytes()?);
        self.rights.stand(id, person.ok_or(NOBODY)?, kind);
        Ok(id)
    }

    fn turn(
        &self,
        core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        id: StandingId,
        turn: Turn,
    ) -> Result<(), Refusal> {
        let moved = {
            let mut taken = lock(&self.rights.0);
            let held = taken.standings.get_mut(&id);
            let held = held.filter(|held| athanor_of(held.person) == owner);
            let held = held.ok_or(NONE_OF_THEIRS)?;
            let Some(state) = acting::next(&held.state, turn, held.person)? else {
                return Ok(());
            };
            held.state = state;
            held.rev += 1;
            Moved {
                person: held.person,
                athanor: owner,
                standing: id,
                rev: held.rev,
            }
        };
        acting::told(core, tx, moved, turn)
    }

    /// A test's vault holds whatever signing credential a call names.
    fn sign_with(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        owner: AthanorId,
        standing: StandingId,
        _entry: EntryId,
    ) -> Result<(), Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.standings.get(&standing);
        let held = held.filter(|held| athanor_of(held.person) == owner);
        acting::takes_signed(held.ok_or(NONE_OF_THEIRS)?.kind)
    }

    fn token(
        &self,
        rows: &Rows<'_, '_>,
        token: &Digest,
    ) -> Result<(StandingId, PersonId), Refusal> {
        let known = lock(&self.rights.0).tokens.clone();
        let known = known.into_iter().find(|(hash, _)| hash == token);
        let (_, standing) = known.ok_or(NOBODY)?;
        let (found, kind) = self.hold(rows, standing)?;
        match kind {
            StandingKind::Channel => Ok((standing, found.person)),
            _ => Err(NOBODY),
        }
    }
}

impl Acting for Refuse {
    fn acting(&self, _rows: &Rows<'_, '_>, _id: StandingId) -> Result<Option<Revision>, Refusal> {
        Err(self.why.clone())
    }

    fn hold(
        &self,
        _rows: &Rows<'_, '_>,
        _id: StandingId,
    ) -> Result<(Found, StandingKind), Refusal> {
        Err(self.why.clone())
    }

    fn mint(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _owner: AthanorId,
        _kind: StandingKind,
    ) -> Result<StandingId, Refusal> {
        Err(self.why.clone())
    }

    fn turn(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _owner: AthanorId,
        _id: StandingId,
        _turn: Turn,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn sign_with(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _owner: AthanorId,
        _standing: StandingId,
        _entry: EntryId,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn token(
        &self,
        _rows: &Rows<'_, '_>,
        _token: &Digest,
    ) -> Result<(StandingId, PersonId), Refusal> {
        Err(self.why.clone())
    }
}

/// A standing as a home's own rows have it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StandingFacts {
    pub kind: StandingKind,
    /// `active`, `suspended` or `revoked`.
    pub state: &'static str,
    /// Why it is suspended.
    pub reason: Option<String>,
    pub signing: Option<EntryId>,
    /// How often what it may do changed.
    pub rev: u64,
}

/// What `sanctum`'s rows say of `standing`.
pub async fn standing(sanctum: &Sanctum, standing: StandingId) -> Option<StandingFacts> {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let row = core.rows(tx).standing(standing)?;
        Ok::<_, Refusal>(row.map(|row| StandingFacts {
            kind: row.kind,
            state: row.state.word(),
            reason: match row.state {
                StandingState::Suspended(reason) => Some(reason),
                StandingState::Active | StandingState::Revoked => None,
            },
            signing: row.signing,
            rev: row.rev,
        }))
    });
    read.await.expect("the standing's row is read")
}

/// Suspends every standing of `person`'s for `reason`, as whatever takes
/// their place in the home away does in its own transaction.
pub async fn suspend_all(sanctum: &Sanctum, person: PersonId, reason: &'static str) {
    let core = sanctum.core.clone();
    let suspended = sanctum.core.store.write(Lane::Control, move |tx| {
        let athanor = core.rows(tx).athanor_of(person)?.ok_or(NONE_OF_THEIRS)?;
        acting::suspend_all(&core, tx, athanor.id, reason)
    });
    suspended.await.expect("the standings' rows are written");
}

/// Puts a credential of `kind` in `person`'s vault, `live` or suspended,
/// that no teller sealed.
pub async fn stores(
    sanctum: &Sanctum,
    person: PersonId,
    entry: EntryId,
    kind: CredentialKind,
    live: bool,
) {
    let core = sanctum.core.clone();
    let stored = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let athanor = rows.athanor_of(person)?.ok_or(NONE_OF_THEIRS)?.id;
        let placement = Placement::declared("authorization: Bearer {}");
        let placement = Some(placement).filter(|placement| placement.takes(kind));
        let binding = attachable(&core, athanor, entry, kind, None, placement).binding;
        rows.add_entry(&EntryRow {
            id: entry,
            athanor,
            name: entry.to_string(),
            kind,
            provider: None,
            destination: binding.destination,
            placement: binding.placement,
            disclosable: false,
            preferred: false,
            state: if live {
                EntryState::Live
            } else {
                EntryState::Suspended
            },
            revision: 1,
            entered: 1,
            oauth: None,
            sign_in_url: None,
            scopes: Vec::new(),
            expires_at: None,
            grant: None,
        })?;
        Ok::<_, Refusal>(())
    });
    stored.await.expect("the credential's row is written");
}
