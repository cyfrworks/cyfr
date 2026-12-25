// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Carries a turn on: does the step it is at, says what came of it, and
//! again, until the turn has ended.
//!
//! Everything it knows of the turn it reads from the turn's rows, so one
//! that starts over goes on where the last one was, under the same keys.

use std::future::Future;
use std::pin::pin;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::task::Poll;

use aqua_core::{BrainEnd, StopReason, ToolCall, ToolOutcome, TurnEvent, heard};
use arca::{AthanorRead, AthanorTx, Head, Lane, Store};
use opus::ops::{RunStart, RunStartAnswer};
use opus::{Opus, RunEnd, RunState};
use prima::json::{self, Value};
use prima::task::{Exit, Token};
use prima::{
    Class, Generation, OpName, Operation as _, Reason, Refusal, RunId, ScopeSet, StandingId,
};
use sanctum::{Caller, RawCall, Sanctum, TurnClaim};
use serde_json::value::RawValue;
use tokio::sync::oneshot;

use crate::brain;
use crate::hand::{Doing, Hand, Held};
use crate::tables::EVENTS;
use crate::turns::{self, BEING_STOPPED, Carrying, Landed, Open, Turns, Work};

/// Rises when a run ends.
const RUN_ENDED: Head = Head::new("opus.run.ended");

const STOPPED: Refusal = Refusal::new(
    Class::Cancelled,
    Reason::new("run_stopped"),
    "This was stopped before it was done.",
);
const LAPSED: Refusal = Refusal::new(
    Class::Cancelled,
    Reason::new("run_lapsed"),
    "Nobody was there to allow this.",
);
const NOT_KNOWN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("run_uncertain"),
    "It is not known what came of this.",
);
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

/// What a call of a step came to.
enum Came {
    /// It was a run, which ended so and drew on these.
    Ran(RunEnd, ScopeSet),
    Answered(Box<RawValue>),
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

    pub(crate) fn turns<'r, 't, 'x>(&'r self, rows: &'r AthanorTx<'t, 'x>) -> Turns<'r, 't, 'x> {
        Turns {
            rows,
            opus: &self.opus,
            hand: &self.hand,
        }
    }

    /// Carries `turn` on in the background.
    pub(crate) fn start(&self, turn: Carrying) {
        let (engine, turn) = (self.clone(), Arc::new(turn));
        let work = move |token: Token| {
            let (engine, turn) = (engine.clone(), turn.clone());
            let carried = async move { engine.carry(&turn, &token).await };
            Box::pin(carried) as prima::task::BoxFuture<'static, Exit>
        };
        self.sanctum.tasks().run("aqua.turn", Box::new(work));
    }

    async fn carry(&self, turn: &Arc<Carrying>, token: &Token) -> Exit {
        let _carries = self.hand.take(Doing::Carrying(turn.turn));
        // Before anything is read, so that a right that ends is either
        // refused there or heard of here.
        let revoked = self.sanctum.watch_execution(turn.person, turn.standing);
        let over = match self.steps(turn, &token.or(&revoked)).await {
            Err(why) if may_pass(&why) => return Exit::Fault(why.reason),
            Err(why) if why.class != Class::Unauthenticated => Some(StopReason::Abandoned),
            Ok(()) if !revoked.is_cancelled() => None,
            Ok(()) | Err(_) => Some(StopReason::StandingEnded),
        };
        if let Some(over) = over
            && let Err(why) = self.gives_up(turn, over).await
        {
            return Exit::Fault(why.reason);
        }
        turn.leave();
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
            let calling = Doing::Calling(id, open.seq);
            let Some(held) = self.hand.take_alone(calling) else {
                // Whoever carried this on before had it called. It is read
                // again once it is known what that started.
                either(self.hand.done(calling), token.cancelled()).await;
                if token.is_cancelled() {
                    return Ok(());
                }
                continue;
            };
            let open = Arc::new(open);
            let Some(events) = self.does(turn, &open, held, token).await? else {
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

    /// The same, for ending something. It is written before what waits to be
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
            f(&engine.turns(&tx.athanor(&grant)))
        });
        unless_over(written.await)
    }

    /// Does one step, and answers what that is to its turn. None when the
    /// turn is at it no more, or `token` was cancelled.
    async fn does(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        calling: Held,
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
            (Ok(name), Ok(raw)) => match open.run {
                // It was started before whoever did this started over.
                Some(run) => {
                    drop(calling);
                    self.ended(turn, open, run, token).await?
                }
                None => {
                    let call = Call {
                        turn: turn.clone(),
                        open: open.clone(),
                        name,
                        raw,
                        started: OnceLock::new(),
                        calling: Mutex::new(Some(calling)),
                        tells: Mutex::new(None),
                    };
                    self.calls(call, token).await?
                }
            },
        };
        Ok(came.map(|came| match &open.work {
            Work::Brain(_) => brain_said(came),
            Work::Tool(call) => vec![tool_said(call, came)],
        }))
    }

    /// Has `call` made. One that starts a run is answered by the run's end.
    async fn calls(&self, mut call: Call, token: &Token) -> Result<Option<Came>, Refusal> {
        let (told, tells) = oneshot::channel();
        call.tells = Mutex::new(Some(told));
        let (turn, open) = (call.turn.clone(), call.open.clone());
        self.call(call);
        Ok(match either(tells, token.cancelled()).await {
            Some(Ok(Called::Started(run))) => self.ended(&turn, &open, run, token).await?,
            Some(Ok(Called::Answered(answer))) => Some(Came::Answered(answer)),
            Some(Ok(Called::Refused(why))) => Some(Came::Refused(why)),
            Some(Ok(Called::Over) | Err(_)) | None => None,
        })
    }

    /// Makes `call` in the background. Whoever wanted it may be gone before
    /// it is answered, and the turn may have ended: what it started is
    /// written down all the same, or ended.
    fn call(&self, call: Call) {
        let (engine, call) = (self.clone(), Arc::new(call));
        let work = move |_: Token| {
            let (engine, call) = (engine.clone(), call.clone());
            let made = async move {
                match engine.makes(&call).await {
                    Err(why) => Exit::Fault(why.reason),
                    Ok(called) => {
                        call.is_over(called);
                        Exit::Done
                    }
                }
            };
            Box::pin(made) as prima::task::BoxFuture<'static, Exit>
        };
        self.sanctum.tasks().run("aqua.call", Box::new(work));
    }

    /// Makes `call`, unless it was made and only what it started is not
    /// written down. While it fails, a run may go on that nobody knows of:
    /// it is tried again.
    async fn makes(&self, call: &Call) -> Result<Called, Refusal> {
        let (turn, open) = (&call.turn, &call.open);
        let called = match call.started.get() {
            Some(run) => Called::Started(*run),
            None => self.asks(call).await,
        };
        let Called::Started(run) = called else {
            // Nothing is on its way from here on.
            call.is_made();
            self.closes(call, None).await?;
            return Ok(called);
        };
        let run = *call.started.get_or_init(|| run);
        let of = open.clone();
        let noted = self.write(turn, open.fence, move |turns| turns.note(&of, run));
        match noted.await {
            Ok(Some(())) => Ok(called),
            Err(why) if may_pass(&why) => Err(why),
            // The turn is over, or may not go on.
            Ok(None) | Err(_) => {
                self.closes(call, Some(run)).await?;
                Ok(Called::Over)
            }
        }
    }

    async fn asks(&self, call: &Call) -> Called {
        let (turn, open) = (&call.turn, &call.open);
        let step = Caller::Turn(TurnClaim::new(
            turn.turn,
            open.fence,
            turn.person,
            turn.standing,
        ));
        let raw = RawCall {
            idem: Some(open.idem.clone()),
            ..call.raw.clone()
        };
        let gate = self.sanctum.gate();
        let answer = gate.dispatch(&step, call.name.clone(), raw);
        match answer.await {
            Err(why) => Called::Refused(why.refusal().clone()),
            Ok(answer) if call.name != RunStart::NAME => Called::Answered(answer),
            Ok(answer) => match serde_json::from_str(answer.get()) {
                Ok(RunStartAnswer::Started { run }) => Called::Started(run),
                Err(_) => Called::Refused(UNREADABLE),
            },
        }
    }

    /// Ends `run`, which nobody wrote down, and closes the turn that ended
    /// while it was being started. Whoever has lost their place in the home
    /// has no run that goes on either, which is Opus's to see to.
    async fn closes(&self, call: &Call, run: Option<RunId>) -> Result<(), Refusal> {
        let at = call.open.fence;
        // The turn is still at the step, or its end was the next thing.
        for fence in [Some(at), at.next()].into_iter().flatten() {
            let of = call.open.clone();
            let closed = self.end(&call.turn, fence, move |turns| turns.close(&of, run));
            match closed.await {
                Ok(_) => {}
                Err(why) if why.class == Class::Unauthenticated => {}
                Err(why) => return Err(why),
            }
        }
        Ok(())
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

/// One call of a step, until what came of it is written down.
struct Call {
    turn: Arc<Carrying>,
    open: Arc<Open>,
    name: OpName,
    raw: RawCall,
    /// The run it started.
    started: OnceLock<RunId>,
    calling: Mutex<Option<Held>>,
    /// Who waits for it, if they still do.
    tells: Mutex<Option<oneshot::Sender<Called>>>,
}

impl Call {
    /// Whatever it started is written down, or there is nothing to write.
    fn is_made(&self) {
        *self.calling.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }

    fn is_over(&self, called: Called) {
        self.is_made();
        let mut tells = self.tells.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(tells) = tells.take() {
            // Whoever wanted it may be gone.
            let _ = tells.send(called);
        }
    }
}

/// What a call was answered at once.
enum Called {
    Started(RunId),
    Answered(Box<RawValue>),
    Refused(Refusal),
    /// It started what nobody wants any more, and that was ended.
    Over,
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
        Came::Ran(RunEnd::Completed(answer), _) => return heard(&json::write(&answer)),
        Came::Ran(RunEnd::Failed(why), _) | Came::Refused(why) => why,
        Came::Ran(RunEnd::Stopped, _) => STOPPED,
        Came::Ran(RunEnd::Lapsed, _) => LAPSED,
        Came::Ran(RunEnd::Uncertain, _) => NOT_KNOWN,
        // A brain is called by a run, which is answered by its end.
        Came::Answered(_) => UNREADABLE,
    };
    vec![TurnEvent::BrainDone(BrainEnd::Failed(why))]
}

fn tool_said(call: &ToolCall, came: Came) -> TurnEvent {
    let (result, read) = match came {
        Came::Ran(end, read) => {
            let result = match end {
                RunEnd::Completed(answer) => ToolOutcome::of(answer),
                RunEnd::Failed(why) => refused(why),
                RunEnd::Stopped => ToolOutcome::Refused(STOPPED),
                RunEnd::Lapsed => ToolOutcome::Refused(LAPSED),
                RunEnd::Uncertain => ToolOutcome::Uncertain,
            };
            (result, read)
        }
        Came::Answered(answer) => {
            let answer: Result<Value, _> = json::read(answer.get().as_bytes());
            let result = answer.map_or(ToolOutcome::Uncertain, ToolOutcome::of);
            (result, ScopeSet::new())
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
