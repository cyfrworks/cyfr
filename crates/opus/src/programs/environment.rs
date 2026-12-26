// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program is given of its person: the environment they signed for.
//! The home is shown no credential of it. Sanctum gives leave for each, in
//! the transaction that writes down whom it is shown to, and the teller
//! seals them all for the one start of the service that opens them.

use std::sync::Arc;

use arca::Lane;
use prima::Refusal;
use prima::teller::SessionOwner;
use sanctum::cards::Allowed;

use super::held::{Live, Owner};
use super::rows::{self, CORRUPT, Program};
use super::sessions::over;
use super::{BROKEN, UNANSWERED, not_done};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::client::{Sealing, Undone};
use crate::locus::backends::message::{Environment, OwnerEpoch, Sync};
use crate::locus::backends::{Code, MAX_IDLE_MS, OwnerVersion};
use crate::places::{Place, SESSION_WAITS, Use};
use crate::runs::undecided;

/// How long the service runs a program that nobody says is still wanted.
pub(super) const LEASE_MS: u64 = 30_000;

/// Why a program is not run at a version.
enum Unsynced {
    /// The service that was greeted is there no more.
    Stale,
    /// The service refused it, or it may not be given what it was.
    Refused(Refusal, Over),
    /// Nobody can say. It may be asked again.
    Unsaid(Refusal),
}

impl From<Refusal> for Unsynced {
    fn from(why: Refusal) -> Self {
        if undecided(&why) {
            Self::Unsaid(why)
        } else {
            Self::Refused(why, Over::refused("definition"))
        }
    }
}

/// Its person changed the program since the session was opened.
fn changed() -> Unsynced {
    Unsynced::Refused(over(Some(&Over::CHANGED)), Over::CHANGED)
}

impl Opus {
    /// The program of `live` as the service at `boot` runs it, at the version
    /// the session is of. None where that start of it is over. One the
    /// service refuses ends the session.
    pub(super) async fn synced(
        &self,
        live: &Live,
        boot: &str,
    ) -> Result<Option<Arc<Owner>>, Refusal> {
        let of = SessionOwner {
            athanor: live.athanor,
            server: live.server.clone(),
            generation: self.sanctum.store().generation().get(),
            epoch: live.epoch,
            boot: boot.to_owned(),
        };
        let owner = self.held.owner(of);
        let synced = owner.synced.get_or_try_init(|| self.syncs(live, &owner));
        match synced.await {
            Ok(()) => Ok(Some(owner.clone())),
            Err(Unsynced::Stale) => {
                self.held.restarted(boot);
                Ok(None)
            }
            Err(Unsynced::Unsaid(why)) => Err(why),
            Err(Unsynced::Refused(why, over)) => {
                self.ends(live, over).await;
                Err(why)
            }
        }
    }

    async fn syncs(&self, live: &Live, owner: &Owner) -> Result<(), Unsynced> {
        let of = &owner.of;
        let place = self.place(live.person, Use::Ask, SESSION_WAITS).await?;
        let (program, leaves) = self.is_given(live, of).await?;
        let environment = self.sealed(of, &program, leaves, place).await?;
        let version = OwnerVersion::from(of);
        let owner = OwnerEpoch {
            owner: version.owner,
            epoch: of.epoch,
        };
        let sync = Sync {
            of: owner.clone(),
            // The machine's own bound is the one there is.
            athanor_memory_bytes: None,
            lease_ms: LEASE_MS,
            // The home ends what nobody uses, by how it is used.
            idle_ms: MAX_IDLE_MS,
            programs: vec![program.definition.wire(program.way)],
            environment,
        };
        let backends = self.locus.backends()?;
        let by = self.controller(&of.boot);
        let mut synced = backends.sync(&by, sync.clone()).await;
        // One whose lease ran out is run at that version again only once it
        // was let go of.
        if matches!(&synced, Err(Undone::Refused(why)) if why.code == Code::Lapsed) {
            let released = backends.release(&by, vec![owner]).await;
            synced = match released {
                Ok(_) => backends.sync(&by, sync).await,
                Err(undone) => Err(undone),
            };
        }
        match synced {
            Ok(_) => Ok(()),
            Err(Undone::Lost) => Err(Unsynced::Unsaid(UNANSWERED)),
            Err(Undone::Refused(refused)) => Err(match refused.code {
                Code::StaleBoot => Unsynced::Stale,
                Code::StaleControl => Unsynced::Unsaid(self.is_overtaken().await),
                Code::StaleEpoch => changed(),
                Code::Unavailable => Unsynced::Unsaid(UNANSWERED),
                code => Unsynced::Refused(not_done(code), Over::refused(code.name())),
            }),
        }
    }

    /// The program as its person has it now, and leave to show the version
    /// `to` each credential of its environment. Both are of the very
    /// definition the session is of: one that was changed since is another.
    async fn is_given(
        &self,
        live: &Live,
        to: &SessionOwner,
    ) -> Result<(Program, Vec<Allowed>), Unsynced> {
        let (enter, to) = (self.as_session(live), to.clone());
        let cards = self.sanctum.cards();
        let given = self.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = enter(tx)?;
            let program = rows::program_of(&tx.athanor(&owner), &to.server)?;
            let Some(program) = program.filter(|it| it.epoch == to.epoch) else {
                return Ok(None);
            };
            let leaves = match program.as_signed()? {
                Some(signed) => cards.program_session(tx, &owner, &signed, &to)?,
                None => Vec::new(),
            };
            Ok::<_, Refusal>(Some((program, leaves)))
        });
        given.await?.ok_or_else(changed)
    }

    /// The environment of `program`, sealed for the version `of` at the one
    /// start of the service it names.
    async fn sealed(
        &self,
        of: &SessionOwner,
        program: &Program,
        leaves: Vec<Allowed>,
        place: Place,
    ) -> Result<Environment, Refusal> {
        let backends = self.locus.backends()?;
        match backends.sealing(of.clone(), program.definition.sealed_as())? {
            Sealing::Sealed(environment) if leaves.is_empty() => Ok(environment),
            Sealing::Sealed(_) => Err(BROKEN),
            Sealing::Disclose(_) if leaves.is_empty() => Err(CORRUPT.into()),
            Sealing::Disclose(to) => {
                let disclosed = place.discloses(leaves, to).await?;
                Ok(Environment::disclosed(disclosed))
            }
        }
    }
}
