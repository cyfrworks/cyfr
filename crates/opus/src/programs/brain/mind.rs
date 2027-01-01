// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One process of a driver, and all that is owed between it and the home.
//!
//! The wire's own `Session` says what may be written now and what each line
//! that comes changes. This writes and reads for it: each line for whoever
//! may still have it written as it leaves, and once. Where nobody knows
//! whether a line arrived the process is over, since nobody could say what
//! any later answer of its is to.

use std::collections::VecDeque;
use std::sync::atomic::Ordering;
use std::time::Duration;

use prima::task::BoxFuture;
use prima::{Class, Generation, Reason, Refusal, StandingId, ThreadId};
use tokio::time::{Instant, sleep_until};

use super::words::{BrainBegan, BrainOver, BrainPosted, BrainSaid, BrainStart, id};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::answer::Written as Given;
use crate::locus::backends::client::{Asked, Undone};
use crate::locus::brain::command::{Command, Post, Tool};
use crate::locus::brain::event::{Ending, Event, Native};
use crate::locus::brain::session::{NotWritten, Session, Waits};
use crate::locus::brain::value::Id;
use crate::ops::program::Way;
use crate::programs::held::Holds;
use crate::programs::output::Line;
use crate::programs::queue;
use crate::programs::rows::Session as Row;
use crate::programs::sessions::{Enter, over};
use crate::programs::{BROKEN, NOT_KNOWN};
use crate::runs::undecided;

const MINUTE: u64 = 60_000;
/// How long a program is waited for that says nothing: at its work, while
/// something of its own runs, and while it rests.
const WAITS: Waits = Waits {
    silence_ms: 30 * MINUTE,
    running_ms: 4 * 60 * MINUTE,
    rest_ms: 2 * MINUTE,
};
/// The most bytes that what a program says is held in here for whoever does
/// not ask for it.
const MAX_HELD_BYTES: usize = 16 * 1_048_576;
/// How often what surely was not written is written again, and how long
/// after.
const RETRIES: u32 = 60;
const RETRY_EVERY: Duration = Duration::from_secs(1);

const TOO_LARGE: Refusal = invalid(
    "brain_line_too_large",
    "This is too much for a program to read.",
);
const NOT_TAKEN: Refusal = invalid(
    "brain_answer_unfit",
    "That answer doesn't fit the question.",
);
const NOT_OPEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("brain_not_waiting"),
    "The program is no longer waiting for this.",
);
const BUSY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("brain_busy"),
    "The program gets this once it has finished what it is working on.",
);

pub(super) const fn invalid(reason: &'static str, sentence: &'static str) -> Refusal {
    Refusal::new(Class::InvalidArgument, Reason::new(reason), sentence)
}

/// Why a line was not written.
fn unwritten(why: NotWritten) -> Refusal {
    match why {
        NotWritten::Unread(_) => TOO_LARGE,
        NotWritten::Unfit(_) => NOT_TAKEN,
        NotWritten::NotThisWork | NotWritten::Twice | NotWritten::Over => NOT_OPEN,
        NotWritten::Behind | NotWritten::AtWork | NotWritten::Busy => BUSY,
        NotWritten::NotStarted | NotWritten::Running | NotWritten::Elsewhere => BROKEN,
    }
}

/// What a line of the program's came to.
pub(super) enum Came {
    Event(Event),
    /// What it was told last was answered.
    Answered(Out, BrainPosted),
    /// The process is over, and `Mind::over` says how.
    Over,
}

/// A command that is not answered.
pub(super) struct Out {
    id: Id,
    is_post: bool,
}

impl Out {
    /// That `command` is, unless it is a start, which is answered by a kind
    /// of line of its own.
    fn of(command: &Command) -> Option<Self> {
        let (id, is_post) = match command {
            Command::Work(work) => (&work.id, false),
            Command::Post(post) => (&post.id, true),
            Command::Answer(answer) => (&answer.id, false),
            Command::Reply(reply) => (&reply.id, false),
            _ => return None,
        };
        let id = id.clone();
        Some(Self { id, is_post })
    }

    /// What whoever has the brain is told of an answer nobody waited for: a
    /// post that was taken is one like any other.
    pub(super) fn unwaited(self, posted: BrainPosted) -> Option<BrainSaid> {
        let BrainPosted::Refused(why) = posted else {
            return None;
        };
        let post = self.id.as_str().to_owned();
        self.is_post.then_some(BrainSaid::NotTaken { post, why })
    }
}

/// What a program said that nobody asked for yet.
#[derive(Default)]
struct Unheard {
    kept: VecDeque<BrainSaid>,
    /// What it is held in beside its places.
    beside: usize,
}

impl Unheard {
    /// Keeps `said` past the others, unless it and the places it takes are
    /// more than is held: whether it was kept. One that was not is gone.
    fn keeps(&mut self, said: BrainSaid) -> bool {
        let beside = self.beside + said.held_bytes();
        if queue::places(&self.kept) * size_of::<BrainSaid>() + beside > MAX_HELD_BYTES {
            return false;
        }
        self.beside = beside;
        queue::keeps(&mut self.kept, said);
        true
    }

    /// Has `said`, which it gave last, be the first of it again.
    fn has_again(&mut self, said: BrainSaid) {
        self.beside += said.held_bytes();
        self.kept.push_front(said);
    }

    /// The first of it.
    fn takes(&mut self) -> Option<BrainSaid> {
        let said = self.kept.pop_front()?;
        self.beside -= said.held_bytes();
        // Its places go with the last that was in one.
        if self.kept.is_empty() {
            self.kept = VecDeque::new();
        }
        Some(said)
    }
}

type Sending = BoxFuture<'static, Asked<Given>>;

/// One process of a driver, with a program at a thread's work.
pub(super) struct Mind {
    /// The session. It ends with this.
    pub(super) live: Holds,
    pub(super) thread: ThreadId,
    /// What of its person's the turns are started by that it is for.
    pub(super) standing: Option<StandingId>,
    /// What it was started with, as it says of its session now.
    pub(super) start: BrainStart,
    /// the tools of that as its driver has them,
    pub(super) tools: Vec<Tool>,
    /// and how it began.
    pub(super) began: Option<BrainBegan>,
    /// The program's mark as its process was about to be asked for.
    mark: u64,
    /// Whose it is.
    pub(super) generation: Generation,
    since: Instant,
    session: Session,
    /// The command that is not answered.
    out: Option<Out>,
    /// The line that is on its way. It is kept until it arrived, however
    /// often whoever sent it stops waiting.
    sending: Option<Sending>,
    /// The post the program has not taken yet.
    later: Option<Command>,
    /// How often it surely was not given, and when it is written again.
    unsent: u32,
    again_at: Instant,
    /// Whether the service has it that the program waits.
    waits_there: bool,
    numbered: u64,
    said: Unheard,
    over: Option<BrainOver>,
}

impl Mind {
    pub(super) fn new(
        live: Holds,
        standing: Option<StandingId>,
        start: BrainStart,
        tools: Vec<Tool>,
        mark: u64,
    ) -> Self {
        Self {
            live,
            thread: start.thread,
            standing,
            start,
            tools,
            began: None,
            mark,
            generation: Generation::FIRST,
            since: Instant::now(),
            session: Session::opened(0),
            out: None,
            sending: None,
            later: None,
            unsent: 0,
            again_at: Instant::now(),
            waits_there: false,
            numbered: 0,
            said: Unheard::default(),
            over: None,
        }
    }

    fn now(&self) -> u64 {
        u64::try_from(self.since.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    /// How it ended, once it has.
    pub(super) fn over(&self) -> Option<&BrainOver> {
        self.over.as_ref()
    }

    pub(super) fn question_is_open(&self, question: &Id) -> bool {
        self.session.question_is_open(question)
    }

    pub(super) fn take_refused_question(&mut self, question: &Id) -> bool {
        self.session.take_refused_question(question)
    }

    /// Whether its driver said hello.
    pub(super) fn is_greeted(&self) -> bool {
        self.session.boot().is_some()
    }

    /// Whether its program is done with its work, so that it can be left to
    /// wait for the next.
    pub(super) fn is_at_rest(&self) -> bool {
        self.over.is_none() && self.sending.is_none() && self.session.over().is_some()
    }

    /// What the program has running while it waits, in words a person reads.
    pub(super) fn background(&self) -> Vec<String> {
        let on = self.session.background().iter();
        on.map(|it| it.as_str().to_owned()).collect()
    }

    /// Whether it is at something though no turn has it: something of its
    /// own runs, it began something by itself, or it said something nobody
    /// has read. What runs is told by what it says last of that, so none of
    /// the times it said so is anything to read.
    pub(super) fn is_busy(&self) -> bool {
        let is_read = |said: &BrainSaid| matches!(said, BrainSaid::Background(_));
        let is_quiet = self.session.background().is_empty() && !self.session.woke();
        !is_quiet || !self.said.kept.iter().all(is_read)
    }

    /// An id of the home's own for the next command.
    pub(super) fn names(&mut self) -> Result<Id, Refusal> {
        self.numbered += 1;
        id(&format!("c{}", self.numbered)).ok_or(BROKEN)
    }

    /// The first that is kept.
    pub(super) fn kept(&mut self) -> Option<BrainSaid> {
        self.said.takes()
    }

    /// Keeps `said`, which was kept until now, before all else.
    pub(super) fn unhears(&mut self, said: BrainSaid) {
        self.said.has_again(said);
    }

    /// Its program is about to be asked to begin: from here on another session
    /// may write to the one it goes on with.
    pub(super) fn begins(&self) {
        self.live.has_begun.store(true, Ordering::Relaxed);
    }

    /// Whether nothing of it is left to hear: its program waits for the home,
    /// began nothing by itself since, and said nothing that is still to be read
    /// but what it used and what runs on.
    fn is_heard_out(&self) -> bool {
        let says_nothing =
            |said: &BrainSaid| matches!(said, BrainSaid::Background(_) | BrainSaid::Used(_));
        self.began.is_some()
            && self.sending.is_none()
            && self.session.is_waiting()
            && !self.session.woke()
            && self.said.kept.iter().all(says_nothing)
    }

    /// It is over, as `ended` says, or as it was found to have ended before.
    pub(super) async fn breaks(&mut self, opus: &Opus, ended: Over) {
        self.stops(opus, ended, false).await;
    }

    /// The same. `is_heard_out` is whether that was of it until then, and its
    /// end was heard too or is the home's own to say.
    async fn stops(&mut self, opus: &Opus, ended: Over, is_heard_out: bool) {
        if is_heard_out {
            self.live.stirs(false);
            self.live.finds_heard_out(ended.clone());
        } else {
            self.live.finds(ended.clone());
        }
        let ended = self.live.over().cloned().unwrap_or(ended);
        self.over.get_or_insert_with(|| BrainOver {
            reason: ended.says().into_owned(),
            asked: ended == Over::ASKED,
            left: self.session.left().into(),
        });
        opus.ends(&self.live, ended).await;
    }

    /// What it leaves where somebody ended it.
    pub(super) async fn ends(mut self, opus: &Opus, ended: Over) -> BrainOver {
        let is_heard_out = self.is_heard_out();
        self.stops(opus, ended, is_heard_out).await;
        self.over.clone().unwrap_or(BrainOver {
            reason: Over::CLOSED.says().into_owned(),
            asked: false,
            left: super::BrainLeft::default(),
        })
    }

    /// The next of what its driver says. Whoever stops waiting has lost
    /// nothing.
    pub(super) async fn hears(&mut self, opus: &Opus) -> Came {
        if self.over.is_some() {
            return Came::Over;
        }
        // Why that was not written is for whoever sent it, if they still ask.
        drop(self.sent(opus).await);
        if self.over.is_some() {
            return Came::Over;
        }
        let due = self.session.overdue_at(&WAITS);
        let due = due.map(|ms| self.since + Duration::from_millis(ms));
        let live = self.live.clone();
        let line = live.line(opus);
        let line = tokio::select! {
            biased;
            line = line => Some(line),
            () = async { match due {
                Some(due) => sleep_until(due).await,
                None => std::future::pending().await,
            } } => None,
        };
        let (is_at_rest, mut is_heard_out) = (self.session.over().is_some(), self.is_heard_out());
        let ended = match line {
            None if is_at_rest => Over::IDLE,
            None => Over::SILENT,
            Some(Line::Over(ended)) => {
                self.session.dropped();
                // Of one that did not end by itself nobody read the last.
                is_heard_out &= ended.is_exit();
                if is_at_rest {
                    ended
                } else {
                    ended.while_asked()
                }
            }
            Some(Line::Said(line)) => {
                let now = self.now();
                match self.session.read(&line, now) {
                    // Nobody asked it anything, and nobody says how it did.
                    Ok(Some(Event::Ending(Ending::Ended))) if is_at_rest => Over::GONE,
                    Ok(Some(Event::Ending(why))) => Over::driver(why.word()),
                    Ok(Some(event)) => {
                        // Whoever ends it at rest may do so before this is kept.
                        if self.session.woke() {
                            self.live.stirs(true);
                        }
                        return self.takes(event);
                    }
                    Ok(None) => Over::driver(self.session.exited().word()),
                    Err(end) => {
                        is_heard_out = false;
                        Over::driver(end.word())
                    }
                }
            }
        };
        self.stops(opus, ended, is_heard_out).await;
        Came::Over
    }

    fn takes(&mut self, event: Event) -> Came {
        let posted = match &event {
            Event::Accepted(_) => BrainPosted::Taken,
            Event::Later(_) => BrainPosted::Later,
            Event::Refused(refused) => BrainPosted::Refused(refused.into()),
            _ => return Came::Event(event),
        };
        // The wire's session has it that these answer what is out.
        let Some(out) = self.out.take() else {
            return Came::Event(event);
        };
        if out.is_post && posted != BrainPosted::Later {
            self.later = None;
        }
        self.unsent = 0;
        Came::Answered(out, posted)
    }

    /// Hears on until the program answered what it was told last, and keeps
    /// what else it says meanwhile. None where nothing is owed an answer.
    pub(super) async fn answered(
        &mut self,
        opus: &Opus,
    ) -> Result<Option<(Out, BrainPosted)>, Refusal> {
        while self.out.is_some() {
            match self.hears(opus).await {
                Came::Answered(out, posted) => return Ok(Some((out, posted))),
                Came::Event(event) => self.keeps(opus, event).await,
                Came::Over => break,
            }
        }
        match &self.over {
            Some(_) => Err(over(self.live.over())),
            None => Ok(None),
        }
    }

    /// Keeps what the program said for whoever asks for it next. What it calls
    /// before it took a post of its work it may do for another session.
    pub(super) async fn keeps(&mut self, opus: &Opus, event: Event) {
        let is_call = matches!(
            &event,
            Event::Native {
                what: Native::Ask(_),
                ..
            }
        );
        if is_call && !self.session.is_posted() {
            self.holds(opus, Some(BrainSaid::Written)).await;
        }
        let said = self.says(opus, event).await;
        self.holds(opus, said).await;
    }

    /// Holds what was `said`, if anything was. A program that says more than
    /// is held is over.
    async fn holds(&mut self, opus: &Opus, said: Option<BrainSaid>) {
        if !said.is_none_or(|said| self.said.keeps(said)) {
            self.breaks(opus, Over::TOO_LARGE).await;
        }
    }

    /// What `event` says to whoever has the brain, if it says them anything.
    /// A call of a tool it was not offered is none its driver would pass on,
    /// and is the end of it.
    pub(super) async fn says(&mut self, opus: &Opus, event: Event) -> Option<BrainSaid> {
        let said = match event {
            Event::Native { what, .. } => BrainSaid::from(what),
            Event::Background(on) => {
                BrainSaid::Background(on.iter().map(|it| it.as_str().to_owned()).collect())
            }
            Event::Woke => BrainSaid::Woke,
            _ => return None,
        };
        if let BrainSaid::Calls(call) = &said
            && !self.tools.iter().any(|it| it.name.as_str() == call.tool)
        {
            self.breaks(opus, Over::driver("out_of_turn")).await;
            return None;
        }
        Some(said)
    }

    /// Writes `command`, if whoever `enter`s may have it written as it
    /// leaves. What was written before it is answered first.
    pub(super) async fn writes(
        &mut self,
        opus: &Opus,
        command: &Command,
        enter: &Enter,
    ) -> Result<(), Refusal> {
        while let Some((out, posted)) = self.answered(opus).await? {
            self.holds(opus, out.unwaited(posted)).await;
        }
        let is_brain = |_: &_, session: &Row| session.way == Way::Brain;
        let (id, by) = (self.live.id, Some(self.generation));
        opus.admits(id, by, enter.clone(), is_brain).await?;
        let reached = opus.gives_to(&self.live).await?;
        let now = self.now();
        let line = self.session.write(command, now).map_err(unwritten)?;
        self.out = Out::of(command);
        if let Command::Post(_) = command {
            self.later = Some(command.clone());
        }
        self.waits_there = false;
        self.sending = Some(Box::pin(
            async move { reached.send(vec![line], false).await },
        ));
        self.sent(opus).await
    }

    /// Waits until the line that is on its way arrived, or surely did not.
    async fn sent(&mut self, opus: &Opus) -> Result<(), Refusal> {
        let Some(sending) = &mut self.sending else {
            return Ok(());
        };
        let given = sending.as_mut().await;
        self.sending = None;
        let undone = match given {
            // One that has ended may have read it first: whoever hears on
            // finds how.
            Ok(_) => return Ok(()),
            Err(Undone::Lost) => {
                self.breaks(opus, Over::UNREACHED).await;
                return Err(NOT_KNOWN);
            }
            Err(undone) => undone,
        };
        self.session.unsent();
        self.out = None;
        let why = opus.meets(&self.live, undone).await;
        if let Some(ended) = self.live.over().cloned() {
            self.breaks(opus, ended).await;
        }
        Err(why)
    }

    /// Writes a post, and answers what became of it. One the program would
    /// not take in the middle of its turn, and one that surely did not reach
    /// it, is written again by `gives_again`.
    pub(super) async fn posts(
        &mut self,
        opus: &Opus,
        post: Post,
        enter: &Enter,
    ) -> Result<BrainPosted, Refusal> {
        // One that waited is written before it.
        while self.waits_again().is_some_and(|it| *it != post.id) {
            self.gives_again(opus, enter).await;
            if let Some((out, posted)) = self.answered(opus).await? {
                self.holds(opus, out.unwaited(posted)).await;
            }
        }
        let id = post.id.clone();
        let command = Command::Post(post);
        let written = self.writes(opus, &command, enter).await;
        if written.is_err() && self.waits_again() == Some(&id) {
            self.is_unsent();
            return Ok(BrainPosted::Later);
        }
        written?;
        let answered = self.answered(opus).await?;
        answered.map(|(_, posted)| posted).ok_or(BROKEN)
    }

    fn is_unsent(&mut self) {
        self.unsent += 1;
        self.again_at = Instant::now() + RETRY_EVERY;
    }

    /// The post that is to be written again now, if one is.
    pub(super) fn waits_again(&self) -> Option<&Id> {
        self.session.again().filter(|_| self.over.is_none())
    }

    /// Writes the post again that waited, once the program can take it. What
    /// becomes of it is heard as any answer is.
    pub(super) async fn gives_again(&mut self, opus: &Opus, enter: &Enter) {
        if self.waits_again().is_none() {
            return;
        }
        let Some(command) = self.later.clone() else {
            return;
        };
        sleep_until(self.again_at).await;
        let Err(why) = self.writes(opus, &command, enter).await else {
            return;
        };
        if self.waits_again().is_none() {
            return;
        }
        if !undecided(&why) {
            // Whoever has the brain may have nothing written there.
            self.breaks(opus, Over::RIGHT_ENDED).await;
        } else if self.unsent >= RETRIES {
            self.breaks(opus, Over::UNREACHED).await;
        } else {
            self.is_unsent();
        }
    }

    /// Whether nothing was done to the program since that this process of it
    /// may not know of.
    pub(super) fn is_as_begun(&self, opus: &Opus) -> bool {
        self.mark == opus.held.mark(&self.live.server)
    }

    /// Tells the service that the program waits, so that it is what goes
    /// first where there is no room. One that is at something is not.
    pub(super) async fn rests(&mut self, opus: &Opus) {
        if !self.is_busy() {
            self.tells(opus, true).await;
        }
    }

    /// Takes that back once the program is at something, though it rests. It
    /// is not said again while it does: that could arrive after the work
    /// somebody gives it.
    pub(super) async fn rests_no_more(&mut self, opus: &Opus) {
        if self.is_busy() && self.waits_there {
            self.tells(opus, false).await;
        }
    }

    async fn tells(&mut self, opus: &Opus, waits: bool) {
        // One that is not told of so is let go of as any other is.
        if opus.says_it_waits(&self.live, waits).await {
            self.waits_there = waits;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use prima::mask::MASK;
    use serde_json::{Value, json};

    use super::super::rests::tests::mind;
    use super::super::words::{BrainAsks, BrainCall, BrainRefused};
    use super::*;
    use crate::locus::brain::command::{Config, Start, Work};
    use crate::locus::brain::event::{Refusal, Refused};
    use crate::locus::brain::value::{Detail, Id};
    use crate::locus::brain::{MAX_DETAIL_BYTES, MAX_QUESTION_BYTES, VERSION};
    use crate::programs::held::Held;
    use crate::programs::held::tests::person;

    impl Unheard {
        /// What all of it is held in, with the places nothing is in yet or
        /// any more.
        fn held_bytes(&self) -> usize {
            self.kept.capacity() * size_of::<BrainSaid>() + self.beside
        }
    }

    /// Has `mind` read `line`, and keep what it says.
    fn hears(mind: &mut Mind, line: &Value) {
        let read = mind.session.read(line.to_string().as_bytes(), 0);
        let event = read.unwrap_or_else(|why| panic!("{line}: {why:?}"));
        let said = match event.unwrap() {
            Event::Background(_) => Some(BrainSaid::Background(mind.background())),
            Event::Native { what, .. } => Some(BrainSaid::from(what)),
            Event::Woke => Some(BrainSaid::Woke),
            _ => None,
        };
        assert!(said.is_none_or(|said| mind.said.keeps(said)));
    }

    /// One that waits for its first work.
    fn started() -> Mind {
        let mut mind = mind(&Arc::<Held>::default(), 1, person(1), false);
        hears(
            &mut mind,
            &json!({ "t": "hello", "v": VERSION, "driver": "d", "boot": "b" }),
        );
        let config = Config {
            model: None,
            effort: None,
            access: None,
        };
        let start = Command::Start(Start {
            generation: 1,
            config,
            session: None,
            system: None,
            pending: None,
            tools: None,
            keys: None,
        });
        mind.session.write(&start, 0).unwrap();
        hears(
            &mut mind,
            &json!({ "t": "started", "session": "s", "fresh": true, "held": [] }),
        );
        mind
    }

    /// A line says little of what it is held in once it is read: a list of
    /// short values takes many times what it was written in, and what says
    /// nothing takes its place all the same.
    #[test]
    fn what_a_program_said_is_held_by_what_it_takes() {
        let much = format!("[{}]", vec!["0"; 60_000].join(","));
        let much = prima::json::read(much.as_bytes()).unwrap();
        let calls = || {
            BrainSaid::Calls(BrainCall {
                call: "c".to_owned(),
                tool: "t".to_owned(),
                arguments: [("a".to_owned(), much.clone())].into(),
            })
        };
        // Room that a text does not use is held as well.
        let roomy = || {
            let mut text = String::with_capacity(1 << 20);
            text.push('x');
            BrainSaid::Unasked(text)
        };
        let woke = || BrainSaid::Woke;
        let place = size_of::<BrainSaid>();
        for (says, least) in [
            (
                &calls as &dyn Fn() -> BrainSaid,
                60_000 * size_of::<prima::json::Value>(),
            ),
            (&roomy, 1 << 20),
            (&woke, place),
        ] {
            let mut held = Unheard::default();
            for _ in 0..2 {
                let kept = (0..).take_while(|_| held.keeps(says())).count();
                assert!(
                    kept > 0 && kept * least <= MAX_HELD_BYTES,
                    "{kept} of {least}"
                );
                // What was past it is neither held nor handed out, what came
                // before it is, and nothing is counted once it is all taken:
                // there is as much room as at first.
                assert!(held.held_bytes() <= MAX_HELD_BYTES);
                let handed = std::iter::from_fn(|| held.takes()).count();
                assert_eq!(handed, kept, "of {least}");
                assert_eq!(held.held_bytes(), 0);
            }
            // What was let go of leaves places that are held until the last.
            while held.keeps(woke()) && held.kept.len() < 10_000 {}
            (0..9_000).for_each(|_| drop(held.takes()));
            assert!(held.held_bytes() >= 10_000 * place);
        }
    }

    /// The queue's own growth is counted before it grows: what would fit but
    /// for the places it needs is refused, and leaves the queue as it was.
    #[test]
    fn a_queue_that_cannot_grow_keeps_what_it_has() {
        let place = size_of::<BrainSaid>();
        for (over, is_kept) in [(0, true), (1, false)] {
            let mut held = Unheard::default();
            (0..3).for_each(|_| assert!(held.keeps(BrainSaid::Woke)));
            // It leaves room for eight places, or a byte less. Four are full.
            let text = String::with_capacity(MAX_HELD_BYTES - 8 * place - 32 + over);
            assert!(held.keeps(BrainSaid::Unasked(text)));
            let before = held.held_bytes();
            assert_eq!(held.keeps(BrainSaid::Woke), is_kept);
            let grown = if is_kept { 4 * place } else { 0 };
            assert_eq!(held.held_bytes(), before + grown);
            let handed = std::iter::from_fn(|| held.takes()).count();
            assert_eq!(handed, 4 + usize::from(is_kept));
        }
    }

    /// A credential that is masked in a program's words can make them longer than
    /// its driver may write. The session goes on, and whoever reads them reads
    /// the mask.
    #[test]
    fn words_that_a_mask_made_longer_are_read_and_the_session_goes_on() {
        let kept = "x".repeat(MAX_DETAIL_BYTES - "It failed: ".len() - 2);
        let words = format!("It failed: {MASK} {kept}");
        assert!(words.len() > MAX_DETAIL_BYTES);
        let mut mind = started();
        let work = Command::Work(Work {
            id: Id::new("w").unwrap(),
            work: Id::new("t").unwrap(),
        });
        for answer in [
            json!({ "t": "refused", "id": "w", "reason": words }),
            json!({ "t": "accepted", "id": "w" }),
        ] {
            mind.session.write(&work, 0).unwrap();
            hears(&mut mind, &answer);
        }
        hears(
            &mut mind,
            &json!({ "t": "error", "gen": 1, "work": "t", "type": "provider_error",
                "message": words }),
        );
        let Some(BrainSaid::Failed { says, .. }) = mind.kept() else {
            panic!("it said why it failed");
        };
        assert!(says.starts_with("It failed: [REDACTED] x"), "{says}");
        assert!(says.len() <= MAX_DETAIL_BYTES);
        let refused = Refused {
            id: Id::new("r").unwrap(),
            reason: Detail::new(words.clone()).unwrap(),
            how: Refusal::Uncertain,
        };
        assert_eq!(BrainRefused::from(&refused).says, says);
        // So is a question, whose words have a bound of their own.
        let more = "x".repeat(MAX_QUESTION_BYTES - MAX_DETAIL_BYTES);
        let asked = format!("{words}{more}");
        hears(
            &mut mind,
            &json!({ "t": "question", "gen": 1, "work": "t", "question": "q", "kind": "choice",
                "text": asked, "decline": true,
                "options": [{ "id": "a", "label": "Yes", "is": "allow_once" }] }),
        );
        let Some(BrainSaid::Asks(question)) = mind.kept() else {
            panic!("it asked");
        };
        assert!(matches!(question.asks, BrainAsks::Choice { text, .. } if text == asked));
        hears(&mut mind, &json!({ "t": "woke" }));
        assert!(matches!(mind.kept(), Some(BrainSaid::Woke)));
        // A mask lets no more be said beside it.
        assert!(Detail::new(words + "x").is_none());
    }

    /// What it has running, what it began by itself and what it said that
    /// nobody read are each something it is at. That something of its own runs
    /// no more is not.
    #[tokio::test]
    async fn a_brain_no_turn_has_may_be_at_something() {
        let runs = json!({ "t": "background", "on": ["npm run dev"] });
        let is_done = json!({ "t": "background", "on": [] });
        let used = json!({ "t": "usage", "gen": 1, "total": "s", "accounting": "unavailable" });
        let woke = json!({ "t": "woke" });
        for (says, is_busy) in [
            (vec![], false),
            (vec![&runs], true),
            (vec![&runs, &is_done], false),
            (vec![&runs, &is_done, &runs], true),
            (vec![&used], true),
            (vec![&runs, &used, &is_done], true),
            (vec![&woke], true),
        ] {
            let mut mind = started();
            says.iter().for_each(|line| hears(&mut mind, line));
            assert_eq!(mind.is_busy(), is_busy, "{says:?}");
        }
        // Once that is read there is nothing. What it began goes on until it is
        // given its next work.
        for (says, is_busy) in [(&used, false), (&woke, true)] {
            let mut mind = started();
            hears(&mut mind, says);
            assert!(mind.kept().is_some());
            assert_eq!(mind.is_busy(), is_busy, "{says}");
        }
    }
}
