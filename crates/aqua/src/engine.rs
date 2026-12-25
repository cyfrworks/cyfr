// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Carries a turn on: does the step it is at, says what came of it, and
//! again, until the turn has ended.
//!
//! Everything it knows of the turn it reads from the turn's rows, so one
//! that starts over goes on where the last one was, under the same keys.

use std::future::Future;
use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;

use aqua_core::{BrainEnd, ToolCall, ToolOutcome, TurnEvent, heard};
use arca::{AthanorRead, AthanorTx, Head, Lane, Store};
use opus::ops::{RunStart, RunStartAnswer};
use opus::{Opus, RunEnd, RunState};
use prima::json::{self, Value};
use prima::task::{Exit, Token};
use prima::{Class, Generation, OpName, Operation as _, Reason, Refusal, RunId, ScopeSet};
use sanctum::{Caller, RawCall, Sanctum, TurnClaim};
use serde_json::value::RawValue;

use crate::brain;
use crate::tables::EVENTS;
use crate::turns::{self, Carried, Carrying, Landed, Open, Turns, Work};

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
    pub(crate) carried: Carried,
}

impl Engine {
    pub(crate) fn store(&self) -> &Store {
        self.sanctum.store()
    }

    pub(crate) fn turns<'r, 't, 'x>(&'r self, rows: &'r AthanorTx<'t, 'x>) -> Turns<'r, 't, 'x> {
        Turns {
            rows,
            opus: &self.opus,
            carried: &self.carried,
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
        match self.steps(turn, token).await {
            Err(why) if matches!(why.class, Class::Unavailable | Class::Timeout) => {
                Exit::Fault(why.reason)
            }
            // Whoever may enter the thread next ends what this leaves.
            Ok(()) | Err(_) => {
                turn.leave();
                Exit::Done
            }
        }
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
            let (fence, by) = (open.fence, turn.clone());
            let landed = self.write(turn, fence, move |turns| turns.land(&open, events, &by));
            match landed.await? {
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
        let (engine, turn) = (self.clone(), turn.clone());
        let written = self.store().write(Lane::Normal, move |tx| {
            let (sanctum, step) = (&engine.sanctum, turn.step(fence));
            let grant = sanctum.enter_execution(tx, turn.person, step, turn.standing)?;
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
    async fn calls(
        &self,
        turn: &Arc<Carrying>,
        open: &Arc<Open>,
        name: OpName,
        raw: RawCall,
        token: &Token,
    ) -> Result<Option<Came>, Refusal> {
        let starts = name == RunStart::NAME;
        let run = match open.run {
            // It was started before whoever did this started over.
            Some(run) => run,
            None => {
                let claim = TurnClaim::new(turn.turn, open.fence, turn.person);
                let raw = RawCall {
                    idem: Some(open.idem.clone()),
                    ..raw
                };
                let gate = self.sanctum.gate();
                let answer = match gate.dispatch(&Caller::Turn(claim), name, raw).await {
                    Err(why) => return Ok(Some(Came::Refused(why.refusal().clone()))),
                    Ok(answer) if !starts => return Ok(Some(Came::Answered(answer))),
                    Ok(answer) => answer,
                };
                let started = serde_json::from_str(answer.get()).map_err(|_| UNREADABLE)?;
                let RunStartAnswer::Started { run } = started;
                let of = open.clone();
                let noted = self.write(turn, of.fence, move |turns| turns.note(&of, run));
                if noted.await?.is_none() {
                    self.recalls(turn, run).await;
                    return Ok(None);
                }
                run
            }
        };
        self.ended(turn, open, run, token).await
    }

    /// Ends `run`, which was on its way when its turn ended. A turn that has
    /// ended opens nothing, so this goes by the right of the call that asked
    /// for it. Where that has ended too, the run ends by itself and nobody
    /// waits for it.
    async fn recalls(&self, turn: &Arc<Carrying>, run: RunId) {
        let (engine, turn) = (self.clone(), turn.clone());
        let ended = self.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&turn.call.enter(tx)?);
            engine.opus.runs().end(&rows, run)
        });
        let _: Result<(), Refusal> = ended.await;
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

/// Ready as soon as either is.
pub(crate) async fn either(a: impl Future, b: impl Future) {
    let (mut a, mut b) = (pin!(a), pin!(b));
    std::future::poll_fn(|cx| {
        if a.as_mut().poll(cx).is_ready() || b.as_mut().poll(cx).is_ready() {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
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
