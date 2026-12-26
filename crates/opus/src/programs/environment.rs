// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program is given of its person: the environment they signed for.
//! The home is shown no credential of it. Sanctum gives leave for each, in
//! the transaction that writes down whom it is shown to, and the teller
//! seals them all for the one start of the service that opens them.
//!
//! The service has one environment for a version of a program, which every
//! session of it shares, and no process is given another once it runs. So a
//! version is of one revision of each credential, and each session that opens
//! is given leave anew, whatever runs already. What its person took back, or
//! entered anew without confirming the program with it, no session is opened
//! with. An account whose tokens are renewed is allowed as before, and its
//! older token is given to nobody new: the program goes to its next version
//! as soon as nothing of the last one is at work. Whatever is open goes on
//! with what it was given.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use arca::{AthanorGrant, Lane, WriteTx};
use prima::teller::SessionOwner;
use prima::{Class, Reason, Refusal};
use sanctum::cards::Allowed;

use super::held::{Live, Owner};
use super::rows::{self, CORRUPT, Program};
use super::sessions::{over, settle};
use super::{BROKEN, NO_PROGRAM, UNANSWERED, not_done};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::client::{Sealing, Undone};
use crate::locus::backends::message::{Environment, OwnerEpoch, Sync};
use crate::locus::backends::{Code, MAX_IDLE_MS, OwnerVersion};
use crate::places::{Place, SESSION_WAITS, Use};
use crate::runs::undecided;

/// How long the service runs a program that nobody says is still wanted.
pub(super) const LEASE_MS: u64 = 30_000;

const RENEWED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_credential_renewed"),
    "What the program uses of your vault was renewed since it was started. End what runs of it, \
     or try again once that is done.",
);

/// What a program may be shown now.
struct Leave {
    leaves: Vec<Allowed>,
    /// The revision of each credential it is for, as a version of a program
    /// keeps what it was shown.
    shown: String,
}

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
    /// Leave to show the version `to` of `program` what its environment holds
    /// of `owner`'s vault, or none where it holds nothing of it.
    fn leave<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        program: &Program,
        to: &SessionOwner,
    ) -> Result<Option<Leave>, Refusal> {
        let Some(signed) = program.as_signed()? else {
            return Ok(None);
        };
        let cards = self.sanctum.cards();
        let leaves = cards.program_session(tx, owner, &signed, to)?;
        let mut shown = Vec::with_capacity(signed.environment.len());
        for of in &signed.environment {
            let entry = self.sanctum.vault().entry(tx, owner, of.entry)?;
            shown.push((of.entry, entry.map(|entry| entry.revision)));
        }
        let shown = serde_json::to_string(&shown).map_err(|_| BROKEN)?;
        Ok(Some(Leave { leaves, shown }))
    }

    /// The program one more session of it is opened of now, at the version
    /// that has what its person lets it have. Where that is another than its
    /// version was shown, it goes to the next, and what only rests ends for
    /// it. While something is at work it is refused.
    pub(super) fn lets_have<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        program: Program,
        boot: &str,
    ) -> Result<Program, Refusal> {
        let version = |program: &Program| SessionOwner {
            athanor: owner.athanor(),
            server: program.server.clone(),
            generation: self.sanctum.store().generation().get(),
            epoch: program.epoch,
            boot: boot.to_owned(),
        };
        let Some(Leave { shown, .. }) = self.leave(tx, owner, &program, &version(&program))? else {
            return Ok(program);
        };
        if program.shown.as_ref() == Some(&shown) {
            return Ok(program);
        }
        let rows = tx.athanor(owner);
        let open = rows::open_of_version(&rows, &program.server, program.epoch)?;
        let resting = self.held.rests.of(&program.server);
        if !open.iter().all(|id| resting.contains(id)) {
            return Err(RENEWED);
        }
        for id in &open {
            settle(&self.held, tx, &rows, *id, &Over::RENEWED)?;
        }
        let next = rows::program_of(&rows, &program.server)?.ok_or(NO_PROGRAM)?;
        if next.epoch != program.epoch {
            self.leave(tx, owner, &next, &version(&next))?;
        }
        rows::is_shown(&rows, &next.server, &shown)?;
        Ok(Program {
            shown: Some(shown),
            ..next
        })
    }

    /// Whether what the process of `live` was shown is what its person lets it
    /// have now. Refused where they do not let it have that any more, and
    /// false where their vault has something newer.
    pub(super) fn may_still_have<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        program: &Program,
        live: &Live,
    ) -> Result<bool, Refusal> {
        // One that was asked for nowhere yet was shown nothing.
        let Some(asked) = live.asked() else {
            return Ok(true);
        };
        let leave = self.leave(tx, owner, program, &asked.owner.of)?;
        let is_same = leave.is_none_or(|it| program.shown.as_ref() == Some(&it.shown));
        live.is_outdated.store(!is_same, Ordering::Relaxed);
        Ok(is_same)
    }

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
        let (opus, enter, to) = (self.clone(), self.as_session(live), to.clone());
        let given = self.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = enter(tx)?;
            let program = rows::program_of(&tx.athanor(&owner), &to.server)?;
            let Some(program) = program.filter(|it| it.epoch == to.epoch) else {
                return Ok(Err(Over::CHANGED));
            };
            let leaves = match opus.leave(tx, &owner, &program, &to)? {
                Some(leave) if program.shown.as_ref() != Some(&leave.shown) => {
                    return Ok(Err(Over::RENEWED));
                }
                Some(leave) => leave.leaves,
                None => Vec::new(),
            };
            Ok::<_, Refusal>(Ok((program, leaves)))
        });
        given.await?.map_err(|ended| {
            let why = if ended == Over::RENEWED {
                RENEWED
            } else {
                over(Some(&ended))
            };
            Unsynced::Refused(why, ended)
        })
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
