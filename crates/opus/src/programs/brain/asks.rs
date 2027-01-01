// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program is asked once, with no turn: which models it has, how it
//! stands, to update itself, and to forget a session of its own. Each is a
//! process of its own beside whatever else runs of it.
//!
//! The first two change nothing, so anybody may ask them at any time. What holds
//! them back is that one process answers all who ask a program the same at once
//! (`Asking`), and that it is one of the few sessions a program may have open.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use arca::Lane;
use prima::{Class, Generation, Reason, Refusal};
use sanctum::Admitted;
use tokio::sync::{OnceCell, oneshot};
use tokio::time::{Instant, sleep_until};

use super::{
    BROKEN, BrainAccount, BrainAnswer, BrainModels, BrainNo, BrainProgram, BrainRefused,
    BrainStatus, BrainUpdated, UNFIT, gone, words,
};
use crate::core::credential::nameless;
use crate::core::session::Over;
use crate::core::tools;
use crate::locus::backends::client::Undone;
use crate::locus::brain::command::{Command, Forget, Query};
use crate::locus::brain::event::{Event, Updated};
use crate::locus::brain::session::{Exchange, Told};
use crate::locus::brain::value::Id;
use crate::ops::program::{
    Account, AccountIs, Model, ProgramInstallDoneDid, ProgramInstallNotDoneWhy,
    ProgramStatusStatusIs, Unanswered, Way,
};
use crate::ops::{
    ProgramInstall, ProgramInstallAnswer, ProgramModels, ProgramModelsAnswer, ProgramStatus,
    ProgramStatusAnswer,
};
use crate::programs::held::{Holds, lock};
use crate::programs::output::Line;
use crate::programs::rows::{self, Program, Session as Row};
use crate::programs::sessions::{BEING_INSTALLED, Does, Enter, Wants};
use crate::programs::{NOT_KNOWN, ProgramUser, Programs};

/// How long a program may take to start and to answer, beyond what its
/// driver gives it.
const BEYOND_MS: u64 = 60_000;

/// The most a person is told of a version, and of what a program said.
const MAX_VERSION_CHARS: usize = 128;
const MAX_SAID_CHARS: usize = 1_024;
/// The most models that a person is told of, and the longest id and name that
/// one of their crew is set to.
const MAX_MODELS: usize = 512;
const MAX_MODEL_CHARS: usize = 120;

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

/// The program's own refusal as its person is told it: a line of it, in which
/// nobody is named by an address of theirs.
fn unanswered(program: String, refused: &BrainRefused) -> Unanswered {
    let says = tools::line(&nameless(&refused.says), MAX_SAID_CHARS);
    Unanswered { program, says }
}

/// A model that one of somebody's crew can be set to by what it is called here. An
/// id that could not be shown as it is, or that would be another once it was, is
/// the program's own affair.
fn model(id: String, name: &str) -> Option<Model> {
    let is_shown = tools::line(&id, MAX_MODEL_CHARS) == id && nameless(&id) == id;
    let name = tools::line(&nameless(name), MAX_MODEL_CHARS);
    (is_shown && !id.is_empty()).then(|| Model {
        name: if name.is_empty() { id.clone() } else { name },
        model: id,
    })
}

/// What a program is asked that changes nothing of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Question {
    Models,
    Status,
}

/// One that is being asked: of which program, at which revision, and as it was
/// left by whatever was done to it last (`Held::mark`). Somebody who signed in
/// meanwhile is not answered with how it stood before.
type Of = (String, u64, u64, Question);

/// What a program answered, and the revision it was at.
#[derive(Clone)]
struct Said {
    event: Event,
    revision: u64,
}

/// What programs are being asked now. Whoever asks the same of one waits for the
/// answer to whoever asked first, which is everybody's. A refusal is not: the next
/// of them asks for themselves then, by their own right.
#[derive(Default)]
pub(in crate::programs) struct Asking(Mutex<HashMap<Of, Weak<OnceCell<Said>>>>);

impl Asking {
    fn one(&self, of: Of) -> Arc<OnceCell<Said>> {
        let mut all = lock(&self.0);
        all.retain(|_, it| it.strong_count() > 0);
        if let Some(asked) = all.get(&of).and_then(Weak::upgrade) {
            return asked;
        }
        let asked = Arc::default();
        all.insert(of, Arc::downgrade(&asked));
        asked
    }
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
        let program = self.opus.thinks(name, &by.enter).await?;
        Ok(self.offers(by, &program).await?.0)
    }

    /// The same, and the revision the program was at.
    async fn offers(
        &self,
        by: &ProgramUser,
        program: &Program,
    ) -> Result<(BrainAnswer<BrainModels>, u64), Refusal> {
        let said = self.is_asked(by, program, Question::Models).await?;
        let models = answer(said.event, |event| match event {
            Event::Models(listing) => Some(listing.into()),
            _ => None,
        })?;
        Ok((models, said.revision))
    }

    /// How the program `name` stands: whether it is there, its version, and
    /// whether it is signed in.
    pub async fn status(
        &self,
        by: &ProgramUser,
        name: &str,
    ) -> Result<BrainAnswer<BrainStatus>, Refusal> {
        let program = self.opus.thinks(name, &by.enter).await?;
        Ok(self.stands(by, &program).await?.0)
    }

    /// The same, and the revision the program was at.
    async fn stands(
        &self,
        by: &ProgramUser,
        program: &Program,
    ) -> Result<(BrainAnswer<BrainStatus>, u64), Refusal> {
        let said = self.is_asked(by, program, Question::Status).await?;
        let status = answer(said.event, |event| match event {
            Event::Status(status) => Some(status.into()),
            _ => None,
        })?;
        Ok((status, said.revision))
    }

    /// How the program `op` names stands, as its person is told.
    pub async fn told_status(
        &self,
        op: Admitted<ProgramStatus>,
    ) -> Result<ProgramStatusAnswer, Refusal> {
        let op = Arc::new(op);
        let program = op.args().program.clone();
        let by = ProgramUser::of_call(&op);
        let now = self.opus.thinks(&program, &by.enter).await?;
        let installs = || self.opus.held.installs(&now.server);
        let asked = match installs() {
            true => None,
            false => Some(self.stands(&by, &now).await),
        };
        // Whoever asked just before that began heard of what is no more.
        let Some(asked) = asked.filter(|_| !installs()) else {
            return Ok(ProgramStatusAnswer::Status {
                program,
                revision: now.revision,
                is: ProgramStatusStatusIs::Installing,
                version: None,
                account: None,
                installs: false,
                updates: false,
            });
        };
        let (answer, revision) = asked?;
        let status = match answer {
            BrainAnswer::Answered(status) => status,
            BrainAnswer::Refused(refused) => {
                return Ok(ProgramStatusAnswer::Unanswered(unanswered(
                    program, &refused,
                )));
            }
        };
        let (is, version) = match status.program {
            BrainProgram::Missing => (ProgramStatusStatusIs::Missing, None),
            BrainProgram::Blocked => (ProgramStatusStatusIs::Blocked, None),
            BrainProgram::Outdated(version) => (ProgramStatusStatusIs::Outdated, version),
            BrainProgram::Available(version) => (ProgramStatusStatusIs::Available, version),
            BrainProgram::Unknown => (ProgramStatusStatusIs::Unknown, None),
        };
        let account = status.account.map(|account| {
            let (is, plan) = match account {
                BrainAccount::SignedIn { plan } => (AccountIs::SignedIn, plan),
                BrainAccount::Key { .. } => (AccountIs::Key, None),
                BrainAccount::SignedOut => (AccountIs::SignedOut, None),
                BrainAccount::NotNeeded => (AccountIs::NotNeeded, None),
                BrainAccount::Unknown => (AccountIs::Unknown, None),
            };
            Account { is, plan }
        });
        Ok(ProgramStatusAnswer::Status {
            program,
            revision,
            is,
            version: shown(version),
            account,
            installs: status.installs,
            updates: status.updates,
        })
    }

    /// The models that the program `op` names has, as its person is told.
    pub async fn told_models(
        &self,
        op: Admitted<ProgramModels>,
    ) -> Result<ProgramModelsAnswer, Refusal> {
        let op = Arc::new(op);
        let program = op.args().program.clone();
        let by = ProgramUser::of_call(&op);
        let now = self.opus.thinks(&program, &by.enter).await?;
        if self.opus.held.installs(&now.server) {
            return Err(BEING_INSTALLED);
        }
        let (answer, revision) = self.offers(&by, &now).await?;
        let listed = match answer {
            BrainAnswer::Answered(listed) => listed,
            BrainAnswer::Refused(refused) => {
                return Ok(ProgramModelsAnswer::Unanswered(unanswered(
                    program, &refused,
                )));
            }
        };
        let models = listed.models.into_iter();
        let models = models.filter_map(|it| model(it.id, &it.name));
        let models: Vec<_> = models.take(MAX_MODELS).collect();
        let is_listed = |id: &String| models.iter().any(|it| it.model == *id);
        Ok(ProgramModelsAnswer::Models {
            program,
            revision,
            default: listed.default.filter(is_listed),
            models,
        })
    }

    /// What `program` answers `question`, to whoever asks it that now.
    async fn is_asked(
        &self,
        by: &ProgramUser,
        program: &Program,
        question: Question,
    ) -> Result<Said, Refusal> {
        let (held, server) = (&self.opus.held, program.server.clone());
        let mark = held.mark(&server);
        let asked = held.asking.one((server, program.revision, mark, question));
        let asks = || {
            self.asks(by, &program.name, |id| {
                let query = Query { id, keys: None };
                match question {
                    Question::Models => Command::Models(query),
                    Question::Status => Command::Status(query),
                }
            })
        };
        asked.get_or_try_init(asks).await.cloned()
    }

    /// Installs the program `op` names, or brings it up to date, as `updates`
    /// does. From here on it is the home that does it: whoever stops waiting for
    /// this, as their page or their app closes, ends nothing of it.
    pub async fn install(
        &self,
        op: Admitted<ProgramInstall>,
    ) -> Result<ProgramInstallAnswer, Refusal> {
        let op = Arc::new(op);
        let (program, seen) = (op.args().program.clone(), op.args().seen);
        let (opus, by, name) = (
            self.opus.clone(),
            ProgramUser::of_call(&op),
            program.clone(),
        );
        let (says, said) = oneshot::channel();
        let installs = async move {
            // Nobody may be there to hear it.
            let _ = says.send(opus.programs().updates(&by, &name, seen).await);
        };
        let tasks = self.opus.sanctum.tasks();
        tasks.effect("opus.program_install", Box::pin(installs));
        let updated = said.await.map_err(|_| NOT_KNOWN)??;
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
        answer(event?.event, |event| match event {
            Event::Updated { did, .. } => Some(BrainUpdated::from(did)),
            _ => None,
        })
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
        let said = self.asks(by, name, forget).await?;
        answer(said.event, |event| {
            matches!(event, Event::Forgot(_)).then_some(())
        })
    }

    /// The program `server` is another one now: how the last one ended is not
    /// held against it.
    async fn is_repaired(&self, enter: &Enter, server: &str) -> Result<(), Refusal> {
        let (enter, server) = (enter.clone(), server.to_owned());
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
    ) -> Result<Said, Refusal> {
        self.does(by, name, (Does::Ask, command)).await
    }

    /// The same, in a process that is there for what `does` says.
    async fn does(
        &self,
        by: &ProgramUser,
        name: &str,
        (does, command): (Does, impl FnOnce(Id) -> Command),
    ) -> Result<Said, Refusal> {
        let mut command = command(words::id("c").ok_or(BROKEN)?);
        let changes = matches!(command, Command::Update(_) | Command::Forget(_));
        let within = command.answered_within_ms().unwrap_or(0) + BEYOND_MS;
        let until = Instant::now() + Duration::from_millis(within);
        let server = self.opus.thinks(name, &by.enter).await?.server;
        let wants = || Wants {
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
        let live = self.opus.finds_room(&server, wants, &by.enter).await?;
        // What installs it goes on by itself from here on, as long as its person is
        // let in and the program is theirs: whoever asked for it may have gone.
        let enter = match does {
            Does::Install(_) => self.opus.as_session(&live),
            _ => by.enter.clone(),
        };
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
                    let why = gone(Some(&ended));
                    break (ended, why);
                }
            };
            match exchange.read(&line) {
                Ok(Some(Told::Write(line))) => {
                    changing = changes.then(|| self.opus.held.changes(&server));
                    if let Err(why) = self.tells(&live, line, &enter).await {
                        // It may have ended meanwhile, which says more.
                        let why = live.over().map_or(why, |ended| gone(Some(ended)));
                        break (Over::CLOSED, why);
                    }
                }
                Ok(Some(Told::Answer(event))) => {
                    let is_another = matches!(
                        event,
                        Event::Updated {
                            did: Updated::Installed { .. } | Updated::Changed { .. },
                            ..
                        }
                    );
                    let repaired = match is_another {
                        true => self.is_repaired(&enter, &server).await,
                        false => Ok(()),
                    };
                    self.opus.ends(&live, Over::CLOSED).await;
                    repaired?;
                    let revision = live.revision;
                    return Ok(Said { event, revision });
                }
                Ok(None) => {}
                Err(end) => {
                    let ended = Over::driver(end.word());
                    let why = gone(Some(&ended));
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
