// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One process of a driver as the home that holds it sees it: what it may
//! be told now, what each of its lines changes, and what nobody knows once
//! it is gone.
//!
//! ```text
//! hello ─► start ─► started ─► work ─► posts, answers, replies ─► idle ─┐
//!            ▲         │         ▲                                       │
//!            └─ gone ◄─┘         └─────────── the program waits ◄────────┘
//! ```
//!
//! A `Session` holds a program at a thread's work. An `Exchange` is a
//! process of the driver for one command that no work writes.

use std::collections::{BTreeMap, BTreeSet};

use super::command::{Command, Forget, Query};
use super::event::{Ending, Event, Hello, Idle, Native, Phase, Refusal, Refused, Started, Stop};
use super::question::{Question, Unfit};
use super::value::Id;
use super::{Unread, VERSION};

/// The most calls, questions and runs of its own tools that a program has
/// open at once. A question among them is held whole, and can be as long as a
/// line is.
const MAX_OPEN: usize = 1_024;
const MAX_QUESTIONS: usize = 16;

/// How a driver's process ended for whoever held it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum End {
    /// As its last line said.
    Said(Ending),
    /// Its process ended and it said nothing of why.
    Exited,
    /// A line of its did not read.
    Unread(Unread),
    /// A line of its read, and was none the wire allows there: the two no
    /// longer agree on what was asked and what was answered.
    OutOfTurn,
    /// Its program has more open at once than any may.
    TooMuch,
    /// A line of its was lost before it was read.
    Dropped,
    /// It speaks an older wire than this home, so Locus is of an earlier
    /// release,
    OldDriver,
    /// or a newer one, so this home is.
    NewDriver,
}

impl End {
    /// The end by the one word it is kept as.
    pub(crate) const fn word(self) -> &'static str {
        match self {
            Self::Said(why) => why.word(),
            Self::Exited => "exited",
            Self::Unread(why) => why.word(),
            Self::OutOfTurn => "out_of_turn",
            Self::TooMuch => Unread::TooLarge.word(),
            Self::Dropped => "dropped",
            Self::OldDriver => "old_driver",
            Self::NewDriver => "new_driver",
        }
    }
}

/// Why a command was not written. Nothing of it was.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum NotWritten {
    /// The driver has not said hello, or has not answered the last command.
    Busy,
    /// No program runs.
    NotStarted,
    /// One runs already.
    Running,
    /// The program is still at the work it was given.
    AtWork,
    /// It is of another work, or answers a call or a question that is not
    /// open: one never asked, answered already or no longer waited on.
    NotThisWork,
    /// A post before it waits for the program's turn to end.
    Behind,
    /// The program was given this post, or may have been.
    Twice,
    /// The question does not take this answer.
    Unfit(Unfit),
    /// A `Session` writes no command of an `Exchange`'s, and an `Exchange`
    /// none of a `Session`'s.
    Elsewhere,
    /// No driver would read it.
    Unread(Unread),
    /// The driver's process is over.
    Over,
}

/// How long a program is waited for with nothing heard of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Waits {
    /// At its work, or until it takes one.
    pub(crate) silence_ms: u64,
    /// While something of its own runs: a tool, or what it left behind.
    pub(crate) running_ms: u64,
    /// Between two works, with nothing running.
    pub(crate) rest_ms: u64,
}

/// What nobody knows, and what nobody did, once a session is gone.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(crate) struct Left {
    /// The posts the program has, or may have, and did not answer, in the
    /// order they were written. The start that goes on with the session
    /// names them as `pending`. None is ever written again.
    pub(crate) pending: Vec<Id>,
    /// The post the program surely was not given: it waits again, as if it
    /// had never been written.
    pub(crate) unwritten: Option<Id>,
    /// The call whose answer was written and may not have arrived.
    pub(crate) answer: Option<Id>,
    /// The question whose reply was written and may not have arrived. It is
    /// not asked again.
    pub(crate) reply: Option<Id>,
    /// The calls nobody answered. The program holds them no more.
    pub(crate) asks: Vec<Id>,
    /// The questions nobody answered, likewise.
    pub(crate) questions: Vec<Id>,
}

/// Whether a program runs in the process.
enum Program {
    Down,
    /// A start of this generation is not answered.
    Starting(u64),
    Up {
        generation: u64,
        /// The work it was given last.
        work: Option<Id>,
    },
}

/// The command the driver has not answered.
enum Out {
    Start {
        /// The session it goes on with, or none for a new one.
        resumes: Option<Id>,
    },
    Work {
        id: Id,
        work: Id,
    },
    Post {
        id: Id,
        /// Whether an idle named it already.
        answered: bool,
    },
    Answer {
        id: Id,
        ask: Id,
    },
    Reply {
        id: Id,
        question: Id,
    },
}

/// The post the program takes only once its turn is over. None is written
/// past it, so there is never another.
struct Later {
    id: Id,
    /// Whether that turn is over.
    rested: bool,
}

/// One process of a driver with a program at a thread's work.
pub(crate) struct Session {
    opened_at: u64,
    /// When something was last heard of the program, or told to it.
    heard_at: u64,
    boot: Option<Id>,
    program: Program,
    out: Option<Out>,
    /// The posts a start named, until it is answered.
    named: Vec<Id>,
    /// The posts the program took, or may have, that no idle has named.
    owed: Vec<Id>,
    later: Option<Later>,
    asks: BTreeSet<Id>,
    /// A question stays open until its reply is taken or it is withdrawn.
    questions: BTreeMap<Id, Question>,
    /// The runs of the program's own tools that have not ended.
    own: BTreeSet<Id>,
    background: Vec<Id>,
    woke: bool,
    /// Whether the program took a post of the work it has,
    is_posted: bool,
    /// and whether what it is at may be another session's doing, until that turn
    /// of its is over: it began something by itself, was written to, or called
    /// before it took one.
    is_others: bool,
    /// Whether the program surely waits for its next work, so that it says
    /// nothing of any.
    waits: bool,
    /// How the last turn ended, until something of another is heard.
    turn: Option<Stop>,
    end: Option<End>,
}

impl Session {
    /// A session whose process was opened at `now`. Its driver speaks first.
    pub(crate) fn opened(now: u64) -> Self {
        Self {
            opened_at: now,
            heard_at: now,
            boot: None,
            program: Program::Down,
            out: None,
            named: Vec::new(),
            owed: Vec::new(),
            later: None,
            asks: BTreeSet::new(),
            questions: BTreeMap::new(),
            own: BTreeSet::new(),
            background: Vec::new(),
            woke: false,
            is_posted: false,
            is_others: false,
            waits: false,
            turn: None,
            end: None,
        }
    }

    /// The driver process's own id, once it said hello.
    pub(crate) fn boot(&self) -> Option<&Id> {
        self.boot.as_ref()
    }

    /// What the program has running while it waits, in words a person
    /// reads.
    pub(crate) fn background(&self) -> &[Id] {
        &self.background
    }

    /// Whether the program began something by itself that no work has yet.
    /// The next work or post takes it.
    pub(crate) fn woke(&self) -> bool {
        self.woke
    }

    /// How the program's last turn ended, where that ended its work: it said
    /// so, and nothing is owed either way. Such a program can wait for its
    /// next work.
    pub(crate) fn over(&self) -> Option<Stop> {
        let nothing_owed = self.end.is_none()
            && self.out.is_none()
            && self.owed.is_empty()
            && self.later.is_none()
            && self.asks.is_empty()
            && self.questions.is_empty();
        self.turn.filter(|_| nothing_owed)
    }

    /// Whether the program took a post of the work it has. What it does before
    /// that is no answer to the home.
    pub(crate) fn is_posted(&self) -> bool {
        self.is_posted
    }

    /// Whether the program waits for the home, with nothing on its way to it:
    /// for its next work, or for what a call of its came to that it made for the
    /// home.
    pub(crate) fn is_waiting(&self) -> bool {
        let is_asked = self.end.is_none() && self.out.is_none() && !self.asks.is_empty();
        is_asked && !self.is_others || self.over().is_some()
    }

    /// The post to write again now, as it was: the one the program would
    /// take only once its turn was over, as it is.
    pub(crate) fn again(&self) -> Option<&Id> {
        let later = self.later.as_ref().filter(|later| later.rested)?;
        (self.out.is_none() && self.end.is_none()).then_some(&later.id)
    }

    /// Whether the program still waits on this question.
    pub(crate) fn question_is_open(&self, question: &Id) -> bool {
        self.questions.contains_key(question)
    }

    /// Takes the question whose reply was refused, if it was still open.
    pub(crate) fn take_refused_question(&mut self, question: &Id) -> bool {
        self.questions.remove(question).is_some()
    }

    /// When the program has been silent for too long. A call waiting for
    /// the home suspends that wait. A program question and its reply stay
    /// on the silence clock.
    pub(crate) fn overdue_at(&self, waits: &Waits) -> Option<u64> {
        if self.end.is_some() {
            return None;
        }
        let runs = !self.own.is_empty() || !self.background.is_empty() || self.woke;
        let or_running = |else_ms| if runs { waits.running_ms } else { else_ms };
        let question_waits =
            !self.questions.is_empty() || matches!(self.out, Some(Out::Reply { .. }));
        let (since, wait) = match &self.program {
            // A start lasts until its work is taken, whatever is said
            // meanwhile.
            Program::Down | Program::Starting(_) | Program::Up { work: None, .. } => {
                (self.opened_at, waits.silence_ms)
            }
            Program::Up { work: Some(_), .. } if self.over().is_some() => {
                (self.heard_at, or_running(waits.rest_ms))
            }
            Program::Up { work: Some(_), .. } if question_waits => {
                (self.heard_at, waits.silence_ms)
            }
            Program::Up { work: Some(_), .. } if !self.asks.is_empty() && self.out.is_none() => {
                return None;
            }
            Program::Up { work: Some(_), .. } => (self.heard_at, or_running(waits.silence_ms)),
        };
        Some(since.saturating_add(wait))
    }

    /// The line `command` is written as at `now`, once it may be. From then
    /// on it counts as written: where the transport says that surely nothing
    /// of it arrived, `unsent` takes it back.
    pub(crate) fn write(&mut self, command: &Command, now: u64) -> Result<String, NotWritten> {
        let out = self.admits(command)?;
        let line = command.line().map_err(NotWritten::Unread)?;
        match (command, &out) {
            (Command::Start(start), _) => {
                self.program = Program::Starting(start.generation);
                self.named = start.pending.clone().unwrap_or_default();
            }
            (_, Out::Post { .. }) => {
                self.later = None;
                self.waits = false;
                self.turn = None;
            }
            (_, Out::Answer { ask, .. }) => {
                self.asks.remove(ask);
            }
            (_, Out::Start { .. } | Out::Work { .. } | Out::Reply { .. }) => {}
        }
        self.out = Some(out);
        self.heard_at = now;
        Ok(line)
    }

    /// Whether `command` may be written now.
    fn admits(&self, command: &Command) -> Result<Out, NotWritten> {
        if self.end.is_some() {
            return Err(NotWritten::Over);
        }
        if self.boot.is_none() || self.out.is_some() {
            return Err(NotWritten::Busy);
        }
        let given = match (&self.program, command) {
            (
                _,
                Command::Models(_)
                | Command::Forget(_)
                | Command::Update(_)
                | Command::Status(_)
                | Command::Relay(_),
            ) => return Err(NotWritten::Elsewhere),
            (Program::Down, Command::Start(start)) => {
                let resumes = start.session.clone();
                return Ok(Out::Start { resumes });
            }
            (Program::Starting(_) | Program::Up { .. }, Command::Start(_)) => {
                return Err(NotWritten::Running);
            }
            (Program::Down | Program::Starting(_), _) => return Err(NotWritten::NotStarted),
            (Program::Up { work, .. }, _) => work.as_ref(),
        };
        let ours = |is: bool| is.then_some(()).ok_or(NotWritten::NotThisWork);
        match command {
            Command::Work(work) if self.waits => Ok(Out::Work {
                id: work.id.clone(),
                work: work.work.clone(),
            }),
            Command::Work(_) => Err(NotWritten::AtWork),
            Command::Post(post) => {
                ours(given == Some(&post.work))?;
                if self.owed.contains(&post.id) {
                    return Err(NotWritten::Twice);
                }
                let waits = |later: &Later| later.id != post.id || !later.rested;
                if self.later.as_ref().is_some_and(waits) {
                    return Err(NotWritten::Behind);
                }
                Ok(Out::Post {
                    id: post.id.clone(),
                    answered: false,
                })
            }
            Command::Answer(answer) => {
                ours(self.asks.contains(&answer.ask))?;
                Ok(Out::Answer {
                    id: answer.id.clone(),
                    ask: answer.ask.clone(),
                })
            }
            Command::Reply(reply) => {
                let question = self.questions.get(&reply.question);
                let question = question.ok_or(NotWritten::NotThisWork)?;
                question.takes(&reply.outcome).map_err(NotWritten::Unfit)?;
                Ok(Out::Reply {
                    id: reply.id.clone(),
                    question: question.id.clone(),
                })
            }
            Command::Start(_)
            | Command::Models(_)
            | Command::Forget(_)
            | Command::Update(_)
            | Command::Status(_)
            | Command::Relay(_) => Err(NotWritten::Elsewhere),
        }
    }

    /// Takes back the line `write` answered last: surely nothing of it
    /// reached the driver. A write whose answer was lost is not one: what
    /// it carried is for `left` to say.
    pub(crate) fn unsent(&mut self) {
        match self.out.take() {
            None | Some(Out::Work { .. } | Out::Reply { .. }) => {}
            Some(Out::Start { .. }) => self.program = Program::Down,
            Some(Out::Post { id, .. }) => self.later = Some(Later { id, rested: true }),
            Some(Out::Answer { ask, .. }) => {
                self.asks.insert(ask);
            }
        }
    }

    /// Takes one line of the driver's, read at `now`, and answers what it
    /// says. A line that is not to be there ends the session, and after its
    /// end nothing is acted on: each line answers none.
    pub(crate) fn read(&mut self, line: &[u8], now: u64) -> Result<Option<Event>, End> {
        if self.end.is_some() {
            return Ok(None);
        }
        let event = Event::read(line).map_err(End::Unread);
        let taken = event.and_then(|event| self.take(&event, now).map(|()| event));
        if let Err(end) = taken {
            self.end = Some(end);
        }
        taken.map(Some)
    }

    /// Lines of the driver's were lost before they were read: what the
    /// session holds is no longer all that was said, and it is over.
    pub(crate) fn dropped(&mut self) {
        self.end.get_or_insert(End::Dropped);
    }

    /// How the session ended, once its process has: as its driver said, or
    /// as a line of its broke it.
    pub(crate) fn exited(&self) -> End {
        self.end.unwrap_or(End::Exited)
    }

    /// What the session leaves, wherever it stopped.
    pub(crate) fn left(&self) -> Left {
        let mut left = Left {
            pending: [&self.named[..], &self.owed[..]].concat(),
            unwritten: self.later.as_ref().map(|later| later.id.clone()),
            answer: None,
            reply: None,
            asks: self.asks.iter().cloned().collect(),
            questions: self.questions.keys().cloned().collect(),
        };
        match &self.out {
            None | Some(Out::Start { .. } | Out::Work { .. }) => {}
            Some(Out::Post { id, answered, .. }) => {
                if !answered {
                    left.pending.push(id.clone());
                }
            }
            Some(Out::Answer { ask, .. }) => left.answer = Some(ask.clone()),
            Some(Out::Reply { question, .. }) => {
                left.questions.retain(|open| open != question);
                left.reply = Some(question.clone());
            }
        }
        left
    }

    fn take(&mut self, event: &Event, now: u64) -> Result<(), End> {
        let is_up = matches!(self.program, Program::Up { .. });
        let in_turn = match event {
            Event::Hello(hello) if self.boot.is_none() => {
                self.boot = Some(greeted(hello)?);
                self.heard_at = now;
                true
            }
            _ if self.boot.is_none() => false,
            Event::Started(started) => self.started(started),
            Event::Gone => self.gone(),
            Event::Accepted(id) => self.accepted(id),
            Event::Later(id) => self.later(id),
            Event::Refused(refused) => self.refused(refused),
            Event::Native {
                generation,
                work,
                what,
            } => self.native(*generation, work.as_ref(), what, now),
            Event::Background(_) | Event::Woke if is_up => {
                if let Event::Background(on) = event {
                    self.background.clone_from(on);
                } else {
                    (self.woke, self.is_others) = (true, true);
                }
                if self.waits {
                    self.heard_at = now;
                }
                true
            }
            Event::Ending(why) => {
                self.end = Some(End::Said(*why));
                true
            }
            Event::Background(_)
            | Event::Woke
            | Event::Hello(_)
            | Event::Models(_)
            | Event::Status(_)
            | Event::Forgot(_)
            | Event::Updated { .. }
            // Whoever passes those on takes them before the session reads.
            | Event::Relay(_) => false,
        };
        if !in_turn {
            return Err(End::OutOfTurn);
        }
        let open = self.asks.len() + self.questions.len() + self.own.len();
        let is_within = open <= MAX_OPEN && self.questions.len() <= MAX_QUESTIONS;
        is_within.then_some(()).ok_or(End::TooMuch)
    }

    /// A start that goes on with a session is answered with that one, and
    /// any other with a new one.
    fn started(&mut self, started: &Started) -> bool {
        let (Some(Out::Start { resumes }), Program::Starting(generation)) =
            (&self.out, &self.program)
        else {
            return false;
        };
        let is_asked_for = match resumes {
            Some(session) => !started.fresh && *session == started.session,
            None => started.fresh,
        };
        if !is_asked_for {
            return false;
        }
        self.program = Program::Up {
            generation: *generation,
            work: None,
        };
        self.out = None;
        self.named.clear();
        self.waits = true;
        true
    }

    fn gone(&mut self) -> bool {
        if !matches!(self.out, Some(Out::Start { resumes: Some(_) })) {
            return false;
        }
        self.program = Program::Down;
        self.out = None;
        self.named.clear();
        true
    }

    /// Takes what is out, where it is the command `id`.
    fn answered(&mut self, id: &Id) -> Option<Out> {
        let is_it = match &self.out {
            Some(
                Out::Work { id: out, .. }
                | Out::Post { id: out, .. }
                | Out::Answer { id: out, .. }
                | Out::Reply { id: out, .. },
            ) => out == id,
            Some(Out::Start { .. }) | None => false,
        };
        is_it.then(|| self.out.take())?
    }

    fn accepted(&mut self, id: &Id) -> bool {
        match self.answered(id) {
            Some(Out::Work { work: given, .. }) => {
                if let Program::Up { work, .. } = &mut self.program {
                    *work = Some(given);
                }
                self.waits = false;
                self.woke = false;
                self.is_posted = false;
                self.turn = None;
                true
            }
            Some(Out::Post { id, answered, .. }) => {
                if !answered {
                    self.owed.push(id);
                }
                self.woke = false;
                self.is_posted = true;
                true
            }
            Some(Out::Reply { question, .. }) => {
                self.questions.remove(&question);
                true
            }
            out => out.is_some(),
        }
    }

    /// Only a post is taken later.
    fn later(&mut self, id: &Id) -> bool {
        if !matches!(self.out, Some(Out::Post { .. })) || self.answered(id).is_none() {
            return false;
        }
        let id = id.clone();
        self.later = Some(Later { id, rested: false });
        true
    }

    /// A post the program may have taken all the same is owed as one it
    /// took. Any other refusal did nothing.
    fn refused(&mut self, refused: &Refused) -> bool {
        let out = self.answered(&refused.id);
        if let Some(Out::Post { id, answered, .. }) = &out
            && refused.how == Refusal::Uncertain
            && !answered
        {
            self.owed.push(id.clone());
        }
        out.is_some()
    }

    /// Something of the program's: of the session's own generation, of the
    /// work it has or of none, and while it waits nothing but what it used.
    /// A call or a question of no work could be answered under none.
    fn native(&mut self, generation: u64, work: Option<&Id>, what: &Native, now: u64) -> bool {
        let Program::Up {
            generation: ours,
            work: given,
        } = &self.program
        else {
            return false;
        };
        if generation != *ours || (work.is_some() && work != given.as_ref()) {
            return false;
        }
        let is_usage = matches!(what, Native::Usage(_));
        if self.waits && !is_usage {
            return false;
        }
        let stands = match what {
            Native::Ask(call) => {
                self.is_others |= !self.is_posted;
                work.is_some() && self.asks.insert(call.ask.clone())
            }
            Native::Question(question) => {
                let open = self.questions.insert(question.id.clone(), question.clone());
                work.is_some() && open.is_none()
            }
            Native::Unasked(question) => {
                self.questions.remove(question);
                true
            }
            Native::Own(run) => {
                match run.phase {
                    Phase::Start => self.own.insert(run.call.clone()),
                    Phase::End => self.own.remove(&run.call),
                };
                true
            }
            Native::Idle(idle) => {
                self.idled(idle);
                true
            }
            Native::Written => {
                self.is_others = true;
                true
            }
            Native::Text(_) | Native::Said(_) | Native::Usage(_) | Native::Error(_) => true,
        };
        if !(is_usage && work.is_none()) {
            self.turn = match what {
                Native::Idle(idle) => Some(idle.stop),
                _ => None,
            };
        }
        self.heard_at = now;
        stands
    }

    /// A turn is over. What it asked its person is with it, and so is each
    /// run of the program's own tools.
    fn idled(&mut self, idle: &Idle) {
        self.is_others = false;
        self.own.clear();
        self.questions.clear();
        self.owed.retain(|id| !idle.answered.contains(id));
        if let Some(later) = &mut self.later {
            later.rested = true;
        }
        let mut crossed = false;
        if let Some(Out::Post { id, answered, .. }) = &mut self.out {
            *answered |= idle.answered.contains(id);
            crossed = !*answered;
        }
        // A post on its way may already be the program's, so nothing says
        // that it waits.
        self.waits = self.owed.is_empty() && !crossed;
    }
}

/// The boot of a driver that speaks this home's wire.
fn greeted(hello: &Hello) -> Result<Id, End> {
    match hello.version.cmp(&VERSION) {
        std::cmp::Ordering::Less => Err(End::OldDriver),
        std::cmp::Ordering::Equal => Ok(hello.boot.clone()),
        std::cmp::Ordering::Greater => Err(End::NewDriver),
    }
}

/// What a line of an `Exchange`'s driver is for whoever holds it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Told {
    /// The driver said hello: this line is written to it now.
    Write(String),
    /// The command's one answer, which may be a refusal. The process is of
    /// no more use.
    Answer(Event),
}

/// A process of a driver for one command: a listing, a status, an update or
/// the removal of a session. It starts no session, and no work writes it.
pub(crate) struct Exchange {
    command: Command,
    line: String,
    greeted: bool,
    over: bool,
}

impl Exchange {
    pub(crate) fn of(command: Command) -> Result<Self, NotWritten> {
        match command {
            Command::Models(_) | Command::Forget(_) | Command::Update(_) | Command::Status(_) => {}
            Command::Start(_)
            | Command::Work(_)
            | Command::Post(_)
            | Command::Answer(_)
            | Command::Reply(_)
            | Command::Relay(_) => return Err(NotWritten::Elsewhere),
        }
        Ok(Self {
            line: command.line().map_err(NotWritten::Unread)?,
            command,
            greeted: false,
            over: false,
        })
    }

    /// Takes one line of the driver's. Once it answered or ended, nothing
    /// more is acted on. An end with no answer after the command was written
    /// says nothing of what was done: an update or a removal may have been.
    pub(crate) fn read(&mut self, line: &[u8]) -> Result<Option<Told>, End> {
        if self.over {
            return Ok(None);
        }
        let told = self.take(line);
        self.over = !matches!(told, Ok(Told::Write(_)));
        told.map(Some)
    }

    fn take(&mut self, line: &[u8]) -> Result<Told, End> {
        match Event::read(line).map_err(End::Unread)? {
            Event::Hello(hello) if !self.greeted => {
                greeted(&hello)?;
                self.greeted = true;
                Ok(Told::Write(self.line.clone()))
            }
            Event::Ending(why) if self.greeted => Err(End::Said(why)),
            event if self.greeted && answers(&event, &self.command) => Ok(Told::Answer(event)),
            _ => Err(End::OutOfTurn),
        }
    }
}

/// Whether `event` answers `command`.
fn answers(event: &Event, command: &Command) -> bool {
    match (command, event) {
        (
            Command::Models(Query { id, .. })
            | Command::Status(Query { id, .. })
            | Command::Update(id)
            | Command::Forget(Forget { id, .. }),
            Event::Refused(refused),
        ) => refused.id == *id,
        (Command::Models(of), Event::Models(listing)) => listing.id == of.id,
        (Command::Status(of), Event::Status(status)) => status.id == of.id,
        (Command::Update(id), Event::Updated { id: of, .. }) => of == id,
        (Command::Forget(forget), Event::Forgot(forgot)) => {
            forgot.id == forget.id && forgot.session == forget.session
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use prima::json::Members;
    use serde_json::{Value, json};

    use super::super::command::{Answer, Block, Config, Post, Reply, Start, Work};
    use super::super::question::Outcome;
    use super::*;

    const WAITS: Waits = Waits {
        silence_ms: 1_000,
        running_ms: 10_000,
        rest_ms: 100,
    };

    fn id(text: &str) -> Id {
        Id::new(text).unwrap()
    }

    fn query(text: &str) -> Query {
        Query {
            id: id(text),
            keys: None,
        }
    }

    fn ids(texts: &[&str]) -> Vec<Id> {
        texts.iter().map(|text| id(text)).collect()
    }

    fn start(session: Option<&str>, pending: &[&str]) -> Command {
        Command::Start(Start {
            generation: 3,
            config: Config {
                model: None,
                effort: None,
                access: None,
            },
            session: session.map(id),
            system: None,
            pending: (!pending.is_empty()).then(|| ids(pending)),
            tools: Some(Vec::new()),
            keys: None,
        })
    }

    fn work(name: &str) -> Command {
        Command::Work(Work {
            id: id("w"),
            work: id(name),
        })
    }

    fn post(name: &str) -> Command {
        Command::Post(Post {
            id: id(name),
            work: id("trn"),
            content: vec![Block::Text("Go on.".to_owned())],
            context: None,
        })
    }

    fn answer(ask: &str) -> Command {
        Command::Answer(Answer {
            id: id("a"),
            ask: id(ask),
            content: String::new(),
            is_error: false,
        })
    }

    fn reply(question: &str, outcome: Outcome) -> Command {
        Command::Reply(Reply {
            id: id("r"),
            question: id(question),
            outcome,
        })
    }

    fn of_the_work(mut line: Value) -> Value {
        line["gen"] = json!(3);
        line["work"] = json!("trn");
        line
    }

    /// A session, and the time it is told.
    struct Held {
        session: Session,
        now: u64,
    }

    impl Held {
        /// One whose driver said hello.
        fn greeted() -> Self {
            let mut held = Self {
                session: Session::opened(0),
                now: 0,
            };
            held.says(json!({"t": "hello", "v": VERSION, "driver": "d", "boot": "b"}));
            held
        }

        /// One whose program runs at the work `trn`.
        fn at_work() -> Self {
            let mut held = Self::greeted();
            held.writes(&start(None, &[]));
            held.says(json!({"t": "started", "session": "s", "fresh": true, "held": []}));
            held.writes(&work("trn"));
            held.says(json!({"t": "accepted", "id": "w"}));
            held
        }

        fn reads(&mut self, line: Value) -> Result<Option<Event>, End> {
            self.now += 1;
            self.session.read(line.to_string().as_bytes(), self.now)
        }

        fn says(&mut self, line: Value) {
            let said = self.reads(line.clone());
            assert!(matches!(said, Ok(Some(_))), "{line}: {said:?}");
        }

        /// A native event of the work.
        fn native(&mut self, line: Value) {
            self.says(of_the_work(line));
        }

        /// How such an event ends the session.
        fn ends(&mut self, line: Value) -> End {
            self.reads(of_the_work(line)).unwrap_err()
        }

        fn idles(&mut self, answered: &[&str]) {
            self.native(json!({"t": "idle", "answered": answered, "stop": "end_turn"}));
        }

        fn writes(&mut self, command: &Command) {
            self.now += 1;
            let line = self.session.write(command, self.now);
            assert!(line.is_ok(), "{command:?}: {line:?}");
        }

        fn refuses(&mut self, command: &Command) -> NotWritten {
            self.session.write(command, self.now).unwrap_err()
        }

        /// Writes a post and has it taken.
        fn posts(&mut self, name: &str) {
            self.writes(&post(name));
            self.says(json!({"t": "accepted", "id": name}));
        }

        fn breaks(mut self, line: Value) -> End {
            let end = self.reads(line.clone()).expect_err(&line.to_string());
            assert_eq!(self.session.exited(), end);
            // Nothing after it is acted on, and nothing more is written.
            let hello = json!({"t": "hello", "v": 1, "driver": "d", "boot": "b"});
            assert_eq!(self.reads(hello), Ok(None));
            assert_eq!(self.refuses(&post("late")), NotWritten::Over);
            assert_eq!(self.session.overdue_at(&WAITS), None);
            end
        }
    }

    #[test]
    fn a_driver_of_another_wire_is_never_written_to() {
        let hello = |v: u64| json!({"t": "hello", "v": v, "driver": "d", "boot": "b"});
        for (version, end) in [(VERSION - 1, End::OldDriver), (VERSION + 1, End::NewDriver)] {
            let fresh = || Held {
                session: Session::opened(0),
                now: 0,
            };
            assert_eq!(fresh().refuses(&start(None, &[])), NotWritten::Busy);
            assert_eq!(fresh().breaks(hello(version)), end);
        }
        // It speaks first, once, and its hello before anything else.
        assert_eq!(Held::greeted().breaks(hello(VERSION)), End::OutOfTurn);
        let mut early = Session::opened(0);
        let ending = json!({"t": "ending", "why": "unrunnable"}).to_string();
        assert_eq!(early.read(ending.as_bytes(), 0), Err(End::OutOfTurn));
    }

    #[test]
    fn a_turn_goes_from_its_start_to_its_idle() {
        let mut held = Held::greeted();
        assert_eq!(held.session.boot(), Some(&id("b")));
        for early in [work("trn"), post("p"), answer("k")] {
            assert_eq!(held.refuses(&early), NotWritten::NotStarted);
        }
        held.writes(&start(None, &[]));
        assert_eq!(held.refuses(&start(None, &[])), NotWritten::Busy);
        held.says(json!({"t": "started", "session": "s", "fresh": true, "held": []}));
        assert_eq!(held.refuses(&start(None, &[])), NotWritten::Running);
        // A post is of a work, and of the one the program has.
        assert_eq!(held.refuses(&post("p")), NotWritten::NotThisWork);
        held.writes(&work("trn"));
        held.says(json!({"t": "accepted", "id": "w"}));
        assert_eq!(held.refuses(&work("other")), NotWritten::AtWork);
        held.posts("p1");
        assert_eq!(held.refuses(&post("p1")), NotWritten::Twice);
        held.posts("p2");
        held.native(json!({"t": "said", "message": "m", "text": "One."}));
        assert_eq!(held.session.over(), None);
        held.idles(&["p1"]);
        // One post is still owed.
        assert_eq!(held.session.over(), None);
        held.idles(&["p2"]);
        assert_eq!(held.session.over(), Some(Stop::EndTurn));
        assert_eq!(held.session.left(), Left::default());
        // It waits, and goes on with the next work.
        held.says(json!({"t": "background", "on": ["npm run dev"]}));
        assert_eq!(held.session.background(), ids(&["npm run dev"]));
        held.says(json!({"t": "woke"}));
        assert!(held.session.woke());
        held.writes(&work("next"));
        held.says(json!({"t": "accepted", "id": "w"}));
        assert!(!held.session.woke());
        assert_eq!(held.session.over(), None);
    }

    /// What a program has open is held until it ends, so there is only so
    /// much of it, whichever it is of.
    #[test]
    fn a_program_has_only_so_much_open_at_once() {
        let runs = |at: usize, phase: &str| {
            json!({"t": "own", "call": format!("c{at}"), "name": "Bash", "kind": "run",
                "phase": phase})
        };
        let asks = |at: usize| json!({"t": "ask", "ask": format!("k{at}"), "name": "files", "arguments": {}});
        let questions = |at: usize| {
            let mut form = form();
            form["question"] = format!("q{at}").into();
            form
        };
        // What is ended is open no more, however much there was of it.
        let mut held = Held::at_work();
        held.posts("p");
        for at in 0..2 * MAX_OPEN {
            held.native(runs(at, "start"));
            held.native(runs(at, "end"));
        }
        for at in 0..MAX_OPEN {
            held.native(runs(at, "start"));
        }
        assert_eq!(held.ends(asks(0)), End::TooMuch);

        let mut held = Held::at_work();
        held.posts("p");
        (0..MAX_OPEN).for_each(|at| held.native(asks(at)));
        assert_eq!(held.ends(asks(MAX_OPEN)), End::TooMuch);

        let mut held = Held::at_work();
        held.posts("p");
        (0..MAX_QUESTIONS).for_each(|at| held.native(questions(at)));
        assert_eq!(held.ends(questions(MAX_QUESTIONS)), End::TooMuch);
        assert_eq!(End::TooMuch.word(), "too_large");
    }

    /// What a program that waits says is what it used and what it goes on
    /// with. Anything else is of no work, and ends the session.
    #[test]
    fn a_program_that_waits_says_nothing_of_a_work() {
        let text = json!({"t": "text", "gen": 3, "message": "m", "delta": "x"});
        let mut started = Held::greeted();
        started.writes(&start(None, &[]));
        started.says(json!({"t": "started", "session": "s", "fresh": true, "held": []}));
        assert_eq!(started.breaks(text.clone()), End::OutOfTurn);
        let waiting = || {
            let mut held = Held::at_work();
            held.posts("p");
            held.idles(&["p"]);
            held
        };
        assert_eq!(waiting().breaks(text.clone()), End::OutOfTurn);
        let mut held = waiting();
        held.says(json!({"t": "usage", "gen": 3, "total": "th", "accounting": "unavailable"}));
        assert_eq!(held.session.over(), Some(Stop::EndTurn));
        // A post of the same work that crosses the idle takes it on again.
        held.writes(&post("p2"));
        held.says(text);
    }

    /// A post written as the turn ended is not known to be the program's
    /// yet, whichever of the two the driver met first.
    #[test]
    fn an_idle_that_crosses_a_post_says_nothing_of_it() {
        let said = json!({"t": "said", "message": "m", "text": "Two."});
        let mut held = Held::at_work();
        held.posts("p1");
        held.writes(&post("p2"));
        held.idles(&["p1"]);
        held.native(said.clone());
        assert_eq!(held.session.left().pending, ids(&["p2"]));
        held.says(json!({"t": "accepted", "id": "p2"}));
        assert_eq!(held.session.left().pending, ids(&["p2"]));
        held.idles(&["p2"]);
        assert_eq!(held.session.over(), Some(Stop::EndTurn));
        // One an idle names before it is said taken is answered.
        let mut held = Held::at_work();
        held.writes(&post("p"));
        held.idles(&["p"]);
        assert_eq!(held.session.left(), Left::default());
        held.says(json!({"t": "accepted", "id": "p"}));
        assert_eq!(held.session.over(), Some(Stop::EndTurn));
    }

    #[test]
    fn a_post_taken_later_is_written_again_before_any_other_once_the_turn_is_over() {
        let later = |name: &str| json!({"t": "later", "id": name});
        let mut held = Held::at_work();
        held.posts("p1");
        held.writes(&post("p2"));
        held.says(later("p2"));
        assert_eq!(held.refuses(&post("p3")), NotWritten::Behind);
        assert_eq!(held.session.again(), None);
        assert_eq!(held.refuses(&post("p2")), NotWritten::Behind);
        assert_eq!(held.session.left().unwritten, Some(id("p2")));
        assert_eq!(held.session.left().pending, ids(&["p1"]));
        held.idles(&["p1"]);
        // It is still the home's, so the work is not over.
        assert_eq!(held.session.over(), None);
        assert_eq!(held.session.again(), Some(&id("p2")));
        assert_eq!(held.refuses(&post("p3")), NotWritten::Behind);
        held.writes(&post("p2"));
        assert_eq!(held.session.again(), None);
        // Later again, it waits again for another turn to end.
        held.says(later("p2"));
        assert_eq!(held.session.again(), None);
        held.native(json!({"t": "idle", "answered": [], "stop": "end_turn"}));
        held.posts("p2");
        held.posts("p3");
        held.idles(&["p2", "p3"]);
        assert_eq!(held.session.over(), Some(Stop::EndTurn));
        // Nothing but a post is taken later.
        let mut held = Held::at_work();
        held.native(json!({"t": "ask", "ask": "k", "name": "files", "arguments": {}}));
        held.writes(&answer("k"));
        assert_eq!(held.breaks(later("a")), End::OutOfTurn);
    }

    #[test]
    fn a_call_is_answered_once_and_only_while_it_is_open() {
        let ask = json!({"t": "ask", "ask": "k", "name": "files", "arguments": {}});
        let mut held = Held::at_work();
        held.posts("p");
        assert_eq!(held.refuses(&answer("k")), NotWritten::NotThisWork);
        held.native(ask.clone());
        assert_eq!(held.session.left().asks, ids(&["k"]));
        held.writes(&answer("k"));
        let left = held.session.left();
        assert_eq!((left.answer, left.asks), (Some(id("k")), vec![]));
        held.says(json!({"t": "accepted", "id": "a"}));
        assert_eq!(held.session.left().answer, None);
        assert_eq!(held.refuses(&answer("k")), NotWritten::NotThisWork);
        // One of no work, or open already, could be answered under none.
        for (open, work) in [(false, None), (true, Some("trn")), (false, Some("other"))] {
            let mut held = Held::at_work();
            if open {
                held.native(ask.clone());
            }
            let mut line = ask.clone();
            line["gen"] = json!(3);
            if let Some(work) = work {
                line["work"] = json!(work);
            }
            assert_eq!(held.breaks(line), End::OutOfTurn);
        }
    }

    fn form() -> Value {
        json!({"t": "question", "question": "q", "kind": "form", "decline": false, "form": {
            "fields": [
                {"name": "n", "title": "How many?", "type": "integer", "required": true,
                 "minimum": 1, "maximum": 3},
                {"name": "color", "title": "Which?", "type": "enum",
                 "options": [{"value": "red", "label": "Red"}]},
            ],
        }})
    }

    fn values(line: Value) -> Outcome {
        let read = prima::json::read(line.to_string().as_bytes()).unwrap();
        Outcome::Submitted(read.as_object().unwrap().clone())
    }

    #[test]
    fn a_question_is_replied_to_once_with_an_answer_it_takes() {
        let mut held = Held::at_work();
        held.posts("p");
        held.native(form());
        for (outcome, unfit) in [
            (Outcome::Declined, Unfit::NotOffered),
            (Outcome::Chosen(id("red")), Unfit::NotOffered),
            (values(json!({"n": 4})), Unfit::Field(id("n"))),
            (
                values(json!({"n": 1, "color": "blue"})),
                Unfit::Field(id("color")),
            ),
            (values(json!({"color": "red"})), Unfit::Field(id("n"))),
            (values(json!({"n": 1, "size": "s"})), Unfit::NotOffered),
        ] {
            assert_eq!(held.refuses(&reply("q", outcome)), NotWritten::Unfit(unfit));
        }
        let fits = reply("q", values(json!({"n": 3, "color": "red"})));
        held.writes(&fits);
        assert_eq!(held.session.left().reply, Some(id("q")));
        held.says(json!({"t": "accepted", "id": "r"}));
        assert_eq!(held.refuses(&fits), NotWritten::NotThisWork);
        // One the program no longer waits on takes none, and neither does
        // one whose turn is over.
        for ends in [
            json!({"t": "unasked", "question": "q"}),
            json!({"t": "idle", "answered": [], "stop": "cancelled"}),
        ] {
            let mut held = Held::at_work();
            held.native(form());
            assert_eq!(held.session.left().questions, ids(&["q"]));
            held.native(ends);
            assert_eq!(held.refuses(&fits), NotWritten::NotThisWork);
        }
    }

    #[test]
    fn a_resumed_session_says_which_posts_it_holds_and_the_rest_are_uncertain() {
        let mut held = Held::greeted();
        held.writes(&start(Some("s"), &["p1", "p2"]));
        // Until it is answered nobody knows of any.
        assert_eq!(held.session.left().pending, ids(&["p1", "p2"]));
        let line = json!({"t": "started", "session": "s", "fresh": false, "held": ["p2", "x"]});
        let Ok(Some(Event::Started(started))) = held.reads(line) else {
            panic!("it started");
        };
        let resumed = started.resumed(&ids(&["p1", "p2"]));
        assert_eq!(resumed.held, ids(&["p2"]));
        assert_eq!(resumed.uncertain, ids(&["p1"]));
        assert_eq!(held.session.left(), Left::default());

        // One that is gone holds none, and a new session is started.
        let mut held = Held::greeted();
        held.writes(&start(Some("s"), &["p1"]));
        held.says(json!({"t": "gone"}));
        assert_eq!(held.session.left(), Left::default());
        held.writes(&start(None, &[]));
        // Only the program's own word of a session it was asked for is one.
        assert_eq!(held.breaks(json!({"t": "gone"})), End::OutOfTurn);
        // One by another name is another session, whatever it says of itself.
        for (session, named, fresh) in [
            (Some("s"), "s", true),
            (Some("s"), "other", false),
            (None, "s", false),
        ] {
            let mut held = Held::greeted();
            held.writes(&start(session, &[]));
            let line = json!({"t": "started", "session": named, "fresh": fresh, "held": []});
            assert_eq!(held.breaks(line), End::OutOfTurn, "{named}");
        }
    }

    /// Whatever was on its way when the session broke is what nobody knows
    /// of, unless surely nothing of it was sent.
    #[test]
    fn what_was_out_when_a_session_broke_is_uncertain_unless_it_was_never_sent() {
        let mut held = Held::at_work();
        held.posts("p1");
        held.writes(&post("p2"));
        assert_eq!(held.session.left().pending, ids(&["p1", "p2"]));
        held.session.unsent();
        let left = held.session.left();
        assert_eq!(
            (left.pending, left.unwritten),
            (ids(&["p1"]), Some(id("p2")))
        );

        // One the program may have taken all the same is owed; one it did
        // not take is nobody's.
        for (why, pending) in [(Some("uncertain"), ids(&["p"])), (None, vec![])] {
            let mut held = Held::at_work();
            held.writes(&post("p"));
            let mut refused = json!({"t": "refused", "id": "p", "reason": "No."});
            if let Some(why) = why {
                refused["why"] = json!(why);
            }
            held.says(refused);
            assert_eq!(held.session.left().pending, pending);
        }

        let mut held = Held::at_work();
        held.native(json!({"t": "ask", "ask": "k", "name": "files", "arguments": {}}));
        held.native(form());
        for (command, name) in [
            (answer("k"), "k"),
            (reply("q", values(json!({"n": 1}))), "q"),
        ] {
            held.writes(&command);
            held.session.unsent();
            let left = held.session.left();
            assert_eq!((left.answer, left.reply), (None, None));
            assert!([left.asks, left.questions].concat().contains(&id(name)));
        }

        let mut held = Held::greeted();
        held.writes(&start(None, &[]));
        held.session.unsent();
        held.writes(&start(None, &[]));
    }

    #[test]
    fn a_line_out_of_turn_ends_the_session() {
        for line in [
            json!({"t": "accepted", "id": "p"}),
            json!({"t": "refused", "id": "w", "reason": "No."}),
            json!({"t": "started", "session": "s", "fresh": true, "held": []}),
            json!({"t": "text", "gen": 2, "work": "trn", "message": "m", "delta": "x"}),
            json!({"t": "text", "gen": 3, "work": "other", "message": "m", "delta": "x"}),
            json!({"t": "models", "id": "m", "models": [], "access": []}),
            json!({"t": "forgot", "id": "f", "session": "s"}),
        ] {
            assert_eq!(Held::at_work().breaks(line), End::OutOfTurn);
        }
        for line in [json!({"t": "woke"}), json!({"t": "background", "on": []})] {
            assert_eq!(Held::greeted().breaks(line), End::OutOfTurn);
        }
        let unread = Held::at_work().breaks(json!({"t": "accepted", "id": ""}));
        assert_eq!(
            (unread, unread.word()),
            (End::Unread(Unread::Unreadable), "unreadable")
        );
        let unknown = Held::at_work().breaks(json!({"t": "shell", "cmd": "ls"}));
        assert_eq!(
            (unknown, unknown.word()),
            (End::Unread(Unread::Unknown), "unknown")
        );
    }

    /// The first ending a driver says is how the session ended. Nothing
    /// after it changes that.
    #[test]
    fn a_session_ends_as_its_driver_says_or_as_its_process_did() {
        for why in Ending::ALL {
            let mut held = Held::at_work();
            held.posts("p");
            held.says(json!({"t": "ending", "why": why.word()}));
            assert_eq!(
                held.reads(json!({"t": "ending", "why": "broken"})),
                Ok(None)
            );
            let end = held.session.exited();
            assert_eq!((end, end.word()), (End::Said(*why), why.word()));
            assert_eq!(held.session.left().pending, ids(&["p"]));
            assert_eq!(held.refuses(&post("p2")), NotWritten::Over);
            assert_eq!(held.session.over(), None);
        }
        assert_eq!(Held::at_work().session.exited(), End::Exited);
        let mut lost = Held::at_work();
        lost.session.dropped();
        assert_eq!(lost.session.exited(), End::Dropped);
        assert_eq!(lost.refuses(&post("p")), NotWritten::Over);
        assert_eq!(End::Exited.word(), "exited");
        let ours = [End::OutOfTurn, End::Dropped, End::OldDriver, End::NewDriver];
        assert!(ours.iter().all(|end| Ending::of(end.word()).is_none()));
    }

    #[test]
    fn a_command_no_driver_reads_and_one_of_another_session_are_not_written() {
        let mut held = Held::at_work();
        let long = Command::Post(Post {
            id: id("p"),
            work: id("trn"),
            content: vec![Block::Text("x".repeat(super::super::MAX_LINE_BYTES))],
            context: None,
        });
        let too_large = NotWritten::Unread(Unread::TooLarge);
        assert_eq!(held.refuses(&long), too_large);
        for command in [
            Command::Models(query("m")),
            Command::Status(query("s")),
            Command::Update(id("u")),
        ] {
            assert_eq!(held.refuses(&command), NotWritten::Elsewhere);
        }
        // Nothing was written, so the next is.
        held.posts("p");
        assert_eq!(Exchange::of(post("p")).err(), Some(NotWritten::Elsewhere));
    }

    #[test]
    fn silence_is_measured_from_the_last_thing_heard_and_not_while_the_home_owes_a_word() {
        let mut held = Held::greeted();
        let overdue = |held: &Held| held.session.overdue_at(&WAITS);
        // A start is given its time once, whatever its driver says.
        held.writes(&start(None, &[]));
        held.says(json!({"t": "started", "session": "s", "fresh": true, "held": []}));
        held.writes(&work("trn"));
        assert_eq!(overdue(&held), Some(1_000));
        held.now = 500;
        held.says(json!({"t": "accepted", "id": "w"}));
        held.posts("p");
        held.native(json!({"t": "text", "message": "m", "delta": "x"}));
        assert_eq!(overdue(&held), Some(held.now + 1_000));
        let run = |phase: &str| json!({"t": "own", "call": "c", "name": "Bash", "kind": "run", "phase": phase});
        held.native(run("start"));
        assert_eq!(overdue(&held), Some(held.now + 10_000));
        held.native(run("end"));
        assert_eq!(overdue(&held), Some(held.now + 1_000));
        held.native(json!({"t": "ask", "ask": "k", "name": "files", "arguments": {}}));
        assert_eq!(overdue(&held), None);
        held.writes(&answer("k"));
        assert_eq!(overdue(&held), Some(held.now + 1_000));
        held.says(json!({"t": "accepted", "id": "a"}));
        held.idles(&["p"]);
        let idle = held.now;
        assert_eq!(overdue(&held), Some(idle + 100));
        held.says(json!({"t": "background", "on": ["make"]}));
        assert_eq!(overdue(&held), Some(held.now + 10_000));
        held.says(json!({"t": "background", "on": []}));
        assert_eq!(overdue(&held), Some(held.now + 100));
    }

    #[test]
    fn a_program_question_keeps_its_silence_deadline() {
        let mut held = Held::at_work();
        held.posts("p");
        held.native(json!({"t": "ask", "ask": "k", "name": "files", "arguments": {}}));
        assert_eq!(held.session.overdue_at(&WAITS), None);
        held.native(form());
        assert_eq!(
            held.session.overdue_at(&WAITS),
            Some(held.now + WAITS.silence_ms)
        );
        held.native(json!({"t": "unasked", "question": "q"}));
        assert_eq!(held.session.overdue_at(&WAITS), None);
    }

    #[test]
    fn a_command_of_its_own_is_written_once_the_driver_said_hello_and_answered_once() {
        let hello = json!({"t": "hello", "v": VERSION, "driver": "d", "boot": "b"});
        let asked = |command: Command| {
            let mut exchange = Exchange::of(command).unwrap();
            let line = exchange.read(hello.to_string().as_bytes());
            assert!(matches!(line, Ok(Some(Told::Write(_)))), "{line:?}");
            exchange
        };
        let forget = || {
            Command::Forget(Forget {
                id: id("c"),
                session: id("s"),
            })
        };
        let refused = json!({"t": "refused", "id": "c", "reason": "No."});
        for (command, answer) in [
            (
                Command::Models(query("c")),
                json!({"t": "models", "id": "c", "models": [], "access": []}),
            ),
            (
                Command::Status(query("c")),
                json!({"t": "status", "id": "c", "program": "missing", "offers": ["install"]}),
            ),
            (
                Command::Update(id("c")),
                json!({"t": "updated", "id": "c", "change": "installed", "after": "1.2.3"}),
            ),
            (forget(), json!({"t": "forgot", "id": "c", "session": "s"})),
        ] {
            for answer in [&answer, &refused] {
                let mut exchange = asked(command.clone());
                let told = exchange.read(answer.to_string().as_bytes());
                assert!(
                    matches!(told, Ok(Some(Told::Answer(_)))),
                    "{answer}: {told:?}"
                );
                assert_eq!(exchange.read(answer.to_string().as_bytes()), Ok(None));
            }
            let mut other = answer.clone();
            other["id"] = json!("other");
            for line in [
                other,
                json!({"t": "accepted", "id": "c"}),
                json!({"t": "forgot", "id": "c", "session": "another"}),
                hello.clone(),
            ] {
                let told = asked(command.clone()).read(line.to_string().as_bytes());
                assert_eq!(told, Err(End::OutOfTurn), "{line}");
            }
            let ending = json!({"t": "ending", "why": "unrunnable"}).to_string();
            let told = asked(command).read(ending.as_bytes());
            assert_eq!(told, Err(End::Said(Ending::Unrunnable)));
        }
        let mut old = Exchange::of(forget()).unwrap();
        let hello = json!({"t": "hello", "v": 1, "driver": "d", "boot": "b"}).to_string();
        assert_eq!(old.read(hello.as_bytes()), Err(End::OldDriver));
        assert_eq!(old.read(hello.as_bytes()), Ok(None));
    }

    /// The reply's values are the person's, and one can be a secret.
    #[test]
    fn no_reply_prints_what_it_says() {
        let secret = [("token".to_owned(), prima::json::Value::from("SAMPLE-ONLY"))];
        let reply = reply("q", Outcome::Submitted(Members::from(secret)));
        assert_eq!(format!("{reply:?}"), "the command reply");
    }
}
