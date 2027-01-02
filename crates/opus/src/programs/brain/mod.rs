// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program as what a person's Aqua thinks with: one process of its driver
//! for a thread, held by one turn at a time.
//!
//! A turn opens the brain of its thread, or goes on with the one an earlier
//! turn left to rest. It says to it what its person and others wrote, and
//! hears what the program says until that is done. A tool the program calls
//! is handed to whoever has the turn, who makes the call through the Gate:
//! nothing of it is done here.
//!
//! What a brain has when it breaks is told as it is known (`BrainLeft`). A
//! post the program may have is never said to it again by itself, and one it
//! surely was not given waits.

mod asks;
mod mind;
mod rests;
mod size;
mod words;

use std::sync::atomic::Ordering;

use prima::{Class, Reason, Refusal, ScopeSet, TurnId};
use sanctum::{Caller, Execution, TurnClaim};

pub(super) use asks::Asking;
pub(super) use rests::Rests;
pub use words::*;

use self::mind::{Came, Mind, invalid};
use super::held::{Holds, Live, lock};
use super::rows::{self, Program};
use super::sessions::{Does, Enter, TOO_MANY, Wants, over};
use super::{BROKEN, NO_PROGRAM, ProgramUser, Programs};
use crate::Opus;
use crate::core::program::Driver;
use crate::core::session::Over;
use crate::locus::brain::command::{Answer, Command, Post, Reply, Start, Tool, Work};
use crate::locus::brain::event::{Ending, Event};
use crate::locus::brain::value::Id;
use crate::ops::program::Way;

pub(super) const NO_BRAIN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_no_brain"),
    "Aqua can't use this program.",
);
const OUTDATED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_outdated"),
    "This version of the program is too old. Update it.",
);
/// Its file is not there, for the most part. What else keeps it from being
/// made is no more its person's to wait for.
const UNRUNNABLE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_unrunnable"),
    "The program isn't installed, or can't be started here. Install it.",
);
const NOT_BEGUN: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("brain_not_begun"),
    "The program didn't accept the work it was given.",
);
const UNFIT: Refusal = invalid(
    "brain_words_unfit",
    "The program can't read this: it doesn't support a name or a type of file in it.",
);
const TOOLS_TOO_LONG: Refusal = invalid(
    "brain_tools_too_large",
    "The description of a tool is longer than the program supports.",
);

/// A turn cannot provide the input or permission its program asks for.
pub const PROGRAM_PERMISSION_DENIED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("program_permission_denied"),
    "The program asked for input or permission that it can't get while it answers.",
);

/// The refusal of whatever is asked of a driver that ended so. It looks at its
/// program before it does anything with that.
fn gone(ended: Option<&Over>) -> Refusal {
    let [outdated, unrunnable] =
        [Ending::Outdated, Ending::Unrunnable].map(|it| Over::driver(it.word()));
    match ended {
        Some(ended) if *ended == outdated => OUTDATED,
        Some(ended) if *ended == unrunnable => UNRUNNABLE,
        ended => over(ended),
    }
}

/// The generation a driver is told each start is of. A process holds one
/// program, so it has no other.
const GENERATION: u64 = 1;

/// Whether a program of `driver` takes `tools` whole.
fn fits(driver: &Driver, tools: &[Tool]) -> bool {
    let is_short = |tool: &Tool| {
        let units = tool.description.encode_utf16().count();
        driver.max_description.is_none_or(|most| units <= most)
    };
    tools.iter().all(is_short)
}

/// The word of each driver whose program does not take `tools` whole.
#[cfg(feature = "testkit")]
pub(crate) fn takes_not(tools: &[BrainTool]) -> Vec<&'static str> {
    let tools = words::tools(tools).unwrap();
    let takes_not = Driver::ALL.iter().filter(|it| !fits(it, &tools));
    takes_not.map(|it| it.word).collect()
}

/// The brain of a thread, held by its turn. Whoever lets go of it otherwise
/// than by `rest` ends it.
pub struct Brain {
    opus: Opus,
    mind: Mind,
    enter: Enter,
    turn: Id,
    began: BrainBegan,
    /// Whether its end was told.
    is_told: bool,
}

/// It alone: it holds what people and programs say.
impl std::fmt::Debug for Brain {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the brain of {}", self.mind.thread)
    }
}

impl Programs<'_> {
    /// Opens the brain `start` says for `turn`, or goes on with it where it
    /// rests as it was started: with the same settings and tools, on the
    /// session `start` goes on with, with its person's packs and credentials
    /// as they are now, and with nothing done to the program since at its
    /// terminal, or by its updating or forgetting. An account that was renewed
    /// since, or whose token has run out, is as it was for one that is at
    /// something. Any other of the thread's is ended.
    ///
    /// The program is given nothing to answer yet. Where its driver ended,
    /// the refusal says why, and nothing is known that was not before.
    pub async fn brain(&self, turn: &TurnClaim, start: BrainStart) -> Result<Brain, Refusal> {
        let Some(Execution::Turn { turn: step, .. }) = Caller::Turn(*turn).execution() else {
            return Err(BROKEN);
        };
        let ProgramUser {
            enter,
            person,
            standing,
        } = self.of_turn(turn)?;
        let (opus, turn) = (self.opus, step);
        let tools = start.offers().ok_or(UNFIT)?;
        let program = opus.thinks(&start.program, &enter).await?;
        let driver = Driver::of(&program.definition.command).ok_or(NO_BRAIN)?;
        if !fits(&driver, &tools) {
            return Err(TOOLS_TOO_LONG);
        }
        let rests = &opus.held.rests;
        if let Some(mind) = rests.takes(&program.server, start.thread).await {
            let goes_on = mind.live.over().is_none()
                && mind.live.epoch == program.epoch
                && mind.standing == standing
                && mind.is_at_rest()
                && mind.start.serves(&start)
                && mind.is_as_begun(opus)
                && opus.has_the_same_packs(&mind.live).await;
            if !goes_on {
                mind.ends(opus, Over::CLOSED).await;
            } else if let Some(brain) = opus.goes_on(mind, turn, &enter).await {
                return Ok(brain);
            }
        }
        // Another turn's that it did not let go of.
        let key = start.thread.to_string();
        if let Some(live) = opus.held.of_key(&program.server, &key) {
            opus.ends(&live, Over::CLOSED).await;
        }
        // Whatever is done to the program from here on may change what this
        // begins with.
        let mark = opus.held.mark(&program.server);
        let wants = || Wants {
            program: start.program.clone(),
            way: Way::Brain,
            key: Some(key.clone()),
            argv: Vec::new(),
            size: None,
            call_key: None,
            person,
            standing,
            does: Does::Work,
        };
        let live = opus.finds_room(&program.server, wants, &enter).await?;
        let mut mind = Mind::new(live, standing, start, tools, mark);
        let began = opus.begins(&mut mind, &enter).await;
        let began = match began {
            Ok(began) => began,
            Err(why) => {
                mind.ends(opus, Over::CLOSED).await;
                return Err(why);
            }
        };
        opus.works(mind, turn, &enter, began).await
    }
}

impl Opus {
    /// Opens a session of the program `server`, as `wants` says. One that is at
    /// nothing makes room for one at work.
    async fn finds_room(
        &self,
        server: &str,
        wants: impl Fn() -> Wants,
        enter: &Enter,
    ) -> Result<Holds, Refusal> {
        loop {
            let opened = self.opens(wants(), enter.clone()).await;
            let why = match opened.map_err(Refusal::from) {
                Ok(live) => return Ok(live),
                Err(why) => why,
            };
            let is_its = |live: &Live| live.server == server;
            if why.reason != TOO_MANY.reason || !self.held.rests.gives_way(self, is_its).await {
                return Err(why);
            }
        }
    }

    /// The program `name` of whoever `enter`s their rows, if it is one that
    /// is used as a brain.
    async fn thinks(&self, name: &str, enter: &Enter) -> Result<Program, Refusal> {
        let (enter, name) = (enter.clone(), name.to_owned());
        let store = self.sanctum.store();
        let found = store.write(arca::Lane::Normal, move |tx| {
            let program = rows::program(&tx.athanor(&enter(tx)?), &name)?;
            program.ok_or(NO_PROGRAM)
        });
        let program = found.await?;
        (program.way == Some(Way::Brain))
            .then_some(program)
            .ok_or(NO_BRAIN)
    }

    /// Has `turn` go on with a brain that rests. None where nobody may, or it
    /// turns out to have ended: it is over then, and nothing was said to it
    /// that another is not told.
    async fn goes_on(&self, mut mind: Mind, turn: TurnId, enter: &Enter) -> Option<Brain> {
        let began = mind.began.clone()?;
        let (by, is_busy) = (mind.generation, mind.is_busy());
        let taken = self.takes_over(&mind.live, by, is_busy, enter.clone());
        let Ok(generation) = taken.await else {
            let ended = if mind.live.is_outdated.load(Ordering::Relaxed) {
                Over::RENEWED
            } else {
                Over::CLOSED
            };
            mind.ends(self, ended).await;
            return None;
        };
        mind.generation = generation;
        self.works(mind, turn, enter, began.again()).await.ok()
    }

    /// Starts the program, once its driver said hello: on the session it had,
    /// or on a new one where the program says that that is gone.
    async fn begins(&self, mind: &mut Mind, enter: &Enter) -> Result<BrainBegan, Refusal> {
        let gone = |mind: &Mind| gone(mind.live.over());
        while !mind.is_greeted() {
            if let Came::Over = mind.hears(self).await {
                return Err(gone(mind));
            }
        }
        let goes_on = mind.start.goes_on.take();
        let (mut session, pending) = match &goes_on {
            Some(of) => {
                let pending = words::ids(&of.pending).ok_or(UNFIT)?;
                (Some(words::id(&of.name).ok_or(UNFIT)?), pending)
            }
            None => (None, Vec::new()),
        };
        loop {
            let resumes = session.is_some() && !pending.is_empty();
            let command = Command::Start(Start {
                generation: GENERATION,
                config: mind.start.config(),
                session: session.take(),
                system: mind.start.instructions.clone(),
                pending: resumes.then(|| pending.clone()),
                tools: Some(mind.tools.clone()),
                keys: words::providers(&mind.live.asks),
            });
            mind.begins();
            mind.writes(self, &command, enter).await?;
            loop {
                match mind.hears(self).await {
                    Came::Event(Event::Started(started)) => {
                        let began = BrainBegan::of(&started, &pending, mind.live.unheard);
                        mind.start.goes_on = Some(BrainSession {
                            name: began.session.clone(),
                            pending: Vec::new(),
                        });
                        mind.began = Some(began.clone());
                        return Ok(began);
                    }
                    Came::Event(Event::Gone) => break,
                    Came::Event(event) => mind.keeps(self, event).await,
                    Came::Answered(..) => {}
                    Came::Over => return Err(gone(mind)),
                }
            }
        }
    }

    /// Gives the program the work of `turn`.
    async fn works(
        &self,
        mut mind: Mind,
        turn: TurnId,
        enter: &Enter,
        began: BrainBegan,
    ) -> Result<Brain, Refusal> {
        let turn = words::id(&turn.to_string()).ok_or(BROKEN)?;
        let given = async {
            let work = Command::Work(Work {
                id: mind.names()?,
                work: turn.clone(),
            });
            mind.writes(self, &work, enter).await?;
            match mind.answered(self).await? {
                Some((_, BrainPosted::Taken)) => Ok(()),
                _ => Err(NOT_BEGUN),
            }
        };
        if let Err(why) = given.await {
            mind.ends(self, Over::CLOSED).await;
            return Err(why);
        }
        Ok(Brain {
            opus: self.clone(),
            mind,
            enter: enter.clone(),
            turn,
            began,
            is_told: false,
        })
    }
}

impl Brain {
    /// How it began for this turn.
    pub fn began(&self) -> &BrainBegan {
        &self.began
    }

    /// What it was given that nobody told it here was written from: the scrolls
    /// its person uses. Whoever hears it has read that.
    pub fn drew_on(&self) -> ScopeSet {
        let given = lock(&self.mind.live.packs);
        given
            .as_ref()
            .map(|it| it.drew_on.clone())
            .unwrap_or_default()
    }

    /// Says `post` to the program, and answers what became of it. Whatever
    /// the program says meanwhile is there for `next`.
    ///
    /// Of one whose answer is a refusal of class `uncertain`, and of any that
    /// is not heard of to its end, nobody knows whether the program has it.
    pub async fn post(&mut self, post: BrainPost) -> Result<BrainPosted, Refusal> {
        let context = words::blocks(&post.context).ok_or(UNFIT)?;
        let post = Post {
            id: words::id(&post.id).ok_or(UNFIT)?,
            work: self.turn.clone(),
            content: words::blocks(&post.content).ok_or(UNFIT)?,
            context: (!context.is_empty()).then_some(context),
        };
        self.mind.posts(&self.opus, post, &self.enter).await
    }

    /// Tells the program what came of its call `call`, once.
    pub async fn answer(
        &mut self,
        call: &str,
        content: String,
        is_error: bool,
    ) -> Result<BrainPosted, Refusal> {
        let command = Command::Answer(Answer {
            id: self.mind.names()?,
            ask: words::id(call).ok_or(UNFIT)?,
            content,
            is_error,
        });
        self.tells(command).await
    }

    /// Tells the program the answer to its question `question`, once.
    pub async fn reply(
        &mut self,
        question: &str,
        reply: &BrainReply,
    ) -> Result<BrainReplied, Refusal> {
        let question = words::id(question).ok_or(UNFIT)?;
        if !self.mind.question_is_open(&question) {
            return Ok(BrainReplied::Withdrawn);
        }
        let command = Command::Reply(Reply {
            id: self.mind.names()?,
            question: question.clone(),
            outcome: reply.outcome().ok_or(UNFIT)?,
        });
        match self.tells(command).await {
            Ok(BrainPosted::Taken) => Ok(BrainReplied::Taken),
            Ok(_) if self.mind.take_refused_question(&question) => Ok(BrainReplied::Refused),
            Ok(_) => Ok(BrainReplied::Withdrawn),
            Err(_) if self.mind.over().is_none() && !self.mind.question_is_open(&question) => {
                Ok(BrainReplied::Withdrawn)
            }
            Err(why) => Err(why),
        }
    }

    /// Whether the program still waits on a question it carried.
    pub fn question_is_open(&self, question: &str) -> bool {
        words::id(question).is_some_and(|id| self.mind.question_is_open(&id))
    }

    async fn tells(&mut self, command: Command) -> Result<BrainPosted, Refusal> {
        self.mind.writes(&self.opus, &command, &self.enter).await?;
        let answered = self.mind.answered(&self.opus).await?;
        answered.map(|(_, posted)| posted).ok_or(BROKEN)
    }

    /// The next the program says, and none after its end. Whoever stops
    /// waiting has lost nothing.
    pub async fn next(&mut self) -> Option<BrainSaid> {
        loop {
            if let Some(said) = self.mind.kept() {
                return Some(said);
            }
            if let Some(over) = self.mind.over() {
                let is_first = !std::mem::replace(&mut self.is_told, true);
                return is_first.then(|| BrainSaid::Over(over.clone()));
            }
            if self.mind.waits_again().is_some() {
                self.mind.gives_again(&self.opus, &self.enter).await;
                continue;
            }
            match self.mind.hears(&self.opus).await {
                Came::Event(event) => self.mind.keeps(&self.opus, event).await,
                Came::Answered(out, posted) => {
                    if let Some(said) = out.unwaited(posted) {
                        return Some(said);
                    }
                }
                Came::Over => {}
            }
        }
    }

    /// Has `said`, which `next` answered last, be what it answers next: nobody
    /// has heard it yet. Where the brain is left so, whoever goes on with its
    /// session is told (`BrainBegan::unheard`).
    pub fn unhears(&mut self, said: BrainSaid) {
        self.mind.unhears(said);
    }

    /// Whether the program is done with all it was given, so that it can be
    /// left to rest.
    pub fn is_at_rest(&self) -> bool {
        self.mind.is_at_rest()
    }

    /// What the program has running while it waits, in words a person reads.
    pub fn background(&self) -> Vec<String> {
        self.mind.background()
    }

    /// Leaves it to wait for the thread's next turn, for as long as there is
    /// room and it is not waited for in vain. One that is not at rest is
    /// ended, and answers how, and so is one whose program is another by now
    /// than the one it began with.
    pub async fn rest(mut self) -> Option<BrainOver> {
        if !self.mind.is_at_rest() || !self.mind.is_as_begun(&self.opus) {
            return Some(self.end().await);
        }
        self.mind.rests(&self.opus).await;
        self.opus.held.rests.keeps(self.mind);
        None
    }

    /// Ends it, and answers what nobody knows and nobody did.
    pub async fn end(self) -> BrainOver {
        self.mind.ends(&self.opus, Over::CLOSED).await
    }
}
