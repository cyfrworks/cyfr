// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program is given of its person: the environment they signed for.
//! The home is shown no credential of it. Sanctum gives leave for each, in
//! the transaction that writes down whom it is shown to, and the teller
//! seals them all for the one start of the service that opens them.
//!
//! The service has one environment for a version of a program, which every
//! session of it shares, and no process is given another once it runs. So a
//! version is of one revision of each credential, which its program's row
//! keeps (`Given`), and whatever its person took back opens no session.
//!
//! What the home renewed by itself is the same credential. While a session is
//! at work another shares what that one was given, for as long as its tokens
//! are good, and is refused once they have run out: it is never started with
//! one that cannot work. What its person entered or authorized anew is another
//! credential, and whatever is at work has to end before a session is opened
//! with it. A session that is at nothing gives way in either case: the program
//! goes to its next version, which is given what there is by then. A brain
//! that rests is at work while something of its own runs, or it has begun or
//! said something no turn has yet. An account whose token is about to run out
//! is renewed before anything is shown it.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use arca::{AthanorGrant, Lane, WallTime, WriteTx};
use prima::teller::SessionOwner;
use prima::{Class, EntryId, Reason, Refusal};
use sanctum::cards::Allowed;
use sanctum::{Vault, VaultEntry};
use serde::{Deserialize, Serialize};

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

const ANOTHER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_credential_changed"),
    "What the program uses of your vault was changed since it was started. End what runs of it, \
     or try again once that is done.",
);
const RUN_OUT: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_credential_run_out"),
    "What this program was started with has run out. End what runs of it, and open it again.",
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
    entry: EntryId,
    revision: u64,
    entered: u64,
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
    /// Its person entered or authorized something of it anew.
    Another,
}

impl Given {
    fn of(epoch: u64, held: &[VaultEntry]) -> Self {
        let credentials = held.iter().map(|it| Credential {
            entry: it.entry,
            revision: it.revision,
            entered: it.entered,
            expires_at: it.expires_at,
        });
        Self {
            epoch,
            credentials: credentials.collect(),
        }
    }

    /// It beside `held`, which is what the same environment holds at `now`.
    fn beside(&self, held: &[VaultEntry], now: WallTime) -> Beside {
        let each = self.credentials.iter().zip(held).map(|(given, held)| {
            if (given.entry, given.entered) != (held.entry, held.entered) {
                Beside::Another
            } else if Vault::runs_out(given.expires_at, now) {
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
                Beside::Another => Err(ANOTHER),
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
    /// is at something by itself: only what its person entered or authorized
    /// anew ends that.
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
            Beside::RunOut | Beside::Another => false,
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
                return Ok(Err(Over::CHANGED));
            };
            let Some(signed) = program.as_signed()? else {
                return Ok(Ok(Leave {
                    program,
                    leaves: Vec::new(),
                    is_due: false,
                }));
            };
            let (cards, now) = (opus.sanctum.cards(), tx.now());
            let held = cards.program_may(tx, &owner, &signed)?;
            let runs_out = |it: &VaultEntry| Vault::runs_out(it.expires_at, now);
            let is_due = !is_renewed && held.iter().any(runs_out);
            match program.given()? {
                Some(given) if given.beside(&held, now) == Beside::Another => {
                    return Ok(Err(Over::RENEWED));
                }
                // Where the service did not answer it may have what it was
                // given first, which runs out no later than this.
                Some(_) => {}
                None if is_due => {}
                None => {
                    let given = Given::of(program.epoch, &held);
                    let given = serde_json::to_string(&given).map_err(|_| BROKEN)?;
                    rows::is_shown(&rows, &program.server, &given)?;
                }
            }
            let leaves = cards.program_session(tx, &owner, &signed, &to)?;
            Ok::<_, Refusal>(Ok(Leave {
                program,
                leaves,
                is_due,
            }))
        });
        given.await?.map_err(|ended| {
            let why = if ended == Over::RENEWED {
                ANOTHER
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
