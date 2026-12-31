// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program is asked once, with no turn: which models it has, how it
//! stands, to update itself, and to forget a session of its own. Each is a
//! process of its own beside whatever else runs of it.

use std::sync::Arc;
use std::time::Duration;

use arca::Lane;
use prima::{Class, Generation, Reason, Refusal};
use sanctum::Admitted;
use tokio::time::{Instant, sleep_until};

use super::{
    BROKEN, BrainAnswer, BrainModels, BrainNo, BrainProgram, BrainStatus, BrainUpdated, UNFIT,
    words,
};
use crate::core::session::Over;
use crate::core::tools;
use crate::locus::backends::client::Undone;
use crate::locus::brain::command::{Command, Forget, Query};
use crate::locus::brain::event::Event;
use crate::locus::brain::session::{Exchange, Told};
use crate::locus::brain::value::Id;
use crate::ops::program::{ProgramInstallDoneDid, ProgramInstallNotDoneWhy, Way};
use crate::ops::{ProgramInstall, ProgramInstallAnswer};
use crate::programs::held::Holds;
use crate::programs::output::Line;
use crate::programs::rows::{self, Session as Row};
use crate::programs::sessions::{Does, Enter, Wants, over};
use crate::programs::{NOT_KNOWN, ProgramUser, Programs};

/// How long a program may take to start and to answer, beyond what its
/// driver gives it.
const BEYOND_MS: u64 = 60_000;

/// The most a person is told of a version, and of what a program said.
const MAX_VERSION_CHARS: usize = 128;
const MAX_SAID_CHARS: usize = 1_024;

const SILENT: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("brain_silent"),
    "The program did not answer in time.",
);

/// What a person is told of a version that a program named.
fn shown(version: Option<String>) -> Option<String> {
    let version = version.map(|it| tools::line(&it, MAX_VERSION_CHARS));
    version.filter(|it| !it.is_empty())
}

/// The answer of an event, or the program's own refusal.
fn answer<T>(
    event: Event,
    read: impl FnOnce(Event) -> Option<T>,
) -> Result<BrainAnswer<T>, Refusal> {
    match event {
        Event::Refused(refused) => Ok(BrainAnswer::Refused((&refused).into())),
        event => read(event).map(BrainAnswer::Answered).ok_or(BROKEN),
    }
}

impl Programs<'_> {
    /// The models and the access choices the program `name` of the person
    /// `by` has.
    pub async fn models(
        &self,
        by: &ProgramUser,
        name: &str,
    ) -> Result<BrainAnswer<BrainModels>, Refusal> {
        let event = self
            .asks(by, name, |id| Command::Models(Query { id, keys: None }))
            .await?;
        answer(event, |event| match event {
            Event::Models(listing) => Some(listing.into()),
            _ => None,
        })
    }

    /// How the program `name` stands: whether it is there, its version, and
    /// whether it is signed in.
    pub async fn status(
        &self,
        by: &ProgramUser,
        name: &str,
    ) -> Result<BrainAnswer<BrainStatus>, Refusal> {
        let event = self
            .asks(by, name, |id| Command::Status(Query { id, keys: None }))
            .await?;
        answer(event, |event| match event {
            Event::Status(status) => Some(status.into()),
            _ => None,
        })
    }

    /// Installs the program `op` names, or brings it up to date, as `updates`
    /// does.
    pub async fn install(
        &self,
        op: Admitted<ProgramInstall>,
    ) -> Result<ProgramInstallAnswer, Refusal> {
        let op = Arc::new(op);
        let (program, seen) = (op.args().program.clone(), op.args().seen);
        let by = ProgramUser::of_call(&op);
        let updated = self.updates(&by, &program, seen).await?;
        let refused = match updated {
            BrainAnswer::Answered(did) => {
                let (did, version) = match did {
                    BrainUpdated::Installed { now } => (ProgramInstallDoneDid::Installed, now),
                    BrainUpdated::Changed { now, .. } => (ProgramInstallDoneDid::Updated, now),
                    BrainUpdated::Unchanged { version } => {
                        (ProgramInstallDoneDid::Unchanged, version)
                    }
                    BrainUpdated::Unknown => (ProgramInstallDoneDid::Unknown, None),
                };
                return Ok(ProgramInstallAnswer::Done {
                    program,
                    did,
                    version: shown(version),
                });
            }
            BrainAnswer::Refused(refused) => refused,
        };
        // One that failed may have left another program there than it found.
        let version = match &refused.how {
            BrainNo::NotDone { program, .. } => match program {
                Some(BrainProgram::Outdated(now) | BrainProgram::Available(now)) => now.clone(),
                Some(BrainProgram::Missing | BrainProgram::Blocked | BrainProgram::Unknown)
                | None => None,
            },
            BrainNo::Unsupported | BrainNo::Uncertain | BrainNo::Skipped => None,
        };
        let why = match refused.how {
            BrainNo::Uncertain => return Err(NOT_KNOWN),
            BrainNo::Unsupported => ProgramInstallNotDoneWhy::Unsupported,
            BrainNo::NotDone {
                signed_out: true, ..
            } => ProgramInstallNotDoneWhy::SignedOut,
            BrainNo::NotDone { .. } | BrainNo::Skipped => ProgramInstallNotDoneWhy::Failed,
        };
        Ok(ProgramInstallAnswer::NotDone {
            program,
            why,
            says: tools::line(&refused.says, MAX_SAID_CHARS),
            version: shown(version),
        })
    }

    /// Runs the program's own updater, or its vendor's installer where it is
    /// missing, for the program as it was at the revision `seen`: in the folder
    /// it keeps, and with nothing else of its person's. Those of it that rest are ended, so that the next turn has
    /// what is there now. One of class `uncertain` may have been done.
    pub async fn updates(
        &self,
        by: &ProgramUser,
        name: &str,
        seen: u64,
    ) -> Result<BrainAnswer<BrainUpdated>, Refusal> {
        let program = self.opus.thinks(name, &by.enter).await?;
        program.is_kept_as(seen)?;
        let (server, does) = (program.server, Does::Install(seen));
        let event = self.does(by, name, (does, Command::Update)).await;
        self.opus.held.rests.clears(self.opus, &server, None).await;
        let updated = answer(event?, |event| match event {
            Event::Updated { did, .. } => Some(BrainUpdated::from(did)),
            _ => None,
        })?;
        if let BrainAnswer::Answered(did) = &updated
            && matches!(
                did,
                BrainUpdated::Installed { .. } | BrainUpdated::Changed { .. }
            )
        {
            self.is_repaired(by, server).await?;
        }
        Ok(updated)
    }

    /// Has the program remove `session`, one of its own, by its own
    /// documented way. A brain that rests on it is ended first. One of class
    /// `uncertain` may have been done.
    pub async fn forgets(
        &self,
        by: &ProgramUser,
        name: &str,
        session: &str,
    ) -> Result<BrainAnswer<()>, Refusal> {
        let server = self.opus.thinks(name, &by.enter).await?.server;
        let rests = &self.opus.held.rests;
        rests.clears(self.opus, &server, Some(session)).await;
        let session = words::id(session).ok_or(UNFIT)?;
        let forget = |id| Command::Forget(Forget { id, session });
        let event = self.asks(by, name, forget).await?;
        answer(event, |event| {
            matches!(event, Event::Forgot(_)).then_some(())
        })
    }

    /// The program `server` is another one now: how the last one ended is not
    /// held against it.
    async fn is_repaired(&self, by: &ProgramUser, server: String) -> Result<(), Refusal> {
        let enter = by.enter.clone();
        let store = self.opus.sanctum.store();
        let repaired = store.write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&enter(tx)?);
            // One that is gone meanwhile has none.
            let Some(program) = rows::program_of(&rows, &server)? else {
                return Ok(());
            };
            let forgiven = program.faults.forgiven();
            Ok(rows::has_faults(&rows, &server, forgiven)?)
        });
        repaired.await
    }

    /// Asks the program `name` one thing in a process of its own, and
    /// answers what it said to it.
    async fn asks(
        &self,
        by: &ProgramUser,
        name: &str,
        command: impl FnOnce(Id) -> Command,
    ) -> Result<Event, Refusal> {
        self.does(by, name, (Does::Work, command)).await
    }

    /// The same, in a process that is there for what `does` says.
    async fn does(
        &self,
        by: &ProgramUser,
        name: &str,
        (does, command): (Does, impl FnOnce(Id) -> Command),
    ) -> Result<Event, Refusal> {
        let mut command = command(words::id("c").ok_or(BROKEN)?);
        let changes = matches!(command, Command::Update(_) | Command::Forget(_));
        let within = command.answered_within_ms().unwrap_or(0) + BEYOND_MS;
        let until = Instant::now() + Duration::from_millis(within);
        let server = self.opus.thinks(name, &by.enter).await?.server;
        let wants = Wants {
            program: name.to_owned(),
            way: Way::Brain,
            key: None,
            argv: Vec::new(),
            size: None,
            call_key: None,
            person: by.person,
            standing: by.standing,
            does,
        };
        let live = self.opus.opens(wants, by.enter.clone()).await?;
        // What it asks its provider then goes on beside this.
        if let Command::Models(query) | Command::Status(query) = &mut command {
            query.keys = words::providers(&live.asks);
        }
        let mut exchange = Exchange::of(command).map_err(|_| UNFIT)?;
        // What changes the program may have been done once it was told of it,
        // whatever is heard of that.
        let mut changing = None;
        let (ended, why) = loop {
            let line = tokio::select! {
                biased;
                line = live.line(self.opus) => line,
                () = sleep_until(until) => break (Over::SILENT, SILENT),
            };
            let line = match line {
                Line::Said(line) => line,
                Line::Over(ended) => {
                    let ended = ended.while_asked();
                    let why = over(Some(&ended));
                    break (ended, why);
                }
            };
            match exchange.read(&line) {
                Ok(Some(Told::Write(line))) => {
                    changing = changes.then(|| self.opus.held.changes(&server));
                    if let Err(why) = self.tells(&live, line, &by.enter).await {
                        break (Over::CLOSED, why);
                    }
                }
                Ok(Some(Told::Answer(event))) => {
                    self.opus.ends(&live, Over::CLOSED).await;
                    return Ok(event);
                }
                Ok(None) => {}
                Err(end) => {
                    let ended = Over::driver(end.word());
                    let why = over(Some(&ended));
                    break (ended, why);
                }
            }
        };
        self.opus.ends(&live, ended).await;
        Err(if changing.is_some() { NOT_KNOWN } else { why })
    }

    async fn tells(&self, live: &Holds, line: String, enter: &Enter) -> Result<(), Refusal> {
        let is_brain = |_: &_, session: &Row| session.way == Way::Brain;
        let (id, by) = (live.id, Some(Generation::FIRST));
        let opus = self.opus;
        opus.admits(id, by, enter.clone(), is_brain).await?;
        let reached = opus.gives_to(live).await?;
        match reached.send(vec![line], false).await {
            // It may have ended by what it read, and have answered first.
            Ok(_) => Ok(()),
            Err(Undone::Lost) => Err(NOT_KNOWN),
            Err(undone) => Err(opus.meets(live, undone).await),
        }
    }
}
