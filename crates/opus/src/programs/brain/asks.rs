// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program is asked once, with no turn: which models it has, how it
//! stands, to update itself, and to forget a session of its own. Each is a
//! process of its own beside whatever else runs of it.
//!
//! The first two run the program for some seconds as any session of it does, and ask no
//! model, so their person may ask them at any time. What holds them back is that one process answers all who ask a program the
//! same at once (`Shared`), and that it is one of the few sessions a program may have
//! open.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use arca::Lane;
use prima::task::{BoxFuture, Exit, Token};
use prima::{Class, Generation, Reason, Refusal};
use sanctum::Admitted;
use tokio::sync::{OnceCell, oneshot};
use tokio::time::{Instant, sleep_until, timeout, timeout_at};

use super::{
    BROKEN, BrainAccount, BrainAnswer, BrainModels, BrainNo, BrainProgram, BrainRefused,
    BrainStatus, BrainUpdated, UNFIT, gone, words,
};
use crate::core::session::Over;
use crate::locus::backends::client::Undone;
use crate::locus::brain::command::{Command, Forget, Query};
use crate::locus::brain::event::{Event, Updated};
use crate::locus::brain::session::{Exchange, Told};
use crate::locus::brain::value::Id;
use crate::ops::program::{
    Account, AccountIs, Model, ProgramInstallDoneDid, ProgramInstallNotDoneWhy,
    ProgramStatusStatusIs, Unanswered, UnansweredWhy, Way,
};
use crate::ops::{
    ProgramInstall, ProgramInstallAnswer, ProgramModels, ProgramModelsAnswer, ProgramStatus,
    ProgramStatusAnswer,
};
use crate::programs::held::{Holds, lock};
use crate::programs::output::Line;
use crate::programs::rows::{self, Program, Session as Row};
use crate::programs::sessions::{BEING_INSTALLED, CHANGED_SINCE, Does, Enter, Wants};
use crate::programs::{NOT_KNOWN, ProgramUser, Programs};

/// How long a program may take to start and to answer, beyond what its
/// driver gives it.
const BEYOND_MS: u64 = 60_000;
/// How long its end is written down for, past the time it had.
const ENDS_WITHIN: Duration = Duration::from_secs(5);
/// How long whoever has a program installed waits for its installer's process to be
/// gone, once that said what it did.
const GONE_WITHIN: Duration = Duration::from_secs(30);

/// The most models that a person is told of.
const MAX_MODELS: usize = 512;

const SILENT: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("brain_silent"),
    "The program did not answer in time.",
);

/// The program's own refusal as its person is told it. What kind it is its driver says
/// by itself.
fn unanswered(program: String, refused: BrainRefused) -> Unanswered {
    let why = match refused.how {
        BrainNo::NotDone {
            signed_out: true, ..
        } => UnansweredWhy::SignedOut,
        BrainNo::NotDone { program, .. } => match program {
            Some(BrainProgram::Missing) => UnansweredWhy::Missing,
            Some(BrainProgram::Outdated(_)) => UnansweredWhy::Outdated,
            Some(BrainProgram::Blocked) => UnansweredWhy::Blocked,
            Some(BrainProgram::Available(_) | BrainProgram::Unknown) | None => {
                UnansweredWhy::Failed
            }
        },
        BrainNo::Unsupported | BrainNo::Uncertain | BrainNo::Skipped => UnansweredWhy::Failed,
    };
    Unanswered {
        program,
        says: refused.says,
        why,
    }
}

/// A question to a program, by what it answers.
trait Answers: Clone + Send + Sync + Sized {
    fn question(query: Query) -> Command;
    fn of(event: Event) -> Option<Self>;
    fn asking(asking: &Asking) -> &Shared<Self>;
}

impl Answers for BrainModels {
    fn question(query: Query) -> Command {
        Command::Models(query)
    }

    fn of(event: Event) -> Option<Self> {
        match event {
            Event::Models(listing) => Some(listing.into()),
            _ => None,
        }
    }

    fn asking(asking: &Asking) -> &Shared<Self> {
        &asking.models
    }
}

impl Answers for BrainStatus {
    fn question(query: Query) -> Command {
        Command::Status(query)
    }

    fn of(event: Event) -> Option<Self> {
        match event {
            Event::Status(status) => Some(status.into()),
            _ => None,
        }
    }

    fn asking(asking: &Asking) -> &Shared<Self> {
        &asking.status
    }
}

/// Which program is asked, at which revision, and as it was left by whatever was done
/// to it last (`Held::mark`). What it answers as one of these says nothing of another:
/// somebody may have signed in meanwhile.
type Of = (String, u64, u64);

/// What programs are being asked now. Whoever asks the same of one waits for the
/// answer to whoever asked first, which is everybody's. A refusal is not, the
/// program's own neither: the next of them asks for themselves then, by their own
/// right.
struct Shared<T>(Mutex<HashMap<Of, Weak<OnceCell<T>>>>);

impl<T> Default for Shared<T> {
    fn default() -> Self {
        Self(Mutex::default())
    }
}

impl<T> Shared<T> {
    fn one(&self, of: &Of) -> Arc<OnceCell<T>> {
        let mut all = lock(&self.0);
        all.retain(|_, it| it.strong_count() > 0);
        if let Some(asked) = all.get(of).and_then(Weak::upgrade) {
            return asked;
        }
        let asked = Arc::new(OnceCell::new());
        all.insert(of.clone(), Arc::downgrade(&asked));
        asked
    }
}

#[derive(Default)]
pub(in crate::programs) struct Asking {
    models: Shared<BrainModels>,
    status: Shared<BrainStatus>,
}

/// Why there is no answer: the home's refusal, or the program's own.
enum No {
    Ours(Refusal),
    Its(BrainRefused),
}

impl From<Refusal> for No {
    fn from(why: Refusal) -> Self {
        Self::Ours(why)
    }
}

/// The answer of an event, or the program's own refusal.
fn answer<T>(event: Event, read: impl FnOnce(Event) -> Option<T>) -> Result<T, No> {
    match event {
        Event::Refused(refused) => Err(No::Its((&refused).into())),
        event => read(event).ok_or(No::Ours(BROKEN)),
    }
}

/// The same, where a refusal of the program's is what it answered.
fn answered<T>(said: Result<T, No>) -> Result<BrainAnswer<T>, Refusal> {
    match said {
        Ok(said) => Ok(BrainAnswer::Answered(said)),
        Err(No::Its(refused)) => Ok(BrainAnswer::Refused(refused)),
        Err(No::Ours(why)) => Err(why),
    }
}

/// How long a program has for `command`, from when it is asked for to its answer.
fn within(command: &Command) -> Duration {
    Duration::from_millis(command.answered_within_ms().unwrap_or(0) + BEYOND_MS)
}

fn first() -> Result<Id, Refusal> {
    words::id("c").ok_or(BROKEN)
}

impl Programs<'_> {
    /// The models and the access choices the program `name` of the person
    /// `by` has.
    pub async fn models(
        &self,
        by: &ProgramUser,
        name: &str,
    ) -> Result<BrainAnswer<BrainModels>, Refusal> {
        answered(self.is_asked(by, name).await.map(|(said, _)| said))
    }

    /// How the program `name` stands: whether it is there, its version, and
    /// whether it is signed in.
    pub async fn status(
        &self,
        by: &ProgramUser,
        name: &str,
    ) -> Result<BrainAnswer<BrainStatus>, Refusal> {
        answered(self.is_asked(by, name).await.map(|(said, _)| said))
    }

    /// How the program `op` names stands, as its person is told.
    pub async fn told_status(
        &self,
        op: Admitted<ProgramStatus>,
    ) -> Result<ProgramStatusAnswer, Refusal> {
        let op = Arc::new(op);
        let program = op.args().program.clone();
        let by = ProgramUser::of_call(&op);
        let (status, now): (BrainStatus, _) = match self.is_asked(&by, &program).await {
            Ok(said) => said,
            Err(No::Its(refused)) => {
                return Ok(ProgramStatusAnswer::Unanswered(unanswered(
                    program, refused,
                )));
            }
            Err(No::Ours(why)) if why.reason == BEING_INSTALLED.reason => {
                // It is the one that is there now that is installed: a change of it
                // ends that.
                let now = self.opus.thinks(&program, &by.enter).await?;
                return Ok(ProgramStatusAnswer::Status {
                    program,
                    revision: now.revision,
                    is: ProgramStatusStatusIs::Installing,
                    version: None,
                    account: None,
                    installs: false,
                    updates: false,
                });
            }
            Err(No::Ours(why)) => return Err(why),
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
        // Its driver knows what it can install, and not that nothing of it is kept.
        let is_kept = now.definition.is_kept();
        Ok(ProgramStatusAnswer::Status {
            program,
            revision: now.revision,
            is,
            version,
            account,
            installs: is_kept && status.installs,
            updates: is_kept && status.updates,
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
        let (listed, now): (BrainModels, _) = match self.is_asked(&by, &program).await {
            Ok(said) => said,
            Err(No::Its(refused)) => {
                return Ok(ProgramModelsAnswer::Unanswered(unanswered(
                    program, refused,
                )));
            }
            Err(No::Ours(why)) => return Err(why),
        };
        let models = listed.models.into_iter().map(|it| Model {
            model: it.id,
            name: it.name,
        });
        let models: Vec<_> = models.take(MAX_MODELS).collect();
        let is_listed = |id: &String| models.iter().any(|it| it.model == *id);
        Ok(ProgramModelsAnswer::Models {
            program,
            revision: now.revision,
            default: listed.default.filter(is_listed),
            models,
        })
    }

    /// What the program `name` of the person `by` answers, and which it is. Whoever
    /// waited for that is let in once more as they are given it, and it is of the
    /// program as it is then. Where that became another meanwhile it is asked anew,
    /// once. All of it has one time.
    async fn is_asked<T: Answers>(&self, by: &ProgramUser, name: &str) -> Result<(T, Program), No> {
        let within = within(&T::question(Query {
            id: first()?,
            keys: None,
        }));
        let until = Instant::now() + within;
        let of = |program: &Program| -> Of {
            let mark = self.opus.held.mark(&program.server);
            (program.server.clone(), program.revision, mark)
        };
        let asked = async {
            let mut now = self.opus.thinks(name, &by.enter).await?;
            for _ in 0..2 {
                let as_it_was = of(&now);
                let one = T::asking(&self.opus.held.asking).one(&as_it_was);
                let asks = || async {
                    // It became another as this waited for whoever asked before it.
                    if of(&now) != as_it_was {
                        return Err(No::Ours(CHANGED_SINCE));
                    }
                    let question = |id| T::question(Query { id, keys: None });
                    let said = self.does(by, name, Does::Ask, question, until).await?;
                    answer(said, T::of)
                };
                let said = one.get_or_try_init(asks).await.cloned();
                now = self.opus.thinks(name, &by.enter).await?;
                if of(&now) == as_it_was {
                    return said.map(|said| (said, now));
                }
            }
            Err(No::Ours(CHANGED_SINCE))
        };
        let asked = timeout_at(until + ENDS_WITHIN, asked).await;
        asked.unwrap_or(Err(No::Ours(SILENT)))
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
        // It is begun once, and ends with the home.
        let begins = Mutex::new(Some((opus, by, name, says)));
        let work = move |token: Token| -> BoxFuture<'static, Exit> {
            let begins = lock(&begins).take();
            Box::pin(async move {
                if let Some((opus, by, name, says)) = begins {
                    tokio::select! {
                        biased;
                        () = token.cancelled() => {}
                        updated = async { opus.programs().updates(&by, &name, seen).await } => {
                            // Nobody may be there to hear it.
                            let _ = says.send(updated);
                        }
                    }
                }
                Exit::Done
            })
        };
        let tasks = self.opus.sanctum.tasks();
        tasks.run("opus.program_install", Box::new(work));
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
                    version,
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
            says: refused.says,
            version,
        })
    }

    /// Runs the program's own updater, or its vendor's installer where it is
    /// missing, for the program as it was at the revision `seen`: in the folder
    /// it keeps, and with nothing else of its person's. Whoever asks it something is
    /// done with first, and nothing runs before their processes are gone. Those of it that rest are
    /// ended, so that the next turn has what is there now. It is over once its process
    /// is gone. One of class `uncertain` may have been done.
    pub async fn updates(
        &self,
        by: &ProgramUser,
        name: &str,
        seen: u64,
    ) -> Result<BrainAnswer<BrainUpdated>, Refusal> {
        let program = self.opus.thinks(name, &by.enter).await?;
        program.is_kept_as(seen)?;
        let server = program.server;
        let until = Instant::now() + within(&Command::Update(first()?));
        let event = self.does(by, name, Does::Install(seen), Command::Update, until);
        let event = event.await;
        self.opus.held.rests.clears(self.opus, &server, None).await;
        answered(answer(event?, |event| match event {
            Event::Updated { did, .. } => Some(BrainUpdated::from(did)),
            _ => None,
        }))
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
        let until = Instant::now() + Duration::from_millis(BEYOND_MS);
        let said = self.does(by, name, Does::Ask, forget, until).await?;
        answered(answer(said, |event| {
            matches!(event, Event::Forgot(_)).then_some(())
        }))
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

    /// Asks the program `name` one thing in a process of its own, which is there for
    /// what `does` says, and answers what it said to it by `until`: what is waited for
    /// before it is told counts too.
    async fn does(
        &self,
        by: &ProgramUser,
        name: &str,
        does: Does,
        command: impl FnOnce(Id) -> Command,
        until: Instant,
    ) -> Result<Event, Refusal> {
        let mut command = command(first()?);
        let changes = matches!(command, Command::Update(_) | Command::Forget(_));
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
        let live = self.opus.finds_room(&server, wants, &by.enter);
        let live = timeout_at(until, live).await.map_err(|_| SILENT)??;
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
                    let Ok(told) = timeout_at(until, self.tells(&live, line, &enter)).await else {
                        break (Over::SILENT, SILENT);
                    };
                    if let Err(why) = told {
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
                    self.is_done(&live, Over::CLOSED).await;
                    repaired?;
                    return Ok(event);
                }
                Ok(None) => {}
                Err(end) => {
                    let ended = Over::driver(end.word());
                    let why = gone(Some(&ended));
                    break (ended, why);
                }
            }
        };
        self.is_done(&live, ended).await;
        Err(if changing.is_some() { NOT_KNOWN } else { why })
    }

    /// Ends the session of what was asked, and waits for the process of one that
    /// installed the program to be gone: until then it goes on. A service that is not
    /// there cannot say so, and what it did was heard all the same.
    async fn is_done(&self, live: &Holds, over: Over) {
        self.opus.ends(live, over).await;
        if live.apart {
            drop(timeout(GONE_WITHIN, self.opus.held.until_gone(live.id)).await);
        }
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
