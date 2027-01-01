// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program is given of its person: the environment they signed for.
//! The home is shown no credential of it. Sanctum gives leave for each, in
//! the transaction that writes down whom it is shown to, and the teller
//! seals them all to the one start of the service that opens them, by the key
//! which that greeted the home with and its Locus signed for. An environment
//! with no credential in it asks nobody, and is sent as it is.
//!
//! The service has one environment for a version of a program, which every
//! session of it shares, and no process is given another once it runs. So a
//! version is of one revision of each credential, which its program's row
//! keeps (`Given`). Whatever its person took back opens no session, and
//! neither does what they entered or authorized anew before they signed for
//! the program with that, which makes another version of it.
//!
//! What the home renewed by itself is the same credential. While a session is
//! at work another shares what that one was given, for as long as its tokens
//! are good, and is refused once they have run out: it is never started with
//! one that cannot work. A session that is at nothing gives way: the program
//! goes to its next version, which is given what there is by then. A brain
//! that rests is at work while something of its own runs, or it has begun or
//! said something no turn has yet. An account whose token is about to run out
//! is renewed before anything is shown it.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use arca::{AthanorGrant, Lane, WallTime, WriteTx};
use prima::teller::{Recipient, SessionOwner};
use prima::{Class, Reason, Refusal};
use sanctum::cards::Allowed;
use sanctum::{Vault, VaultEntry};
use serde::{Deserialize, Serialize};

use super::held::{Live, Owner};
use super::rows::{self, CORRUPT, Program};
use super::sessions::{over, settle};
use super::{BROKEN, NO_PROGRAM, UNANSWERED, not_done};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::LocusClient;
use crate::locus::backends::answer::{Greeting, ReadBy};
use crate::locus::backends::client::Undone;
use crate::locus::backends::message::{Environment, OwnerEpoch, Sync};
use crate::locus::backends::{Code, MAX_IDLE_MS, OwnerVersion};
use crate::places::{SESSION_WAITS, Use};
use crate::runs::undecided;

/// How long the service runs a program that nobody says is still wanted.
pub(super) const LEASE_MS: u64 = 15_000;

const RUN_OUT: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_credential_run_out"),
    "A sign-in this program was started with has expired. Close its open sessions and open it \
     again.",
);

/// What the service was given of a person's vault for the version `epoch` of
/// a program, as the program's row keeps it.
#[derive(Serialize, Deserialize)]
struct Given {
    epoch: u64,
    /// Those of its environment, in their order.
    credentials: Vec<Credential>,
}

/// One credential as it was then.
#[derive(Serialize, Deserialize)]
struct Credential {
    revision: u64,
    expires_at: Option<u64>,
}

/// How that stands beside what a version that began now would be given.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Beside {
    /// It is the same.
    Same,
    /// The home renewed an account of it since, and its own token is good yet.
    Renewed,
    /// A token of it has run out, or is about to.
    RunOut,
}

impl Given {
    fn of(epoch: u64, held: &[VaultEntry]) -> Self {
        let credentials = held.iter().map(|it| Credential {
            revision: it.revision,
            expires_at: it.expires_at,
        });
        Self {
            epoch,
            credentials: credentials.collect(),
        }
    }

    /// It beside `held`, which is what the same environment holds at `now`:
    /// the same credentials, as their person signed for them.
    fn beside(&self, held: &[VaultEntry], now: WallTime) -> Beside {
        let each = self.credentials.iter().zip(held).map(|(given, held)| {
            if Vault::runs_out(given.expires_at, now) {
                Beside::RunOut
            } else if given.revision != held.revision {
                Beside::Renewed
            } else {
                Beside::Same
            }
        });
        each.max().unwrap_or(Beside::Same)
    }
}

impl Program {
    /// What the service was given for the version there is now, if it was
    /// given anything for it yet.
    fn given(&self) -> Result<Option<Given>, Refusal> {
        let given = self.shown.as_deref().map(serde_json::from_str::<Given>);
        let given = given.transpose().map_err(|_| CORRUPT)?;
        Ok(given.filter(|given| given.epoch == self.epoch))
    }
}

/// Leave to show a version of a program its environment, in its order.
struct Leave {
    program: Program,
    leaves: Vec<Allowed>,
    /// Whether an account of it is to be renewed first.
    is_due: bool,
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
    /// How what the service was given for the version of `program` stands
    /// beside what `owner` lets it have now. Refused where they do not let it
    /// have that any more.
    fn beside<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        program: &Program,
    ) -> Result<Beside, Refusal> {
        let Some(signed) = program.as_signed()? else {
            return Ok(Beside::Same);
        };
        let held = self.sanctum.cards().program_may(tx, owner, &signed)?;
        let given = program.given()?;
        Ok(given.map_or(Beside::Same, |given| given.beside(&held, tx.now())))
    }

    /// The program one more session of it is opened of now. Where its version
    /// was given something else than its person has by now, whatever of that
    /// is at nothing gives way, and the program goes to the next. While
    /// something is at work the session shares what that was given, or is
    /// refused where it cannot.
    pub(super) fn lets_have<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        program: Program,
    ) -> Result<Program, Refusal> {
        let beside = self.beside(tx, owner, &program)?;
        if beside == Beside::Same {
            return Ok(program);
        }
        let rows = tx.athanor(owner);
        let open = rows::open_of_version(&rows, &program.server, program.epoch)?;
        // They are over from here on, before any of them begins something,
        // and so they are where this comes to nothing.
        if !self.held.ends_idle(&program.server, &open, &Over::RENEWED) {
            return match beside {
                Beside::Same | Beside::Renewed => Ok(program),
                Beside::RunOut => Err(RUN_OUT),
            };
        }
        for id in &open {
            settle(&self.held, tx, &rows, *id, &Over::RENEWED)?;
        }
        rows::program_of(&rows, &program.server)?.ok_or(NO_PROGRAM)
    }

    /// Whether the process of `live` goes on with what it was given, once it
    /// is at nothing. Refused where its person does not let it have that any
    /// more, and false where one that began now would be given something
    /// newer, or where what it was given has run out. `is_busy` is whether it
    /// is at something by itself: neither of those ends that.
    pub(super) fn may_still_have<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        program: &Program,
        live: &Live,
        is_busy: bool,
    ) -> Result<bool, Refusal> {
        let goes_on = match self.beside(tx, owner, program)? {
            Beside::Same => true,
            Beside::Renewed | Beside::RunOut if is_busy => true,
            Beside::RunOut => false,
            // While something else is at work one that began now would share
            // the same.
            Beside::Renewed => {
                let (rows, idle) = (tx.athanor(owner), self.held.idle(&program.server));
                let open = rows::open_of_version(&rows, &program.server, program.epoch)?;
                open.iter().any(|id| *id != live.id && !idle.contains(id))
            }
        };
        live.is_outdated.store(!goes_on, Ordering::Relaxed);
        Ok(goes_on)
    }

    /// The program of `live` as the service at `locus`, which said `greeting`, runs it, at
    /// the version the session is of. None where that start of it is over. One
    /// the service refuses ends the session.
    pub(super) async fn synced(
        &self,
        live: &Live,
        locus: &LocusClient,
        greeting: &Greeting,
    ) -> Result<Option<Arc<Owner>>, Refusal> {
        let of = SessionOwner {
            athanor: live.athanor,
            server: live.server.clone(),
            generation: self.sanctum.store().generation().get(),
            epoch: live.epoch,
            boot: greeting.boot.clone(),
        };
        let owner = self.held.owner(of);
        let by = &greeting.recipient;
        let synced = owner
            .synced
            .get_or_try_init(|| self.syncs(live, &owner, by));
        match synced.await {
            Ok(_) => Ok(Some(owner.clone())),
            Err(Unsynced::Stale) => {
                self.restarted(locus, &greeting.boot);
                Ok(None)
            }
            Err(Unsynced::Unsaid(why)) => Err(why),
            Err(Unsynced::Refused(why, over)) => {
                self.ends(live, over).await;
                Err(why)
            }
        }
    }

    /// Has the service run `owner`, whose environment is read by `read_by`, and
    /// answers which client it said that to.
    async fn syncs(
        &self,
        live: &Live,
        owner: &Owner,
        read_by: &ReadBy,
    ) -> Result<Arc<LocusClient>, Unsynced> {
        let of = &owner.of;
        let place = self.place(live.person, Use::Ask, SESSION_WAITS).await?;
        let mut leave = self.is_given(live, of, false).await?;
        if leave.is_due {
            for allowed in leave.leaves {
                let renewed = self.renewed(allowed).await;
                drop(renewed.map_err(|why| match Unsynced::from(why) {
                    Unsynced::Refused(why, _) => Unsynced::Refused(why, Over::refused("account")),
                    unsynced => unsynced,
                })?);
            }
            leave = self.is_given(live, of, true).await?;
        }
        let Leave {
            program, leaves, ..
        } = leave;
        let programs = program.definition.sealed_as();
        let environment = match Environment::of_texts(&programs) {
            Some(texts) if leaves.is_empty() => texts,
            Some(_) => return Err(BROKEN.into()),
            None if leaves.is_empty() => return Err(Refusal::from(CORRUPT).into()),
            None => {
                let to = Recipient::Session {
                    key: read_by.key.clone(),
                    service: read_by.service.clone(),
                    owner: of.clone(),
                    programs,
                };
                Environment::Sealed(place.discloses(leaves, to).await?)
            }
        };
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
        let locus = self.programs_of(of.athanor).await?;
        let backends = locus.backends()?;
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
            Ok(_) => Ok(Arc::clone(&locus)),
            Err(Undone::Lost) => Err(Unsynced::Unsaid(UNANSWERED)),
            Err(Undone::Refused(refused)) => Err(match refused.code {
                Code::StaleBoot => Unsynced::Stale,
                Code::StaleControl => Unsynced::Unsaid(self.is_overtaken().await),
                Code::StaleEpoch => changed(),
                Code::Unauthorized | Code::Unavailable => Unsynced::Unsaid(UNANSWERED),
                code => Unsynced::Refused(not_done(code), Over::refused(code.name())),
            }),
        }
    }

    /// The program as its person has it now, and leave to show the version
    /// `to` each credential of its environment. Both are of the very
    /// definition the session is of: one that was changed since is another.
    /// `is_renewed` is whether its accounts were renewed for this: what is
    /// given then is kept as given however soon it runs out.
    async fn is_given(
        &self,
        live: &Live,
        to: &SessionOwner,
        is_renewed: bool,
    ) -> Result<Leave, Unsynced> {
        let (opus, enter, to) = (self.clone(), self.as_session(live), to.clone());
        let given = self.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = enter(tx)?;
            let rows = tx.athanor(&owner);
            let program = rows::program_of(&rows, &to.server)?;
            let Some(program) = program.filter(|it| it.epoch == to.epoch) else {
                return Ok(None);
            };
            let Some(signed) = program.as_signed()? else {
                return Ok(Some(Leave {
                    program,
                    leaves: Vec::new(),
                    is_due: false,
                }));
            };
            let (cards, now) = (opus.sanctum.cards(), tx.now());
            let held = cards.program_may(tx, &owner, &signed)?;
            let runs_out = |it: &VaultEntry| Vault::runs_out(it.expires_at, now);
            let is_due = !is_renewed && held.iter().any(runs_out);
            // Where the service did not answer it may have what it was given
            // first, which runs out no later than this.
            if program.given()?.is_none() && !is_due {
                let given = Given::of(program.epoch, &held);
                let given = serde_json::to_string(&given).map_err(|_| BROKEN)?;
                rows::is_shown(&rows, &program.server, &given)?;
            }
            let leaves = cards.program_session(tx, &owner, &signed, &to)?;
            Ok::<_, Refusal>(Some(Leave {
                program,
                leaves,
                is_due,
            }))
        });
        given.await?.ok_or_else(changed)
    }
}
