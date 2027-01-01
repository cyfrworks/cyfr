// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Carries a turn on: does the step it is at, says what came of it, and
//! again, until the turn has ended or waits for its person.
//!
//! Everything it knows of the turn it reads from the turn's rows, so one
//! that starts over goes on where the last one was, under the same keys.
//!
//! What cannot be done just now, on a disk that is full or while a call is
//! still being answered, is tried again here for a while, and then the turn
//! ends. It is no fault of the home's, which would end with too many of them
//! for everybody.
//!
//! Whoever carries a turn leaves it when it has nothing more to do: it has
//! ended, or it waits for its person at a card. What comes for the turn
//! while it is carried starts nobody, so whoever leaves looks once more
//! after letting go of it.

use std::collections::BTreeSet;
use std::future::Future;
use std::pin::pin;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, PoisonError};
use std::task::Poll;
use std::time::Duration;

use aqua_core::{
    BrainEnd, BrainRequest, CallId, NO_KEY, Picture, Place, Sight, StopReason, ToolCall,
    ToolOutcome, TurnEvent, heard,
};
use arca::{AthanorRead, AthanorTx, Blobs, Head, Lane, ScopedRead, Store, WallTime, WriteTx};
use canvas::Canvas;
use opus::ops::{FileLook, FileLookAnswer, FileLookArgs, RunStart, RunStartAnswer};
use opus::{
    Brain, BrainBegan, BrainBlock, BrainNo, BrainPost, BrainPosted, BrainReplied, BrainSaid,
    BrainSession, BrainStart, BrainStop, NotAllowed, Opus, PROGRAM_PERMISSION_DENIED, RunEnd,
    RunState,
};
use prima::digest::Digest;
use prima::json::{self, Value, object};
use prima::model::Tool;
use prima::op::Replay;
use prima::task::{Exit, Token};
use prima::{
    Actor, CardId, Class, GateRejection, OpName, Operation as _, Reason, Refusal, Revision, RunId,
    ScopeSet, SharedThreadId, Stage, ThreadRef,
};
use sanctum::{Answered, Caller, Clearance, Outcome, RawCall, Repeat, Said, Sanctum, asking};
use tokio::sync::watch;
use tokio::time::sleep;

use crate::aloud::{Aloud, OpenStep};
use crate::brain::{self, Hearing, Look, Next, Past};
use crate::crew::{Crew, Crewed};
use crate::hand::{Doing, Hand, Held};
use crate::ops::crew::{Brain as Thinks, Model, Program};
use crate::tables::{EVENTS, TurnRow};
use crate::tiles::{Put, Tiles};
use crate::turns::{self, BEING_STOPPED, Begun, Carrying, Landed, Open, SESSION_LOST, Turns, Work};
use crate::unanswered::Unexplained;

/// Rises when a run ends.
const RUN_ENDED: Head = Head::new("opus.run.ended");

/// How long a turn goes on from when it began, or was last taken up.
pub(crate) const TURN_MS: u64 = 60 * 60 * 1_000;
// What a turn was allowed once is good for as long as another goes before it.
const _: () = assert!(TURN_MS <= sanctum::TURN_USE_MS);

fn remaining(since: u64, now: WallTime) -> Duration {
    Duration::from_millis(TURN_MS.saturating_sub(now.0.saturating_sub(since)))
}

const NO_SUCH_TOOL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_found"),
    "There is no such tool.",
);
/// What the Gate says of a call that may have been made and of which no row
/// says what came of it.
const LOST: Refusal = Repeat::<RunStart>::unanswerable();
const UNREADABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("answer_unreadable"),
    "Something went wrong.",
);

/// How often in a row a turn is tried again that cannot go on just now, and
/// how long it waits before that: twice as long each time.
const TRIES: u32 = 10;
const FIRST_RETRY: Duration = Duration::from_millis(100);
const LAST_RETRY: Duration = Duration::from_secs(5);

/// How long after so many `failures` in a row it is tried again, or none once
/// it was often enough.
fn retry(failures: u32) -> Option<Duration> {
    let wait = FIRST_RETRY.saturating_mul(1 << failures.min(16));
    (failures < TRIES).then(|| wait.min(LAST_RETRY))
}

/// What a call of a step came to.
enum Came {
    /// It was a run, which ended so and drew on these.
    Ran(Ran),
    /// It was answered at once.
    Answered(Answered),
    Refused(GateRejection),
}

/// A run that ended.
struct Ran {
    end: RunEnd,
    /// What it drew on.
    read: ScopeSet,
    /// Whether its person changed a default that has its key go somewhere else.
    moved: bool,
    /// Why it has nothing to show, where they did not allow what it asked last.
    not_allowed: Option<NotAllowed>,
}

impl Ran {
    /// One of which nobody can say what came of it.
    fn unknown() -> Self {
        Self {
            end: RunEnd::Uncertain,
            read: ScopeSet::new(),
            moved: false,
            not_allowed: None,
        }
    }
}

enum Expiry {
    Renewed(u64),
    Ended(Landed),
}

#[derive(Clone)]
pub(crate) struct Engine {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) opus: Arc<Opus>,
    pub(crate) canvas: Arc<Canvas>,
    /// Where what is attached to a message and what a person's files have in
    /// them is kept.
    pub(crate) blobs: Blobs,
    pub(crate) hand: Hand,
    /// Why turns came to no answer that their person is told no more of.
    pub(crate) unexplained: watch::Sender<Unexplained>,
}

impl Engine {
    pub(crate) fn store(&self) -> &Store {
        self.sanctum.store()
    }

    pub(crate) fn turns<'r, 't, 'x>(
        &'r self,
        tx: &'r WriteTx<'x>,
        rows: &'r AthanorTx<'t, 'x>,
    ) -> Turns<'r, 't, 'x> {
        Turns {
            tx,
            rows,
            sanctum: &self.sanctum,
            opus: &self.opus,
            hand: &self.hand,
            unexplained: &self.unexplained,
        }
    }

    /// Carries `turn` on in the background.
    pub(crate) fn start(&self, turn: Begun) {
        let Begun { carrying, held } = turn;
        // It is somebody's until one who carries it on is through with it,
        // however often that takes another start. That is let go of first, and
        // then what this carrying has not written of it.
        let of = (Arc::new(Mutex::new(Some(held))), carrying);
        let engine = self.clone();
        let work = move |token: Token| {
            let (engine, (begun, turn)) = (engine.clone(), of.clone());
            // And that one's for as long as they are there, and no longer.
            let carries = engine.hand.take(Doing::Carrying(turn.turn));
            let carried = async move {
                let mut carries = Some(carries);
                loop {
                    let left = match engine.carry(&turn, &token).await {
                        // It is started again, and is theirs until then.
                        Err(exit) if exit != Exit::Done => return exit,
                        left => left,
                    };
                    *begun.lock().unwrap_or_else(PoisonError::into_inner) = None;
                    drop(carries.take());
                    if left.is_err() {
                        return Exit::Done;
                    }
                    // What came for the turn while it was carried found it
                    // so, and started nobody.
                    carries = engine.left(&turn, &token).await;
                    if carries.is_none() {
                        return Exit::Done;
                    }
                }
            };
            Box::pin(carried) as prima::task::BoxFuture<'static, Exit>
        };
        self.sanctum.tasks().run("aqua.turn", Box::new(work));
    }

    /// Takes `turn` up again if it has something to do and nobody carries
    /// it, now that this one has let go of it.
    pub(crate) async fn left(&self, turn: &Arc<Carrying>, token: &Token) -> Option<Held> {
        let (id, mut failures) = (turn.turn, 0);
        loop {
            if token.is_cancelled() {
                return None;
            }
            match self.read(turn, move |_, rows| turns::open(rows, id)).await {
                Ok(Some(Some(_))) => return self.hand.take_alone(Doing::Carrying(id)),
                Ok(Some(None) | None) => return None,
                // Nobody waits here for its person's account: `aqua.next`
                // takes it up once that is read.
                Err(why) if sanctum::is_paused(&why) || !may_pass(&why) => return None,
                Err(_) => {}
            }
            let wait = retry(failures)?;
            failures += 1;
            either(sleep(wait), token.cancelled()).await;
        }
    }

    /// Carries on every turn of `begun`, once the transaction that began
    /// them has committed.
    pub(crate) fn starts_after(&self, tx: &WriteTx<'_>, begun: Vec<Begun>) {
        if begun.is_empty() {
            return;
        }
        let engine = self.clone();
        tx.after_commit(move || {
            for turn in begun {
                engine.start(turn);
            }
        });
    }

    /// Carries `turn` on until it has nothing more to do. Any other way of
    /// leaving it is how this one's task exits: the turn was ended or given
    /// up, or the home is closing.
    ///
    /// The program that thinks for the turn, if one does, is this carrying's
    /// for as long: it rests once the turn is answered, and ends with
    /// whatever else ends the carrying.
    async fn carry(&self, turn: &Arc<Carrying>, token: &Token) -> Result<(), Exit> {
        let _leaves = Leaves(turn, &self.hand);
        let mut mind = None;
        let left = self.carries(turn, token, &mut mind).await;
        if let Some(mind) = mind {
            mind.brain.end().await;
        }
        left
    }

    async fn carries(
        &self,
        turn: &Arc<Carrying>,
        token: &Token,
        mind: &mut Option<Mind>,
    ) -> Result<(), Exit> {
        // Before anything is read, so that a right that ends is either
        // refused there or heard of here.
        let revoked = self.sanctum.watch_execution(turn.person, turn.standing);
        let stops = token.or(&revoked);
        let landed = || turn.landed.load(Ordering::Relaxed);
        let (mut failures, mut at) = (0, landed());
        let over = loop {
            let why = match self.goes(turn, &stops, mind).await {
                Ok(_) if token.is_cancelled() => return Err(Exit::Done),
                Ok(_) if revoked.is_cancelled() => {
                    break TurnEvent::Stop(StopReason::StandingEnded);
                }
                Ok(Left::Over) => return Err(Exit::Done),
                Ok(Left::Idle) => return Ok(()),
                // Nothing of it has failed: it is taken up again once its
                // person's account is read (`aqua.next`).
                Err(why) if sanctum::is_paused(&why) => return Ok(()),
                Err(why) => why,
            };
            match why.class {
                // Whoever has the home now ends what this one left.
                Class::NotOwner => return Err(Exit::Done),
                Class::Unauthenticated => break TurnEvent::Stop(StopReason::StandingEnded),
                _ if !may_pass(&why) => break TurnEvent::Failed(why),
                _ => {}
            }
            // One that has come further since has not failed at that yet.
            if landed() != at {
                (failures, at) = (0, landed());
            }
            let Some(wait) = retry(failures) else {
                break TurnEvent::Failed(why);
            };
            failures += 1;
            either(sleep(wait), stops.cancelled()).await;
            if token.is_cancelled() {
                return Err(Exit::Done);
            }
        };
        Err(self.ends(turn, over, token).await)
    }

    /// Ends `turn` for `why`, as soon as that can be written. One of which it
    /// cannot for so long is left as one is that the home was closed on: the
    /// next message in its thread ends it, or the next stop of it.
    async fn ends(&self, turn: &Arc<Carrying>, why: TurnEvent, token: &Token) -> Exit {
        let mut failures = 0;
        while let Err(why) = self.gives_up(turn, why.clone()).await {
            if why.class == Class::NotOwner {
                return Exit::Done;
            }
            if !may_pass(&why) {
                return Exit::Fault(why.reason);
            }
            let Some(wait) = retry(failures) else {
                return Exit::Done;
            };
            failures += 1;
            either(sleep(wait), token.cancelled()).await;
            if token.is_cancelled() {
                return Exit::Done;
            }
        }
        Exit::Done
    }

    /// Ends `turn`, which may go on no more, and what it had going. One that
    /// has ended stays as it did. The rows of somebody the home has let go
    /// are opened by nothing, and stay as they are.
    async fn gives_up(&self, turn: &Arc<Carrying>, why: TurnEvent) -> Result<(), Refusal> {
        let id = turn.turn;
        let ended = self.end(turn, move |turns| turns.give_up(id, why));
        match ended.await {
            Err(why) if why.class != Class::Unauthenticated => Err(why),
            Ok(_) | Err(_) => Ok(()),
        }
    }

    /// Does each step of `turn` in turn, until it has none open, and says
    /// how it is left.
    async fn goes(
        &self,
        turn: &Arc<Carrying>,
        token: &Token,
        mind: &mut Option<Mind>,
    ) -> Result<Left, Refusal> {
        loop {
            if self.catches_up(turn).await?.is_none() {
                return Ok(Left::Over);
            }
            let id = turn.turn;
            let open = self.read(turn, move |_, rows| turns::open(rows, id));
            let open = match open.await? {
                Some(Some(open)) => open,
                Some(None) => return Ok(Left::Idle),
                None => return Ok(Left::Over),
            };
            let open = Arc::new(open);
            let landed = match &open.work {
                Work::Brain(_) | Work::Tool(_) => self.waits(turn, &open, token, mind).await?,
                Work::Say { .. } | Work::Put(_) => self.writes(turn, &open, token).await?,
            };
            match landed {
                Some(Landed::On) => {}
                Some(Landed::Ended(answered, next)) => {
                    // A program that answered waits for the thread's next
                    // turn. One that did not is ended with this.
                    if let Some(mind) = mind.take_if(|_| answered) {
                        mind.brain.rest().await;
                    }
                    if let Some(next) = next {
                        self.start(next);
                    }
                    return Ok(Left::Over);
                }
                None => return Ok(Left::Over),
            }
        }
    }

    /// Writes down what the turn has read by another session of its program's,
    /// where that is still to be: before anything else is done for it, by
    /// whoever takes it up, the first time or again. None when it has ended or
    /// was taken over.
    async fn catches_up(&self, turn: &Arc<Carrying>) -> Result<Option<()>, Refusal> {
        if !turn.is_behind() {
            return Ok(Some(()));
        }
        let id = turn.turn;
        let written = self.write(turn, move |_, _, turns| turns.note_written_to(id));
        let written = written.await?;
        if written.is_some() {
            turn.caught_up();
        }
        Ok(written)
    }

    /// Waits for the step under the turn's deadline. If a card renewed the
    /// hour while the step was running, it keeps waiting for the same call.
    async fn waits(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        token: &Token,
        mind: &mut Option<Mind>,
    ) -> Result<Option<Landed>, Refusal> {
        let mut answer = pin!(self.does(turn, open, token, mind));
        let mut since = open.since;
        loop {
            let left = remaining(since, self.store().now());
            if !left.is_zero() {
                tokio::select! {
                    biased;
                    () = sleep(left) => {}
                    events = &mut answer => {
                        let Some(events) = events? else {
                            return Ok(None);
                        };
                        return self.lands(turn, open, events, token).await;
                    }
                }
            }
            match self.times_out(turn, since, token).await? {
                Some(Expiry::Renewed(start)) => since = start,
                Some(Expiry::Ended(landed)) => return Ok(Some(landed)),
                None => return Ok(None),
            }
        }
    }

    /// Writes what the step `open` came to. None when the turn is at it no
    /// more, or `token` was cancelled.
    async fn lands(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        events: Vec<TurnEvent>,
        token: &Token,
    ) -> Result<Option<Landed>, Refusal> {
        let of = open.clone();
        self.commits_step(turn, token, move |_, _, turns, row| {
            turns.land(row, &of, events.clone())
        })
        .await
    }

    async fn times_out(
        &self,
        turn: &Arc<Carrying>,
        since: u64,
        token: &Token,
    ) -> Result<Option<Expiry>, Refusal> {
        self.commits(turn, token, move |_, tx, turns, row| {
            if row.since != since && !remaining(row.since, tx.now()).is_zero() {
                return Ok(Expiry::Renewed(row.since));
            }
            turns.time_out(row).map(Expiry::Ended)
        })
        .await
    }

    /// Checks the current deadline before accepting an answer or making the
    /// write that lands a step.
    async fn commits_step(
        &self,
        turn: &Arc<Carrying>,
        token: &Token,
        f: impl Fn(&Self, &WriteTx<'_>, &Turns<'_, '_, '_>, TurnRow) -> Result<Landed, Refusal>
        + Clone
        + Send
        + 'static,
    ) -> Result<Option<Landed>, Refusal> {
        let landed = self
            .commits(turn, token, move |engine, tx, turns, row| {
                if remaining(row.since, tx.now()).is_zero() {
                    return turns.time_out(row);
                }
                f(engine, tx, turns, row)
            })
            .await?;
        if landed.is_some() {
            turn.landed.fetch_add(1, Ordering::Relaxed);
        }
        Ok(landed)
    }

    /// Runs `f` in the live turn's transaction, again while a stop waits
    /// to be written first.
    async fn commits<T: Send + 'static>(
        &self,
        turn: &Arc<Carrying>,
        token: &Token,
        f: impl Fn(&Self, &WriteTx<'_>, &Turns<'_, '_, '_>, TurnRow) -> Result<T, Refusal>
        + Clone
        + Send
        + 'static,
    ) -> Result<Option<T>, Refusal> {
        let id = turn.turn;
        loop {
            let f = f.clone();
            let landed = self.write(turn, move |engine, tx, turns| {
                f(engine, tx, turns, turns.turn(id)?)
            });
            match landed.await {
                Err(why) if why == BEING_STOPPED => {
                    let stopping = Doing::Stopping(turn.person, turn.thread);
                    either(self.hand.done(stopping), token.cancelled()).await;
                    if token.is_cancelled() {
                        return Ok(None);
                    }
                }
                landed => return landed,
            }
        }
    }

    /// Runs `f` on the rows of `turn`'s person, opened by this carrying of
    /// it. None when the turn has ended or was taken over.
    async fn read<T: Send + 'static>(
        &self,
        turn: &Arc<Carrying>,
        f: impl FnOnce(&Self, &AthanorRead<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<Option<T>, Refusal> {
        let (engine, turn) = (self.clone(), turn.clone());
        let read = self.store().read(move |tx| {
            let (sanctum, claim) = (&engine.sanctum, turn.execution());
            let grant = sanctum.enter_execution(tx, turn.person, claim, turn.standing)?;
            f(&engine, &tx.athanor(&grant))
        });
        unless_over(read.await)
    }

    /// The same, for writing what happens to the turn.
    async fn write<T: Send + 'static>(
        &self,
        turn: &Arc<Carrying>,
        f: impl FnOnce(&Self, &WriteTx<'_>, &Turns<'_, '_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<Option<T>, Refusal> {
        let (engine, turn) = (self.clone(), turn.clone());
        let written = self.store().write(Lane::Normal, move |tx| {
            let (sanctum, claim) = (&engine.sanctum, turn.execution());
            let grant = sanctum.enter_execution(tx, turn.person, claim, turn.standing)?;
            f(&engine, tx, &engine.turns(tx, &tx.athanor(&grant)))
        });
        unless_over(written.await)
    }

    /// The same, for ending the turn. It is written before what waits to be
    /// done, and takes nothing but the person's place in the home: what a
    /// standing started is ended when that standing acts no more.
    async fn end<T: Send + 'static>(
        &self,
        turn: &Arc<Carrying>,
        f: impl FnOnce(&Turns<'_, '_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<Option<T>, Refusal> {
        let (engine, turn) = (self.clone(), turn.clone());
        let written = self.store().write(Lane::Control, move |tx| {
            let claim = turn.execution();
            let grant = engine.sanctum.looks_after(tx, turn.person, claim)?;
            f(&engine.turns(tx, &tx.athanor(&grant)))
        });
        unless_over(written.await)
    }

    /// Who answers the turn of `open`, as the crew was when it began, and
    /// each tool they are offered.
    async fn who(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        request: &BrainRequest,
    ) -> Result<Option<(Crewed, Vec<Tool>)>, Refusal> {
        let (of, offered) = (open.clone(), request.tools.clone());
        let read = self.read(turn, move |engine, rows| {
            let who = Crew::at(rows, of.member.as_deref(), of.crew)?;
            let catalog = engine.sanctum.gate().catalog();
            Ok((who, brain::told(catalog, &offered, of.beside.is_some())))
        });
        read.await
    }

    /// Does one step, and answers what that is to its turn. None when the
    /// turn is at it no more, or `token` was cancelled.
    async fn does(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        token: &Token,
        mind: &mut Option<Mind>,
    ) -> Result<Option<Vec<TurnEvent>>, Refusal> {
        if let Some(run) = open.run {
            // It was started before whoever did this started over.
            let ended = self.ended(turn, run, token).await?.map(Came::Ran);
            return Ok(ended.map(|came| said(&open.work, came)));
        }
        let mut omitted_history = false;
        let (name, raw) = match &open.work {
            Work::Brain(request) => {
                let Some((who, tools)) = self.who(turn, open, request).await? else {
                    return Ok(None);
                };
                match &who.brain {
                    Thinks::Program(program) => {
                        let asked = (request, program, &who, tools.as_slice());
                        return tokio::select! {
                            biased;
                            () = token.cancelled() => Ok(None),
                            ended = self.waits_for_turn_end(turn) => ended.map(|()| None),
                            answer = self.thinks(turn, open, asked, mind) => answer,
                        };
                    }
                    Thinks::Model(model) => {
                        let seen = match request.transcript.newest_picture() {
                            None => Err(Sight::Older),
                            Some((_, _, picture)) => {
                                let sees = self.sees(turn, open, picture, model, token);
                                let Some(seen) = sees.await? else {
                                    return Ok(None);
                                };
                                seen
                            }
                        };
                        let seen = seen.as_deref().map_err(|sight| *sight);
                        let run = brain::run(request, model, &who, &tools, seen).and_then(
                            |(run, omitted_person)| {
                                omitted_history = omitted_person;
                                RawCall::of(&run)
                            },
                        );
                        (Ok(RunStart::NAME), run)
                    }
                }
            }
            Work::Tool(call) => (
                OpName::parse(&call.operation).ok_or(NO_SUCH_TOOL),
                arguments(call),
            ),
            Work::Say { .. } | Work::Put(_) => return Ok(None),
        };
        let came = match (name, raw) {
            (Err(why), _) | (_, Err(why)) => Some(Came::Refused(why.into())),
            (Ok(name), Ok(raw)) => {
                self.calls(turn, open, name, raw, omitted_history, token)
                    .await?
            }
        };
        Ok(came.map(|came| said(&open.work, came)))
    }

    /// Waits for the fence of `turn` to close. A retryable read leaves the
    /// program exchange running while the fence is checked again.
    async fn waits_for_turn_end(&self, turn: &Arc<Carrying>) -> Result<(), Refusal> {
        let mut changed = self.store().signal(EVENTS);
        loop {
            changed.borrow_and_update();
            let live = match tries(|| self.read(turn, |_, _| Ok(()))).await {
                Err(why) if may_pass(&why) => continue,
                read => read?,
            };
            if live.is_none() || changed.changed().await.is_err() {
                return Ok(());
            }
        }
    }

    /// `picture` as `model` sees it: its bytes, or how it is seen in their
    /// place. None when the turn is at this step no more, or `token` was
    /// cancelled.
    async fn sees(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        picture: &Picture,
        model: &Model,
        token: &Token,
    ) -> Result<Option<Result<Vec<u8>, Sight>>, Refusal> {
        let Some(takes) = self.takes(turn, open, model, token).await? else {
            return Ok(None);
        };
        if !takes.contains(&picture.media_type) {
            return Ok(Some(Err(Sight::NotTaken)));
        }
        self.shown(turn, open, picture).await
    }

    /// The kinds of file `model` takes, as its reagent says when it is asked:
    /// nothing else in the home knows. It is asked once for as long as the
    /// turn is carried, and again where it gave no answer: until it does it
    /// takes none.
    ///
    /// Whether it is shown a picture follows from this, whatever it said. So
    /// the turn has read what that drew on before the model is asked anything
    /// else, and what asks it then is told from that too.
    async fn takes(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        model: &Model,
        token: &Token,
    ) -> Result<Option<Vec<String>>, Refusal> {
        if let Some(takes) = turn.takes.get() {
            return Ok(Some(takes.clone()));
        }
        let Ok(raw) = brain::describes(model).and_then(|run| RawCall::of(&run)) else {
            return Ok(Some(Vec::new()));
        };
        let key = brain::describing(&open.idem);
        let Some(asked) = self
            .asks(turn, open, RunStart::NAME, raw, key, token)
            .await?
        else {
            return Ok(None);
        };
        let run = match asked {
            Ok(answer) => started(&answer).ok(),
            // Why it was not asked says as much as that it gave no answer.
            Err(why) => {
                let noted = self.has_read(turn, open, why.read().clone());
                if noted.await?.is_none() {
                    return Ok(None);
                }
                None
            }
        };
        let Some(run) = run else {
            return Ok(Some(Vec::new()));
        };
        let Some(Ran { end, read, .. }) = self.ended(turn, run, token).await? else {
            return Ok(None);
        };
        if self.has_read(turn, open, read).await?.is_none() {
            return Ok(None);
        }
        Ok(Some(match brain::takes(end) {
            Some(takes) => turn.takes.get_or_init(|| takes).clone(),
            None => Vec::new(),
        }))
    }

    /// Writes down that the turn has read `read`, before anything is done with
    /// it. None when the turn is at the step `open` no more.
    async fn has_read(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        read: ScopeSet,
    ) -> Result<Option<()>, Refusal> {
        let of = open.clone();
        self.write(turn, move |_, _, turns| turns.note_read(&of, &read))
            .await
    }

    /// The bytes of `picture`, or that they are gone, where its file is no
    /// more the one that was looked at. None when the turn is over. Either
    /// tells of the file that is there now, so the turn has read what that
    /// drew on before anybody is told.
    async fn shown(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        picture: &Picture,
    ) -> Result<Option<Result<Vec<u8>, Sight>>, Refusal> {
        let looked = picture.path.clone();
        let found = self.read(turn, move |engine, rows| {
            match engine.opus.files().at(rows, &looked) {
                Ok(file) => Ok(Some(file)),
                // It ends no turn that the file is gone.
                Err(why) if why.class == Class::NotFound => Ok(None),
                Err(why) => Err(why),
            }
        });
        let Some(found) = found.await? else {
            return Ok(None);
        };
        let Some(file) = found else {
            return Ok(Some(Err(Sight::Gone)));
        };
        let (of, drew_on) = (open.clone(), file.drew_on);
        let noted = self.write(turn, move |_, _, turns| turns.note_read(&of, &drew_on));
        if noted.await?.is_none() {
            return Ok(None);
        }
        let blob = file.blob;
        if file.revision != picture.revision || blob.digest != picture.hash {
            return Ok(Some(Err(Sight::Gone)));
        }
        match self.blobs.read(&blob).await {
            Ok(bytes) => Ok(Some(Ok(bytes))),
            Err(why) if matches!(why.class, Class::NotFound | Class::Corrupt) => {
                Ok(Some(Err(Sight::Gone)))
            }
            Err(why) => Err(why),
        }
    }

    /// Asks the program that thinks for the turn: opens its session if this
    /// carrying has none, tells it the question or what its calls came to,
    /// and listens until it calls, answers or fails. None when the turn is
    /// at this step no more, or `token` was cancelled.
    ///
    /// What it is told as a post is written down before it is said, and
    /// named to the start that goes on with its session: a post the program
    /// has is listened for and never said again, and of one nobody knows it
    /// to have the turn says so and ends. An answer to a call is its to
    /// take only while it is the process that made the call. Any other is
    /// told what its calls came to in words, as a post.
    ///
    /// An answer to a call is words alone. The picture a call looked at goes
    /// in a post of its own beside it, and before it: so a program that takes
    /// a post in the middle of its turn has the picture by the time it reads
    /// the answer, and the answer says how it is seen by one that does not.
    /// The answer to that post is then the turn's.
    ///
    /// What this did for a step it has not landed yet is kept, so that one
    /// that is tried again says nothing twice.
    async fn thinks(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        (request, program, who, tools): (&BrainRequest, &Program, &Crewed, &[Tool]),
        mind: &mut Option<Mind>,
    ) -> Result<Option<Vec<TurnEvent>>, Refusal> {
        let failed = |why| self.program_failed(turn, why);
        if mind.is_none() {
            let goes_on = open.session.clone().map(|name| BrainSession {
                name,
                pending: open.posts.clone(),
            });
            let start = BrainStart {
                program: program.name.clone(),
                thread: turn.thread,
                model: program.model.clone(),
                effort: program.effort.clone(),
                access: program.access.clone(),
                goes_on,
                instructions: Some(format!(
                    "{}\n\nCYFR does not grant permission in a turn. A denial of a program prompt comes from CYFR.",
                    who.text
                )),
                tools: brain::for_program(tools)?,
            };
            let brain = match self.opus.programs().brain(&turn.claim(), start).await {
                Ok(brain) => brain,
                Err(why) if why.class == Class::Stale => return Ok(None),
                // It was told nothing yet: it is opened again as it was.
                Err(why) if arca::ran_over(&why) => return Err(why),
                Err(why) => return failed(why).await,
            };
            let began = brain.began().clone();
            *mind = Some(Mind {
                brain,
                // One that is new heard nothing.
                fresh: began.fresh,
                began: Some(began),
                noted: false,
                posts: Vec::new(),
                shown: None,
                made: BTreeSet::new(),
                denied: false,
                at: None,
            });
        }
        let Some(mind) = mind.as_mut() else {
            return Ok(None);
        };
        if !mind.noted {
            // Only what the program has is its to answer still. What nobody
            // knows it to have of this step stays named until the step says
            // so: an opening that comes before that is not to post it.
            let began = mind.brain.began();
            let mut posts = began.held.clone();
            if began.uncertain.contains(&open.idem) {
                posts.push(open.idem.clone());
            }
            let (of, session) = (open.clone(), began.session.clone());
            let (named, fresh) = (posts.clone(), mind.fresh);
            let given = mind.brain.drew_on();
            let noted = self.write(turn, move |_, _, turns| {
                turns.note_session(&of, &session, named, fresh, &given)
            });
            let noted = match noted.await {
                Err(why) if why == SESSION_LOST => return failed(why).await,
                noted => noted?,
            };
            if noted.is_none() {
                return Ok(None);
            }
            (mind.noted, mind.posts) = (true, posts);
        }
        if mind.at.as_ref().is_none_or(|at| at.seq != open.seq) {
            // How this process began, for the first it is told.
            let began = mind.began.clone();
            let has = |posts: &[String]| posts.contains(&open.idem);
            let telling = brain::telling(request, open.unheard);
            let own =
                |results: &[brain::Came<'_>]| results.iter().all(|it| mind.made.contains(it.call));
            // Whether it took what this step posts, and with that all its
            // turn began with. One it takes later, or holds from before,
            // may yet not be taken: that it heard it is written once it
            // answers or calls for it.
            let mut has_it = false;
            let told = match &telling.next {
                // It was told this before whoever told it was gone.
                _ if began.as_ref().is_some_and(|it| has(&it.held)) => Ok(Vec::new()),
                _ if began.as_ref().is_some_and(|it| has(&it.uncertain)) => {
                    return failed(brain::NOT_KNOWN_TOLD).await;
                }
                Next::Results(results) if own(results) => {
                    let sight = match telling.looks(Past::Heard) {
                        None => Ok(Sight::Older),
                        Some(look) => match self.shows(turn, open, mind, look).await? {
                            None => return Ok(None),
                            Some(sight) => sight,
                        },
                    };
                    let sight = match sight {
                        Ok(sight) => sight,
                        Err(why) => return failed(why).await,
                    };
                    let mut told = Vec::new();
                    for came in results {
                        let (content, is_error) = came.told(sight);
                        match mind.brain.answer(came.call, content, is_error).await {
                            Ok(posted) => told.push(posted),
                            Err(why) => return failed(why).await,
                        }
                        mind.made.remove(came.call);
                    }
                    Ok(told)
                }
                next => {
                    // One that goes on within this carrying heard all of it.
                    let past = match (&began, mind.fresh) {
                        (None, _) => Past::Heard,
                        (Some(_), true) => Past::Whole,
                        (Some(_), false) => Past::Unheard,
                    };
                    let look = telling.looks(past);
                    let seen = match look {
                        None => Err(Sight::Older),
                        Some(look) => match self.shown(turn, open, look.picture).await? {
                            None => return Ok(None),
                            Some(seen) => seen,
                        },
                    };
                    let sight = seen.as_ref().err().copied().unwrap_or(Sight::Beside);
                    // As the wire writes it, in base64.
                    let beside = seen.as_ref().map_or(0, |bytes| bytes.len().div_ceil(3) * 4);
                    if self.posts(turn, open, mind, &open.idem).await?.is_none() {
                        return Ok(None);
                    }
                    let mut content = match next {
                        Next::Question(words) => {
                            words.iter().cloned().map(BrainBlock::Text).collect()
                        }
                        Next::Results(results) => {
                            vec![BrainBlock::Text(brain::in_words(results, sight))]
                        }
                    };
                    if let (Some(look), Ok(bytes)) = (look, seen) {
                        content.extend(look.blocks(bytes));
                    }
                    let post = BrainPost {
                        id: open.idem.clone(),
                        content,
                        context: telling.context(past, beside, sight),
                    };
                    let posted = mind.brain.post(post).await;
                    has_it = matches!(posted, Ok(BrainPosted::Taken));
                    posted.map(|posted| vec![posted])
                }
            };
            match told {
                Err(why) => return failed(why).await,
                Ok(told) => {
                    let no = told.into_iter().find_map(|it| match it {
                        BrainPosted::Refused(why) => Some(why.how),
                        BrainPosted::Taken | BrainPosted::Later => None,
                    });
                    if let Some(no) = no {
                        return failed(brain::not_taken(&no)).await;
                    }
                }
            }
            mind.began = None;
            turn.listens.store(true, Ordering::Relaxed);
            mind.at = Some(Thinking {
                seq: open.seq,
                hearing: mind.hearing(turn.turn),
                has_it,
                kept: None,
                notice: None,
                came: None,
            });
        }
        let Some(at) = mind.at.as_mut() else {
            return Ok(None);
        };
        if at.has_it {
            let of = open.clone();
            let noted = self.write(turn, move |_, _, turns| turns.note_heard(&of));
            if noted.await?.is_none() {
                return Ok(None);
            }
            at.has_it = false;
        }
        loop {
            if let Some(body) = at.notice {
                if self.program_notice(turn, body).await?.is_none() {
                    return Ok(None);
                }
                at.notice = None;
            }
            if let Some(came) = &at.came {
                turn.listens.store(false, Ordering::Relaxed);
                return Ok(Some(came.clone()));
            }
            let said = match at.kept.take() {
                Some(kept) => Some(kept),
                None => mind.brain.next().await,
            };
            if let Some(told @ BrainSaid::Rests { from: Some(_), .. }) = &said {
                // Whatever ends the turn from here on writes it down too, and
                // whoever takes it up again does.
                turn.falls_behind(&self.hand);
                at.kept = Some(told.clone());
                if self.catches_up(turn).await?.is_none() {
                    return Ok(None);
                }
                at.kept = None;
            }
            let events = match said {
                None => Some(brain::over()),
                Some(BrainSaid::Asks(question)) => {
                    let replied = match brain::rejection(&question) {
                        Some(reply) => mind.brain.reply(&question.question, &reply).await,
                        None if !mind.brain.question_is_open(&question.question) => continue,
                        None => Ok(BrainReplied::Refused),
                    };
                    match replied {
                        Ok(BrainReplied::Withdrawn) => continue,
                        Ok(replied) => {
                            at.notice = Some(brain::prompt_notice(&question));
                            mind.denied = replied == BrainReplied::Taken;
                            (!mind.denied).then(|| brain_failed(PROGRAM_PERMISSION_DENIED))
                        }
                        Err(why) => return failed(why).await,
                    }
                }
                Some(BrainSaid::Over(ended)) if ended.asked => {
                    at.notice = Some(brain::UNANSWERABLE_PROMPT);
                    Some(brain_failed(PROGRAM_PERMISSION_DENIED))
                }
                Some(said) => {
                    if let BrainSaid::Calls(call) = &said {
                        mind.made.insert(call.call.clone());
                    }
                    // What waited for its turn to end is given to it now.
                    if let BrainSaid::Rests { answered, stop, .. } = &said {
                        if let Some(shown) = &mut mind.shown {
                            shown.waits = false;
                        }
                        let denied = std::mem::take(&mut mind.denied);
                        if denied
                            && *stop == BrainStop::Cancelled
                            && at.hearing.cancelled_here(answered)
                        {
                            at.came = Some(brain_failed(PROGRAM_PERMISSION_DENIED));
                            continue;
                        }
                    }
                    at.hearing.hears(said)
                }
            };
            if let Some(events) = events {
                at.came = Some(events);
            }
        }
    }

    async fn program_failed(
        &self,
        turn: &Arc<Carrying>,
        why: Refusal,
    ) -> Result<Option<Vec<TurnEvent>>, Refusal> {
        if why.reason == PROGRAM_PERMISSION_DENIED.reason
            && self
                .program_notice(turn, brain::UNANSWERABLE_PROMPT)
                .await?
                .is_none()
        {
            return Ok(None);
        }
        Ok(Some(brain_failed(why)))
    }

    async fn program_notice(
        &self,
        turn: &Arc<Carrying>,
        body: &'static str,
    ) -> Result<Option<()>, Refusal> {
        let id = turn.turn;
        let key = format!("{id}:prompt:{}", Digest::of(body.as_bytes()));
        self.write(turn, move |_, _, turns| {
            turns.notice(&turns.turn(id)?, &key, body)
        })
        .await
    }

    /// Shows the program the picture of `look` in a post of its own, before
    /// it is told what the call came to, and answers how it sees it. None
    /// when the turn is at this step no more.
    async fn shows(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        mind: &mut Mind,
        look: &Look<'_>,
    ) -> Result<Option<Result<Sight, Refusal>>, Refusal> {
        // Nothing is posted past a post that waits for its turn to end.
        if mind.shown.as_ref().is_some_and(|shown| shown.waits) {
            return Ok(Some(Ok(Sight::Behind)));
        }
        let bytes = match self.shown(turn, open, look.picture).await? {
            None => return Ok(None),
            Some(Err(sight)) => return Ok(Some(Ok(sight))),
            Some(Ok(bytes)) => bytes,
        };
        let id = brain::showing(&open.idem);
        if self.posts(turn, open, mind, &id).await?.is_none() {
            return Ok(None);
        }
        let post = BrainPost {
            id: id.clone(),
            content: look.blocks(bytes).into(),
            context: Vec::new(),
        };
        let waits = match mind.brain.post(post).await {
            Err(why) => return Ok(Some(Err(why))),
            Ok(BrainPosted::Taken) => false,
            Ok(BrainPosted::Later) => true,
            Ok(BrainPosted::Refused(why)) if why.how == BrainNo::Uncertain => {
                return Ok(Some(Ok(Sight::Unknown)));
            }
            Ok(BrainPosted::Refused(_)) => {
                mind.posts.retain(|post| *post != id);
                return Ok(Some(Ok(Sight::NotTaken)));
            }
        };
        mind.shown = Some(Shown { post: id, waits });
        Ok(Some(Ok(if waits { Sight::Later } else { Sight::Beside })))
    }

    /// Writes down that `post` is about to be posted. None when the turn is
    /// at the step `open` no more.
    async fn posts(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        mind: &mut Mind,
        post: &str,
    ) -> Result<Option<()>, Refusal> {
        let (of, named) = (open.clone(), post.to_owned());
        let noted = self.write(turn, move |_, _, turns| turns.note_post(&of, &named));
        let noted = noted.await?;
        if noted.is_some() && !mind.posts.iter().any(|it| it == post) {
            mind.posts.push(post.to_owned());
        }
        Ok(noted)
    }

    /// Asks the Gate for `name` under `key`, as the turn, and answers what it
    /// says. None when `token` was cancelled. The step `open` may have asked for
    /// it before, and the Gate is told since when. It fails where that is still
    /// being answered, and where the Gate met trouble before the call's owner
    /// had it: then it is asked again as it was.
    async fn asks(
        &self,
        turn: &Arc<Carrying>,
        open: &Open,
        name: OpName,
        raw: RawCall,
        key: String,
        token: &Token,
    ) -> Result<Option<Outcome>, Refusal> {
        let step = Caller::Turn(turn.claim());
        let raw = RawCall {
            idem: Some(key),
            first_at: Some(open.at),
            ..raw
        };
        let gate = self.sanctum.gate();
        let answer = either(gate.dispatch(&step, name, raw), token.cancelled());
        match answer.await {
            None => Ok(None),
            Some(Err(why)) if is_being_made(why.refusal()) || is_undone(&why) => {
                Err(why.refusal().clone())
            }
            Some(answer) => Ok(Some(answer)),
        }
    }

    /// Makes a call as the step `open`, by its name. One that starts a run
    /// is answered by the run's end.
    ///
    /// Whoever does this may be gone before the call is answered, and the
    /// turn may have ended. What it started is ended with the turn all the
    /// same, by the key it was asked for under.
    async fn calls(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        name: OpName,
        raw: RawCall,
        omitted_history: bool,
        token: &Token,
    ) -> Result<Option<Came>, Refusal> {
        let starts = name == RunStart::NAME;
        let key = open.idem.clone();
        let decl = self.sanctum.gate().catalog().operation(&name);
        // One that only reads may be made as often as anyone likes.
        let does = decl.is_some_and(|decl| decl.replay != Replay::Safe);
        if does && !open.handed_out {
            let of = open.clone();
            let noted = self.write(turn, move |_, _, turns| turns.hand_out(&of));
            if noted.await?.is_none() {
                return Ok(None);
            }
        }
        let answer = match self.asks(turn, open, name, raw, key, token).await? {
            None => return Ok(None),
            Some(Err(why)) => {
                // That it is not known is told from what refused it.
                let is_lost = does && open.handed_out && says_nothing_of_the_first(why.refusal());
                let why = match is_lost {
                    true => GateRejection::from(LOST).told_from(why.read().clone()),
                    false => why,
                };
                return Ok(Some(Came::Refused(why)));
            }
            Some(Ok(answered)) => answered,
        };
        if !starts {
            return Ok(Some(Came::Answered(answer)));
        }
        let run = match started(&answer) {
            Ok(run) => run,
            Err(why) => return Ok(Some(Came::Refused(why.into()))),
        };
        let of = open.clone();
        let noted = self.write(turn, move |_, _, turns| {
            turns.note(&of, run, omitted_history)
        });
        match noted.await? {
            Some(()) => Ok(self.ended(turn, run, token).await?.map(Came::Ran)),
            // The turn has ended, and the run with it.
            None => Ok(None),
        }
    }

    /// How `run` ended, once it has.
    async fn ended(
        &self,
        turn: &Arc<Carrying>,
        run: RunId,
        token: &Token,
    ) -> Result<Option<Ran>, Refusal> {
        let mut heads = [RUN_ENDED, EVENTS].map(|head| self.store().signal(head));
        loop {
            // What happens after this is heard below.
            for head in &mut heads {
                head.borrow_and_update();
            }
            let seen = self.read(turn, move |engine, rows| {
                let runs = engine.opus.runs();
                let Some(view) = runs.get(rows, run)? else {
                    return Ok(None);
                };
                // It is asked of one that is over alone.
                let why = match view.state {
                    RunState::Ended(_) => {
                        let moved = runs.moved(rows, run)?.is_some();
                        (moved, runs.not_allowed(rows, run)?)
                    }
                    _ => (false, None),
                };
                Ok(Some((view, why)))
            });
            match seen.await? {
                None => return Ok(None),
                Some(None) => return Ok(Some(Ran::unknown())),
                Some(Some((view, (moved, not_allowed)))) => {
                    if let RunState::Ended(end) = view.state {
                        return Ok(Some(Ran {
                            end,
                            read: view.read_scopes,
                            moved,
                            not_allowed,
                        }));
                    }
                }
            }
            if token.is_cancelled() {
                return Ok(None);
            }
            let [run_ended, changed] = &mut heads;
            let rises = either(run_ended.changed(), changed.changed());
            either(rises, token.cancelled()).await;
        }
    }

    /// Makes the write the step `open` is, in the transaction that lands
    /// it: what the turn writes into its own thread, and what it says,
    /// places or writes where others read. That one is judged there against
    /// whoever sits in the thread then, by the person's own seat.
    async fn writes(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        token: &Token,
    ) -> Result<Option<Landed>, Refusal> {
        let (carried, of) = (turn.clone(), open.clone());
        self.commits_step(turn, token, move |engine, tx, turns, row| {
            let step = Turns::speaking(&of, &row, carried.fence);
            let event = engine.written(tx, turns, &carried, &step, &of.work)?;
            turns.land(row, &of, vec![event])
        })
        .await
    }

    /// What the write `work` comes to in `tx`.
    fn written(
        &self,
        tx: &WriteTx<'_>,
        turns: &Turns<'_, '_, '_>,
        turn: &Carrying,
        step: &OpenStep,
        work: &Work,
    ) -> Result<TurnEvent, Refusal> {
        match work {
            Work::Say { call, thread, line } => {
                let digest = Aloud::said(*thread, line);
                self.aloud(
                    tx,
                    turns,
                    (turn, step),
                    (call, *thread, digest),
                    |shared, clear| {
                        let message = Aloud::say(shared, clear, step, line.clone())?;
                        let message = message.to_string();
                        Ok(done(call, "said", [("message", message.as_str().into())]))
                    },
                )
            }
            Work::Put(spec) => match spec.place {
                Place::Own => {
                    let by = (step.person, step.turn, step.via.map(|(id, _)| id));
                    let thread = ThreadRef::Own(turn.thread);
                    let put = Tiles::put(turns.rows, thread, by, &spec.tiles, &step.read)?;
                    Ok(put_down(&spec.call, put))
                }
                Place::Beside(thread) => {
                    let digest = Aloud::put(thread, &spec.tiles)?;
                    let asked = (&spec.call, thread, digest);
                    self.aloud(tx, turns, (turn, step), asked, |shared, clear| {
                        let put = Aloud::puts(shared, clear, step, &spec.tiles)?;
                        Ok(put_down(&spec.call, put))
                    })
                }
            },
            Work::Brain(_) | Work::Tool(_) => Err(UNREADABLE),
        }
    }

    /// The seat of `turn`'s person in `thread` as `tx` has it, or none when
    /// they sit there no more: whatever they allowed, nothing is said by a
    /// seat that is gone.
    fn seated<'x>(
        &self,
        tx: &WriteTx<'x>,
        turn: &Carrying,
        thread: SharedThreadId,
    ) -> Result<Option<arca::SeatCheck<'x>>, Refusal> {
        let claim = turn.execution();
        let seat = self
            .sanctum
            .seat_execution(tx, turn.person, claim, turn.standing, thread);
        match seat {
            Ok(seat) => Ok(Some(seat)),
            Err(why) if why.class == Class::NotFound => Ok(None),
            Err(why) => Err(why),
        }
    }

    /// What the step `step` is about to write where others read, of
    /// exactly `digest`, with all its turn drew on.
    fn said(&self, turns: &Turns<'_, '_, '_>, step: &OpenStep, digest: Digest) -> Said {
        Said {
            by: Actor::Turn {
                id: step.turn,
                person: step.person,
            },
            fence: step.fence,
            code: asking::aqua(turns.rows.scope()),
            read_scopes: step.read.clone(),
            digest,
        }
    }

    /// Clears what `digest` is of for `thread` in `tx`, and writes it with
    /// the clearance if everyone seated there could have read what it draws
    /// on, or its person allowed it. Nothing is written otherwise, and the
    /// turn is told that the write is held.
    fn aloud<'x>(
        &self,
        tx: &WriteTx<'x>,
        turns: &Turns<'_, '_, '_>,
        (turn, step): (&Carrying, &OpenStep),
        (call, thread, digest): (&CallId, SharedThreadId, Digest),
        write: impl FnOnce(&arca::SharedTx<'_, 'x>, sanctum::Cleared<'x>) -> Result<TurnEvent, Refusal>,
    ) -> Result<TurnEvent, Refusal> {
        let Some(seat) = self.seated(tx, turn, thread)? else {
            return Ok(refused(call, NOT_SEATED));
        };
        let shared = tx.shared(&seat);
        let said = self.said(turns, step, digest);
        match self.sanctum.flow().clear(&shared, &said)? {
            Clearance::Cleared(clear) => write(&shared, clear),
            Clearance::Wider(widening) => Ok(TurnEvent::WriteHeld {
                call: call.clone(),
                widening,
            }),
        }
    }
}

/// Whoever leaves a turn while its program is listened to does not know what
/// that said that they did not come to hear. So what the turn has read by it is
/// still to be written, however they leave: whoever takes the turn up again
/// goes on with the same session.
struct Leaves<'c>(&'c Carrying, &'c Hand);

impl Drop for Leaves<'_> {
    fn drop(&mut self) {
        let Self(turn, hand) = self;
        if turn.listens.swap(false, Ordering::Relaxed) {
            turn.falls_behind(hand);
        }
    }
}

/// How whoever carried a turn leaves it.
enum Left {
    /// It has no step open, and may go on: it waits for its person.
    Idle,
    /// It ended, another has it, or the home is closing.
    Over,
}

/// The program that thinks for a turn, for as long as one carries it on.
struct Mind {
    brain: Brain,
    /// Whether its session is new, or another than its turn had: it heard
    /// nothing of what was said in the thread then.
    fresh: bool,
    /// How it began, until it was told the first thing.
    began: Option<BrainBegan>,
    /// Whether its session is written down with its turn.
    noted: bool,
    /// The posts of its session nobody knows it to have answered, as they
    /// are written down with its turn.
    posts: Vec<String>,
    /// The picture it was shown last in a post of its own.
    shown: Option<Shown>,
    /// The calls this process made and was not told of yet.
    made: BTreeSet<String>,
    /// The native turn took a turned-down prompt, until it rests.
    denied: bool,
    /// The step it thinks for.
    at: Option<Thinking>,
}

/// A picture a program was given in a post of its own.
struct Shown {
    post: String,
    /// Whether the program takes it only once its turn is over, and that is
    /// not yet.
    waits: bool,
}

impl Mind {
    /// What `turn` listens for of it.
    fn hearing(&self, turn: prima::TurnId) -> Hearing {
        let shown = self.shown.as_ref().map(|shown| shown.post.clone());
        Hearing::of(self.waited_for(turn), shown)
    }

    /// The posts of `turn`'s own that its program is to answer: what this
    /// turn posted to it, and what it has of this turn's from before. Those
    /// of an earlier turn that it still has are not among them.
    fn waited_for(&self, turn: prima::TurnId) -> Vec<String> {
        let own = format!("{turn}:");
        let posts = self.posts.iter().filter(|post| post.starts_with(&own));
        posts.cloned().collect()
    }
}

/// One step a program thinks for, once it was told what that asks.
struct Thinking {
    seq: u64,
    hearing: Hearing,
    /// Whether the program took what this step posted, and that is still to
    /// be written down.
    has_it: bool,
    /// What the program said last, until what follows from it for the turn is
    /// written down: nothing it says after is heard before that.
    kept: Option<BrainSaid>,
    /// A turned-down prompt that still needs to be written to the thread.
    notice: Option<&'static str>,
    /// What it came to, until that has landed.
    came: Option<Vec<TurnEvent>>,
}

/// Has a model that no key fits be told from one whose person had it asked
/// somewhere else, with how to undo that.
fn asked_elsewhere(why: &mut Refusal, moved: bool) {
    const ELSEWHERE: Refusal = Refusal::new(
        Class::SetupRequired,
        Reason::new("model_key_elsewhere"),
        "No key fitted where this model was asked, at the address you set for it. If somebody \
         shared a key with you, they may have ended that. Add one for that address, or undo the \
         change on the reagent’s page under Entries.",
    );
    if moved && why.reason == Reason::new(NO_KEY) {
        *why = ELSEWHERE;
    }
}

/// Has a model that was not asked, since its person did not allow that, be told
/// from one whose provider was. What a reagent makes of it is its own.
fn was_not_allowed(why: &mut Refusal, not_allowed: Option<NotAllowed>) {
    *why = match not_allowed {
        None => return,
        Some(NotAllowed::Denied) => Refusal::new(
            Class::Forbidden,
            Reason::new("model_denied_by_person"),
            "Your person said no to what the model needed.",
        ),
        Some(NotAllowed::Unanswered) => Refusal::new(
            Class::Timeout,
            Reason::new("model_unanswered_by_person"),
            "Your person did not answer the card for what the model needed.",
        ),
    };
}

fn brain_failed(why: Refusal) -> Vec<TurnEvent> {
    vec![TurnEvent::BrainDone(BrainEnd::Failed(why))]
}

const NOT_SEATED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("thread_not_found"),
    "There is no such thread.",
);

/// What a write of the turn's own came to: one answer, and its members.
fn done<const N: usize>(call: &CallId, answer: &str, members: [(&str, Value); N]) -> TurnEvent {
    TurnEvent::ToolResult {
        call: call.clone(),
        result: ToolOutcome::of(object([(answer, object(members))])),
        read: ScopeSet::new(),
    }
}

/// What a brain is told of the tiles it put.
fn put_down(call: &CallId, put: Put) -> TurnEvent {
    let at = |at: usize| Value::from(at as u64);
    match put {
        Put::Done(tiles) => {
            let tiles = tiles.into_iter().map(|it| {
                object([
                    ("tile", it.tile.to_string().as_str().into()),
                    ("key", it.key.as_str().into()),
                    ("revision", it.revision.into()),
                ])
            });
            done(call, "put", [("tiles", Value::List(tiles.collect()))])
        }
        Put::Stale {
            at: entry,
            tile,
            revision,
        } => done(
            call,
            "stale",
            [
                ("at", at(entry)),
                ("tile", tile.to_string().as_str().into()),
                ("revision", revision.into()),
            ],
        ),
        Put::Refused { at: entry, why } => done(
            call,
            "refused",
            [("at", at(entry)), ("why", (&*why.message).into())],
        ),
    }
}

fn refused(call: &CallId, why: Refusal) -> TurnEvent {
    TurnEvent::ToolResult {
        call: call.clone(),
        result: ToolOutcome::Refused(why),
        read: ScopeSet::new(),
    }
}

/// Whether the Gate refused a call since the same one is being answered: it
/// was made before whoever makes it now started over.
fn is_being_made(why: &Refusal) -> bool {
    why.stage == Stage::Once && why.class == Class::Unavailable
}

/// Whether the Gate had no time to decide of a call, and so decided nothing.
fn is_undone(why: &GateRejection) -> bool {
    why.says_nothing() && arca::ran_over(why.refusal())
}

/// Whether `why` refused a call before the Gate looked whether the same one was
/// made before. Who asks may have left the thread it reached since, and is told
/// of their own turn's call and of nothing that is there.
fn says_nothing_of_the_first(why: &Refusal) -> bool {
    !matches!(why.stage, Stage::Once | Stage::Recorded | Stage::Handler)
}

/// Whether the same thing may well be done a little later.
pub(crate) fn may_pass(why: &Refusal) -> bool {
    matches!(why.class, Class::Unavailable | Class::Timeout)
}

/// Does `work`, again for a while where it cannot be done just now.
pub(crate) async fn tries<T, F>(work: impl Fn() -> F) -> Result<T, Refusal>
where
    F: Future<Output = Result<T, Refusal>>,
{
    let mut failures = 0;
    loop {
        match work().await {
            Err(why) if may_pass(&why) => {
                let Some(wait) = retry(failures) else {
                    return Err(why);
                };
                failures += 1;
                sleep(wait).await;
            }
            done => return done,
        }
    }
}

/// What `a` comes to, or none when `b` was ready first.
pub(crate) async fn either<A: Future>(a: A, b: impl Future) -> Option<A::Output> {
    let (mut a, mut b) = (pin!(a), pin!(b));
    std::future::poll_fn(|cx| match a.as_mut().poll(cx) {
        Poll::Ready(done) => Poll::Ready(Some(done)),
        Poll::Pending => b.as_mut().poll(cx).map(|_| None),
    })
    .await
}

/// What was done, or none when the turn is no more at the step it was done
/// by: it was stopped or taken over, or somebody else landed that step.
fn unless_over<T>(done: Result<T, Refusal>) -> Result<Option<T>, Refusal> {
    match done {
        Err(why) if why.class == Class::Stale => Ok(None),
        done => done.map(Some),
    }
}

fn arguments(call: &ToolCall) -> Result<RawCall, Refusal> {
    let args = call.document()?;
    RawCall::of(&args)
}

/// The run a call that starts one was answered with.
fn started(answer: &Answered) -> Result<RunId, Refusal> {
    let started = serde_json::from_str(answer.get());
    let RunStartAnswer::Started { run } = started.map_err(|_| UNREADABLE)?;
    Ok(run)
}

/// What a call that was made for `work` came to, as what happened to the
/// turn.
fn said(work: &Work, came: Came) -> Vec<TurnEvent> {
    match work {
        Work::Tool(call) => vec![tool_said(call, came)],
        _ => brain_said(came),
    }
}

/// What a brain that was asked as a run said, or why it said nothing, with
/// all that was told from: its turn has read that.
fn brain_said(came: Came) -> Vec<TurnEvent> {
    let ((moved, not_allowed), answer, read) = match came {
        Came::Ran(Ran {
            end,
            read,
            moved,
            not_allowed,
        }) => ((moved, not_allowed), end.returned(), read),
        Came::Refused(why) => (
            (false, None),
            Err(why.refusal().clone()),
            why.read().clone(),
        ),
        // A brain is called by a run, which is answered by its end.
        Came::Answered(answered) => ((false, None), Err(UNREADABLE), answered.read),
    };
    let mut said = vec![TurnEvent::BrainDrew(read)];
    said.extend(match answer {
        Ok(answer) => heard(&json::write(&answer)),
        Err(why) => brain_failed(why),
    });
    if let Some(TurnEvent::BrainDone(BrainEnd::Failed(why))) = said.last_mut() {
        asked_elsewhere(why, moved);
        was_not_allowed(why, not_allowed);
    }
    said
}

/// The picture `call` looked at, if it is one that looks and was answered
/// what `answer` says.
fn looked(call: &ToolCall, answer: &Value) -> Option<Picture> {
    if call.operation != FileLook::NAME.as_str() {
        return None;
    }
    let args: FileLookArgs = serde_json::from_str(&call.args).ok()?;
    let FileLookAnswer::Picture {
        revision,
        blob,
        media_type,
        ..
    } = serde_json::from_str(&json::write(answer)).ok()?;
    Some(Picture {
        path: args.path,
        revision: Revision(revision),
        hash: Digest::parse(&blob).ok()?,
        media_type,
    })
}

/// What `call` came to that was answered `answer`.
fn answered(call: &ToolCall, answer: Value) -> ToolOutcome {
    let picture = looked(call, &answer);
    match (ToolOutcome::of(answer), picture) {
        (ToolOutcome::Done(answer), Some(picture)) => ToolOutcome::Looked { answer, picture },
        (outcome, _) => outcome,
    }
}

/// The card a call was answered with in place of being done: its person is
/// asked first.
fn asked(answer: &Value) -> Option<CardId> {
    let asked = answer
        .as_object()
        .filter(|it| it.len() == 1)?
        .get("asked")?;
    let card = asked.as_object().filter(|it| it.len() == 1)?.get("card")?;
    card.as_text()?.parse().ok()
}

fn tool_said(call: &ToolCall, came: Came) -> TurnEvent {
    let (result, read) = match came {
        Came::Ran(Ran { end, read, .. }) => {
            let result = end.returned().map_or_else(unsure, ToolOutcome::of);
            (result, read)
        }
        Came::Answered(answered) => {
            let answer: Result<Value, _> = json::read(answered.get().as_bytes());
            if let Some(card) = answer.as_ref().ok().and_then(asked) {
                return TurnEvent::CardRaised {
                    call: call.id.clone(),
                    card,
                    read: answered.read,
                };
            }
            let result = answer.map(|answer| self::answered(call, answer));
            (result.unwrap_or(ToolOutcome::Uncertain), answered.read)
        }
        Came::Refused(why) => (unsure(why.refusal().clone()), why.read().clone()),
    };
    TurnEvent::ToolResult {
        call: call.id.clone(),
        result,
        read,
    }
}

/// Whoever says that something may have happened is not taken to say that it
/// did not.
fn unsure(why: Refusal) -> ToolOutcome {
    match why.class {
        Class::Uncertain => ToolOutcome::Uncertain,
        _ => ToolOutcome::Refused(why),
    }
}

#[cfg(test)]
mod tests {
    use prima::{AthanorId, ScopeId};

    use super::*;

    /// What a model drew on to answer is its turn's to have read: the run
    /// that asked it says so, and the turn is told before the answer.
    #[test]
    fn what_a_brain_s_run_drew_on_is_told_to_its_turn_with_its_answer() {
        let lent = ScopeSet::from_iter([ScopeId::Athanor(AthanorId::mint(1, [2; 10]))]);
        let answer = r#"{"ok":{"model":"m","content":[{"text":"Hello."}],"stop-reason":"end-turn","usage":{"input-tokens":1,"output-tokens":1,"cache-read-tokens":0,"cache-write-tokens":0}}}"#;
        let answer = json::read(answer.as_bytes()).unwrap();
        let said = brain_said(Came::Ran(Ran {
            end: RunEnd::Completed(answer),
            read: lent.clone(),
            ..Ran::unknown()
        }));
        assert_eq!(said[0], TurnEvent::BrainDrew(lent.clone()));
        let ends = TurnEvent::BrainDone(BrainEnd::Said("Hello.".to_owned()));
        assert_eq!(said.last(), Some(&ends));
        // Why one failed is told from the same.
        let failed = brain_said(Came::Ran(Ran {
            read: lent.clone(),
            ..Ran::unknown()
        }));
        assert_eq!(failed[0], TurnEvent::BrainDrew(lent));
        assert!(matches!(
            failed[1..],
            [TurnEvent::BrainDone(BrainEnd::Failed(_))]
        ));
    }

    #[test]
    fn a_model_no_key_fits_is_told_apart_where_its_person_changed_its_address() {
        let said = |kind: &str, moved: bool| {
            let answer =
                format!(r#"{{"err":{{"kind":"{kind}","message":"No.","provider":null}}}}"#);
            let said = brain_said(Came::Ran(Ran {
                end: RunEnd::Completed(json::read(answer.as_bytes()).unwrap()),
                read: ScopeSet::new(),
                moved,
                not_allowed: None,
            }));
            let Some(TurnEvent::BrainDone(BrainEnd::Failed(why))) = said.last() else {
                panic!("{said:?}")
            };
            (
                why.reason.as_str().to_owned(),
                why.message.clone().into_owned(),
            )
        };
        let (reason, message) = said("secret-denied", true);
        assert_eq!(reason, "model_key_elsewhere");
        assert_eq!(
            message,
            "No key fitted where this model was asked, at the address you set for it. If \
             somebody shared a key with you, they may have ended that. Add one for that address, \
             or undo the change on the reagent’s page under Entries."
        );
        assert_eq!(said("secret-denied", false).0, NO_KEY);
        assert_eq!(said("overloaded", true).0, "model_unavailable");
    }
}
