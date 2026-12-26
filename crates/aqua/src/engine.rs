// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Carries a turn on: does the step it is at, says what came of it, and
//! again, until the turn has ended.
//!
//! Everything it knows of the turn it reads from the turn's rows, so one
//! that starts over goes on where the last one was, under the same keys.
//!
//! What cannot be done just now, on a disk that is full or while a call is
//! still being answered, is tried again here for a while, and then the turn
//! ends. It is no fault of the home's, which would end with too many of them
//! for everybody.

use std::future::Future;
use std::pin::pin;
use std::sync::{Arc, Mutex, PoisonError};
use std::task::Poll;
use std::time::Duration;

use aqua_core::{BrainEnd, StopReason, ToolCall, ToolOutcome, TurnEvent, heard};
use arca::{AthanorRead, AthanorTx, Head, Lane, Store, WriteTx};
use opus::ops::{RunStart, RunStartAnswer};
use opus::{Opus, RunEnd, RunState};
use prima::json::{self, Value};
use prima::task::{Exit, Token};
use prima::{
    Class, Generation, OpName, Operation as _, Reason, Refusal, RunId, ScopeSet, Stage, StandingId,
};
use sanctum::{Answered, Caller, RawCall, Sanctum, TurnClaim};
use tokio::time::sleep;

use crate::brain;
use crate::hand::{Doing, Hand};
use crate::tables::EVENTS;
use crate::turns::{self, BEING_STOPPED, Begun, Carrying, Landed, Open, Turns, Work};

/// Rises when a run ends.
const RUN_ENDED: Head = Head::new("opus.run.ended");

const NO_SUCH_TOOL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_found"),
    "There is no such tool.",
);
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
    Ran(RunEnd, ScopeSet),
    /// It was answered at once.
    Answered(Answered),
    Refused(Refusal),
}

#[derive(Clone)]
pub(crate) struct Engine {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) opus: Arc<Opus>,
    pub(crate) hand: Hand,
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
            opus: &self.opus,
            hand: &self.hand,
        }
    }

    /// Carries `turn` on in the background.
    pub(crate) fn start(&self, turn: Begun) {
        let Begun { carrying, held } = turn;
        // It is somebody's until one who carries it on is through with it,
        // however often that takes another start.
        let begun = Arc::new(Mutex::new(Some(held)));
        let (engine, turn) = (self.clone(), Arc::new(carrying));
        let work = move |token: Token| {
            let (engine, turn, begun) = (engine.clone(), turn.clone(), begun.clone());
            // And that one's for as long as they are there, and no longer.
            let carries = engine.hand.take(Doing::Carrying(turn.turn));
            let carried = async move {
                let _carries = carries;
                let exit = engine.carry(&turn, &token).await;
                if exit == Exit::Done {
                    *begun.lock().unwrap_or_else(PoisonError::into_inner) = None;
                }
                exit
            };
            Box::pin(carried) as prima::task::BoxFuture<'static, Exit>
        };
        self.sanctum.tasks().run("aqua.turn", Box::new(work));
    }

    async fn carry(&self, turn: &Arc<Carrying>, token: &Token) -> Exit {
        // Before anything is read, so that a right that ends is either
        // refused there or heard of here.
        let revoked = self.sanctum.watch_execution(turn.person, turn.standing);
        let stops = token.or(&revoked);
        let (mut failures, mut at) = (0, turn.fence());
        let over = loop {
            let why = match self.steps(turn, &stops).await {
                Ok(()) if !revoked.is_cancelled() => return Exit::Done,
                Ok(()) => break StopReason::StandingEnded,
                Err(why) => why,
            };
            match why.class {
                // Whoever has the home now ends what this one left.
                Class::NotOwner => return Exit::Done,
                Class::Unauthenticated => break StopReason::StandingEnded,
                _ if !may_pass(&why) => break StopReason::Abandoned,
                _ => {}
            }
            // One that has come further since has not failed at that yet.
            if turn.fence() != at {
                (failures, at) = (0, turn.fence());
            }
            let Some(wait) = retry(failures) else {
                break StopReason::Abandoned;
            };
            failures += 1;
            either(sleep(wait), stops.cancelled()).await;
            if token.is_cancelled() {
                return Exit::Done;
            }
        };
        self.ends(turn, over, token).await
    }

    /// Ends `turn` for `why`, as soon as that can be written. One of which it
    /// cannot for so long is left as one is that the home was closed on: the
    /// next message in its thread ends it, or the next stop of it.
    async fn ends(&self, turn: &Arc<Carrying>, why: StopReason, token: &Token) -> Exit {
        let mut failures = 0;
        while let Err(why) = self.gives_up(turn, why).await {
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
    async fn gives_up(&self, turn: &Arc<Carrying>, why: StopReason) -> Result<(), Refusal> {
        let id = turn.turn;
        let ended = self.end(turn, turn.fence(), move |turns| turns.give_up(id, why));
        match ended.await {
            Ok(Some(Some(next))) => self.start(next),
            Ok(Some(None) | None) => {}
            Err(why) if why.class == Class::Unauthenticated => {}
            Err(why) => return Err(why),
        }
        Ok(())
    }

    async fn steps(&self, turn: &Arc<Carrying>, token: &Token) -> Result<(), Refusal> {
        loop {
            let id = turn.turn;
            let open = self.read(turn, turn.fence(), move |_, rows| turns::open(rows, id));
            let Some(Some(open)) = open.await? else {
                return Ok(());
            };
            let open = Arc::new(open);
            let Some(events) = self.does(turn, &open, token).await? else {
                return Ok(());
            };
            match self.lands(turn, &open, events, token).await? {
                Some(Landed::At(fence)) => turn.comes_to(fence),
                Some(Landed::Ended(next)) => {
                    if let Some(next) = next {
                        self.start(next);
                    }
                    return Ok(());
                }
                None => return Ok(()),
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
        loop {
            let (of, events) = (open.clone(), events.clone());
            let landed = self.write(turn, open.fence, move |turns| turns.land(&of, events));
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

    /// Runs `f` on the rows of `turn`'s person, opened by its step of
    /// `fence`. None when it is at that step no more.
    async fn read<T: Send + 'static>(
        &self,
        turn: &Arc<Carrying>,
        fence: Generation,
        f: impl FnOnce(&Self, &AthanorRead<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<Option<T>, Refusal> {
        let (engine, turn) = (self.clone(), turn.clone());
        let read = self.store().read(move |tx| {
            let (sanctum, step) = (&engine.sanctum, turn.step(fence));
            let grant = sanctum.enter_execution(tx, turn.person, step, turn.standing)?;
            f(&engine, &tx.athanor(&grant))
        });
        unless_over(read.await)
    }

    /// The same, for writing what happens to the turn.
    async fn write<T: Send + 'static>(
        &self,
        turn: &Arc<Carrying>,
        fence: Generation,
        f: impl FnOnce(&Turns<'_, '_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<Option<T>, Refusal> {
        self.write_in(Lane::Normal, turn, fence, turn.standing, f)
            .await
    }

    /// The same, for ending the turn. It is written before what waits to be
    /// done, and takes nothing but the person's place in the home: what a
    /// standing started is ended when that standing acts no more.
    async fn end<T: Send + 'static>(
        &self,
        turn: &Arc<Carrying>,
        fence: Generation,
        f: impl FnOnce(&Turns<'_, '_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<Option<T>, Refusal> {
        self.write_in(Lane::Control, turn, fence, None, f).await
    }

    async fn write_in<T: Send + 'static>(
        &self,
        lane: Lane,
        turn: &Arc<Carrying>,
        fence: Generation,
        standing: Option<StandingId>,
        f: impl FnOnce(&Turns<'_, '_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<Option<T>, Refusal> {
        let (engine, turn) = (self.clone(), turn.clone());
        let written = self.store().write(lane, move |tx| {
            let (sanctum, step) = (&engine.sanctum, turn.step(fence));
            let grant = sanctum.enter_execution(tx, turn.person, step, standing)?;
            f(&engine.turns(tx, &tx.athanor(&grant)))
        });
        unless_over(written.await)
    }

    /// Does one step, and answers what that is to its turn. None when the
    /// turn is at it no more, or `token` was cancelled.
    async fn does(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        token: &Token,
    ) -> Result<Option<Vec<TurnEvent>>, Refusal> {
        let (name, raw) = match &open.work {
            Work::Brain(request) => {
                let raw = brain::run(request).and_then(|run| RawCall::of(&run));
                (Ok(RunStart::NAME), raw)
            }
            Work::Tool(call) => (
                OpName::parse(&call.operation).ok_or(NO_SUCH_TOOL),
                arguments(call),
            ),
        };
        let came = match (name, raw) {
            (Err(why), _) | (_, Err(why)) => Some(Came::Refused(why)),
            (Ok(name), Ok(raw)) => self.calls(turn, open, name, raw, token).await?,
        };
        Ok(came.map(|came| match &open.work {
            Work::Brain(_) => brain_said(came),
            Work::Tool(call) => vec![tool_said(call, came)],
        }))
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
        token: &Token,
    ) -> Result<Option<Came>, Refusal> {
        if let Some(run) = open.run {
            // It was started before whoever did this started over.
            return self.ended(turn, open, run, token).await;
        }
        let starts = name == RunStart::NAME;
        let step = Caller::Turn(TurnClaim::new(
            turn.turn,
            open.fence,
            turn.person,
            turn.standing,
        ));
        let raw = RawCall {
            idem: Some(open.idem.clone()),
            ..raw
        };
        let gate = self.sanctum.gate();
        let answer = either(gate.dispatch(&step, name, raw), token.cancelled());
        let answer = match answer.await {
            None => return Ok(None),
            Some(Ok(answered)) => answered,
            Some(Err(why)) if is_being_made(why.refusal()) => {
                return Err(why.refusal().clone());
            }
            Some(Err(why)) => return Ok(Some(Came::Refused(why.refusal().clone()))),
        };
        if !starts {
            return Ok(Some(Came::Answered(answer)));
        }
        let started = serde_json::from_str(answer.get());
        let Ok(RunStartAnswer::Started { run }) = started else {
            return Ok(Some(Came::Refused(UNREADABLE)));
        };
        let of = open.clone();
        let noted = self.write(turn, open.fence, move |turns| turns.note(&of, run));
        match noted.await? {
            Some(()) => self.ended(turn, open, run, token).await,
            // The turn has ended, and the run with it.
            None => Ok(None),
        }
    }

    /// How `run` ended, once it has.
    async fn ended(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        run: RunId,
        token: &Token,
    ) -> Result<Option<Came>, Refusal> {
        let mut heads = [RUN_ENDED, EVENTS].map(|head| self.store().signal(head));
        loop {
            // What happens after this is heard below.
            for head in &mut heads {
                head.borrow_and_update();
            }
            let seen = self.read(turn, open.fence, move |engine, rows| {
                engine.opus.runs().get(rows, run)
            });
            match seen.await? {
                None => return Ok(None),
                Some(None) => return Ok(Some(Came::Ran(RunEnd::Uncertain, ScopeSet::new()))),
                Some(Some(view)) => {
                    if let RunState::Ended(end) = view.state {
                        return Ok(Some(Came::Ran(end, view.read_scopes)));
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
}

/// Whether the Gate refused a call since the same one is being answered: it
/// was made before whoever makes it now started over.
fn is_being_made(why: &Refusal) -> bool {
    why.stage == Stage::Once && why.class == Class::Unavailable
}

/// Whether the same thing may well be done a little later.
fn may_pass(why: &Refusal) -> bool {
    matches!(why.class, Class::Unavailable | Class::Timeout)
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
/// by: it was stopped, or somebody else landed that step.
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

fn brain_said(came: Came) -> Vec<TurnEvent> {
    let why = match came {
        Came::Ran(end, _) => match end.returned() {
            Ok(answer) => return heard(&json::write(&answer)),
            Err(why) => why,
        },
        Came::Refused(why) => why,
        // A brain is called by a run, which is answered by its end.
        Came::Answered(_) => UNREADABLE,
    };
    vec![TurnEvent::BrainDone(BrainEnd::Failed(why))]
}

fn tool_said(call: &ToolCall, came: Came) -> TurnEvent {
    let (result, read) = match came {
        Came::Ran(end, read) => {
            let result = end.returned().map_or_else(refused, ToolOutcome::of);
            (result, read)
        }
        Came::Answered(answered) => {
            let answer: Result<Value, _> = json::read(answered.get().as_bytes());
            let result = answer.map_or(ToolOutcome::Uncertain, ToolOutcome::of);
            (result, answered.read)
        }
        Came::Refused(why) => (refused(why), ScopeSet::new()),
    };
    TurnEvent::ToolResult {
        call: call.id.clone(),
        result,
        read,
    }
}

/// Whoever says that something may have happened is not taken to say that it
/// did not.
fn refused(why: Refusal) -> ToolOutcome {
    match why.class {
        Class::Uncertain => ToolOutcome::Uncertain,
        _ => ToolOutcome::Refused(why),
    }
}
