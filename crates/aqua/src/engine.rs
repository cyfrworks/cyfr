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
use arca::{AthanorTx, Head, Lane, Store, WallTime};
use opus::ops::{RunStart, RunStartAnswer};
use opus::{Opus, RunEnd, RunState};
use prima::json::{self, Value};
use prima::task::{Exit, Token};
use prima::{Class, OpName, Operation as _, Reason, Refusal, RunId, ScopeSet};
use sanctum::{Admitted, Caller, RawCall, Sanctum, TurnClaim};
use serde_json::value::RawValue;

use crate::brain;
use crate::ops::MessageSend;
use crate::tables::EVENTS;
use crate::turns::{self, Carried, Carrying, Open, Turns, Work};

/// The right a turn goes on under: that of the message it answers. It is
/// read again in every transaction, so a turn does nothing more once its
/// person's right, or the session they asked in, has ended.
pub(crate) type Right = Arc<Admitted<MessageSend>>;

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

    /// The turns of `rows`, written at `at`.
    pub(crate) fn turns<'r, 't, 'x>(
        &'r self,
        rows: &'r AthanorTx<'t, 'x>,
        at: WallTime,
    ) -> Turns<'r, 't, 'x> {
        Turns {
            rows,
            at,
            opus: &self.opus,
            carried: &self.carried,
        }
    }

    /// Carries `turn` on in the background, under `right`.
    pub(crate) fn start(&self, right: Right, turn: Carrying) {
        let (engine, turn) = (self.clone(), Arc::new(turn));
        let work = move |token: Token| {
            let (engine, right, turn) = (engine.clone(), right.clone(), turn.clone());
            let carried = async move { engine.carry(&right, &turn, &token).await };
            Box::pin(carried) as prima::task::BoxFuture<'static, Exit>
        };
        self.sanctum.tasks().run("aqua.turn", Box::new(work));
    }

    async fn carry(&self, right: &Right, turn: &Carrying, token: &Token) -> Exit {
        match self.steps(right, turn, token).await {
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

    async fn steps(&self, right: &Right, turn: &Carrying, token: &Token) -> Result<(), Refusal> {
        let id = turn.turn();
        loop {
            let held = right.clone();
            let at = self
                .store()
                .read(move |tx| turns::open(&tx.athanor(&held.enter(tx)?), id));
            let Some(open) = at.await? else {
                return Ok(());
            };
            let open = Arc::new(open);
            let Some(events) = self.does(right, &open, token).await? else {
                if token.is_cancelled() {
                    return Ok(());
                }
                continue;
            };
            let landed = self.write(right, move |turns| turns.land(&open, events));
            if let Some(next) = landed.await? {
                self.start(right.clone(), next);
            }
        }
    }

    /// Runs `f` on the turns of `right`'s person, in one transaction.
    async fn write<T: Send + 'static>(
        &self,
        right: &Right,
        f: impl FnOnce(&Turns<'_, '_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let (engine, right) = (self.clone(), right.clone());
        let written = self.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&right.enter(tx)?);
            f(&engine.turns(&rows, tx.now()))
        });
        written.await
    }

    /// Does one step, and answers what that is to its turn. None when the
    /// turn is at it no more, or `token` was cancelled.
    async fn does(
        &self,
        right: &Right,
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
            (Ok(name), Ok(raw)) => self.calls(right, open, name, raw, token).await?,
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
        right: &Right,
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
                let claim = TurnClaim::new(open.turn, open.fence, open.person);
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
                let noted = self.write(right, move |turns| turns.note(&of, run));
                if !noted.await? {
                    return Ok(None);
                }
                run
            }
        };
        self.ended(right, open, run, token).await
    }

    /// How `run` ended, once it has.
    async fn ended(
        &self,
        right: &Right,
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
            let (engine, right, of) = (self.clone(), right.clone(), open.clone());
            let seen = self.store().read(move |tx| {
                let rows = tx.athanor(&right.enter(tx)?);
                let at = turns::open(&rows, of.turn)?;
                if at.is_none_or(|at| at.fence != of.fence) {
                    return Ok(None);
                }
                engine.opus.runs().get(&rows, run).map(Some)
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
