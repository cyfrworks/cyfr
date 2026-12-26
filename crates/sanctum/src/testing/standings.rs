// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of standings, and what a test puts in the rows
//! of a home whose own Gate decides.
//!
//! `Allow` keeps its standings in memory: a change to one is so at once,
//! and stays so though the transaction that asked for it does not commit.

use super::*;
use crate::authority::StandingKind;
use crate::rows::{ApiKeyRow, AthanorRow, EntryRow, EntryState, PersonRow, StandingRow};
use crate::standings::{self as acting, Acting, Ceiling, Turn};

/// One standing of a test's gate.
pub(super) struct Stood {
    person: PersonId,
    ceiling: Ceiling,
    state: StandingState,
}

impl Rights {
    /// Has `standing` act for `person` under `ceiling`: `Standings::hold`
    /// finds it live for as long as the home lets them in, and until a
    /// test ends it or its person suspends it.
    pub fn stand(&self, standing: StandingId, person: PersonId, ceiling: Ceiling) {
        let state = StandingState::Active;
        let stood = Stood {
            person,
            ceiling,
            state,
        };
        lock(&self.0).standings.insert(standing, stood);
    }

    /// Has `token` be that of the key `standing`, which a test has act:
    /// `Standings::key` finds its person by it.
    pub fn key(&self, standing: StandingId, token: &str) {
        let hash = Digest::of(token.as_bytes());
        lock(&self.0).keys.push((hash, standing));
    }

    /// `standing` acts no more.
    pub fn end_standing(&self, standing: StandingId) {
        lock(&self.0).standings.remove(&standing);
    }
}

const NONE_OF_THEIRS: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("standing_not_found"),
    "There is no such thing here that acts for you.",
);

impl Acting for Allow {
    fn hold(&self, _rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.standings.get(&id).filter(|held| {
            held.state == StandingState::Active && !taken.denied.contains(&held.person)
        });
        let held = held.ok_or(NOBODY.at(Stage::Whose))?;
        let found = Found {
            person: held.person,
            athanor: athanor_of(held.person),
            via: Some(id),
            standing: REV,
        };
        Ok((found, held.ceiling.clone()))
    }

    fn mint(
        &self,
        _core: &Core,
        tx: &WriteTx<'_>,
        owner: AthanorId,
        ceiling: Ceiling,
    ) -> Result<StandingId, Refusal> {
        let ceiling = acting::made(&ceiling)?;
        let person = self.people.all().find(|it| athanor_of(*it) == owner);
        let id = StandingId::mint(tx.now().0, crate::entropy::bytes()?);
        self.rights.stand(id, person.ok_or(NOBODY)?, ceiling);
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
        let person = {
            let mut taken = lock(&self.rights.0);
            let held = taken.standings.get_mut(&id);
            let held = held.filter(|held| athanor_of(held.person) == owner);
            let held = held.ok_or(NONE_OF_THEIRS)?;
            let Some(state) = acting::next(&held.state, turn, held.person)? else {
                return Ok(());
            };
            held.state = state;
            held.person
        };
        acting::told(core, tx, (person, id), turn);
        Ok(())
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
        acting::takes_signed(held.ok_or(NONE_OF_THEIRS)?.ceiling.kind)
    }

    fn key(&self, rows: &Rows<'_, '_>, token: &Digest) -> Result<(StandingId, PersonId), Refusal> {
        let known = lock(&self.rights.0).keys.clone();
        let known = known.into_iter().find(|(hash, _)| hash == token);
        let (_, standing) = known.ok_or(NOBODY)?;
        let (found, ceiling) = self.hold(rows, standing)?;
        match ceiling.kind {
            StandingKind::Key => Ok((standing, found.person)),
            _ => Err(NOBODY),
        }
    }
}

impl Acting for Refuse {
    fn hold(&self, _rows: &Rows<'_, '_>, _id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        Err(self.why.clone())
    }

    fn mint(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _owner: AthanorId,
        _ceiling: Ceiling,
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

    fn key(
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
    pub ceiling: Ceiling,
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
            ceiling: Ceiling {
                kind: row.kind,
                effects: row.effects,
            },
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

/// Somebody else the home lets in, with an athanor of their own and no
/// account behind them: they are there to be told apart from, and never
/// sign in.
pub async fn neighbour(sanctum: &Sanctum) -> PersonId {
    let (core, person) = (sanctum.core.clone(), PersonId::mint(1, [0xbb; 10]));
    let made = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        rows.add_person(&PersonRow {
            id: person,
            account: "neighbour".to_owned(),
            administrator: false,
            admitted: true,
            rev: 1,
            log: String::new(),
            read_at: tx.now().0,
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
    made.await.expect("the neighbour's rows are written");
    person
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
        let binding = attachable(&core, athanor, entry, kind, None).binding;
        rows.add_entry(&EntryRow {
            id: entry,
            athanor,
            name: entry.to_string(),
            kind,
            provider: None,
            destination: binding.destination,
            disclosable: false,
            preferred: false,
            state: if live {
                EntryState::Live
            } else {
                EntryState::Suspended
            },
            revision: 1,
            oauth: None,
            scopes: Vec::new(),
            expires_at: None,
            grant: None,
        })?;
        Ok::<_, Refusal>(())
    });
    stored.await.expect("the credential's row is written");
}

/// Gives `person` as many keys as `number` says, which no token opens. They
/// are made in their order, and have ended where they are not `live`.
pub async fn keys(sanctum: &Sanctum, person: PersonId, number: u64, live: bool) {
    let core = sanctum.core.clone();
    let made = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let athanor = rows.athanor_of(person)?.ok_or(NONE_OF_THEIRS)?.id;
        let now = tx.now().0;
        for nth in 0..number {
            let id = StandingId::mint(now, numbered(nth));
            rows.add_standing(&StandingRow {
                id,
                athanor,
                kind: StandingKind::Key,
                state: if live {
                    StandingState::Active
                } else {
                    StandingState::Revoked
                },
                effects: vec![prima::op::Effect::Read],
                signing: None,
                rev: 1,
                made_at: now,
            })?;
            rows.add_api_key(&ApiKeyRow {
                standing: id,
                athanor,
                token: Digest::of(id.to_string().as_bytes()),
                label: format!("Key {nth}"),
            })?;
        }
        Ok::<_, Refusal>(())
    });
    made.await.expect("the keys' rows are written");
}
