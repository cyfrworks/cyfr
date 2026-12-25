// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The turns of a person's own threads, and their steps. What a turn does
//! next is decided in the transaction that says what happened to it, so the
//! first end that is committed is its end.

use std::sync::{Mutex, PoisonError};

use aqua_core::{
    BrainRequest, Decision, Delta, EndReason, Message, OwnThreadKind, Phase, StopReason, ToolCall,
    Transcript, TurnEvent, TurnState, step,
};
use arca::{AthanorTx, ScopedRead, ScopedTx, Value};
use opus::Opus;
use prima::{
    Class, Generation, PersonId, Reason, Refusal, RunId, ScopeSet, Seq, StandingId, ThreadId,
    ThreadRef, TurnId,
};
use sanctum::Execution;

use crate::brain;
use crate::hand::{Doing, Hand, Held};
use crate::messages::{self, By};
use crate::tables::{
    ADD_STEP, ADD_TURN, EVENTS, LAST_STEP, LAST_TURN, LEAVE, MessageRow, NOTE_RUN, PENDING_STEPS,
    SAVE_TURN, SETTLE_STEP, StepRow, TURN, TurnRow, integer, json, maybe,
};

/// A turn that is carried on, and what it goes on under: its person's place
/// in the home, whatever became of the session they asked in, and the
/// standing that asked for them, if one did.
///
/// A live turn nobody carries on was left so when the home was closed on it,
/// or when it let go of its person or of the paired chat they asked by.
pub(crate) struct Carrying {
    pub(crate) turn: TurnId,
    pub(crate) thread: ThreadId,
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    /// Of the step it is at.
    fence: Mutex<Generation>,
    /// Until whoever carries it on first is through with it.
    begun: Mutex<Option<Held>>,
}

impl Carrying {
    pub(crate) fn fence(&self) -> Generation {
        *self.fence.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The turn has come to the step of `fence`.
    pub(crate) fn comes_to(&self, fence: Generation) {
        *self.fence.lock().unwrap_or_else(PoisonError::into_inner) = fence;
    }

    /// The step of `fence`, as Sanctum asks who holds it.
    pub(crate) fn step(&self, fence: Generation) -> Execution {
        Execution::Turn {
            turn: self.turn,
            fence,
        }
    }

    /// Whoever carried it on is through with it. Another who does goes on.
    pub(crate) fn leave(&self) {
        let mut begun = self.begun.lock().unwrap_or_else(PoisonError::into_inner);
        *begun = None;
    }
}

/// How many messages of a thread a turn begins with.
const HISTORY: u64 = 40;

const NOT_DECIDED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("turn_decision_unknown"),
    "Something went wrong.",
);

/// Nothing lands while a stop waits. It is tried again once that is
/// written, or was refused.
pub(crate) const BEING_STOPPED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("turn_being_stopped"),
    "This is being stopped.",
);

/// What a turn waits to have done, and what it is done under.
pub(crate) struct Open {
    turn: TurnId,
    /// The step is this turn's for as long as the turn is at it.
    pub(crate) fence: Generation,
    pub(crate) seq: u64,
    pub(crate) idem: String,
    /// The run that does it, once one was started.
    pub(crate) run: Option<RunId>,
    pub(crate) work: Work,
}

/// Where a turn is once a step of it has landed.
pub(crate) enum Landed {
    /// At its next, of this fence.
    At(Generation),
    /// It ended, and the turn that answers what was said meanwhile began.
    Ended(Option<Carrying>),
}

pub(crate) enum Work {
    Brain(BrainRequest),
    Tool(ToolCall),
}

/// The first step of `turn` that is not done, or none when it has ended.
pub(crate) fn open(rows: &impl ScopedRead, turn: TurnId) -> Result<Option<Open>, Refusal> {
    let id = turn.to_string();
    let of = [("turn", Value::Text(&id))];
    let Some(row) = rows.one::<_, TurnRow>(TURN, of)?.filter(|row| row.live) else {
        return Ok(None);
    };
    let pending: Vec<StepRow> = rows.many(PENDING_STEPS, of)?;
    let Some(step) = pending.into_iter().next() else {
        return Ok(None);
    };
    let work = match &step.call {
        None => Work::Brain(BrainRequest {
            transcript: row.state.transcript,
            tools: row.state.offered,
        }),
        Some(call) => {
            let mut waiting = row.state.pending.into_iter();
            let asked = waiting.find(|it| it.call.id.0 == *call);
            Work::Tool(asked.ok_or(NOT_DECIDED)?.call)
        }
    };
    Ok(Some(Open {
        turn,
        fence: row.fence,
        seq: step.seq,
        idem: step.idem,
        run: step.run,
        work,
    }))
}

/// What is shown of a turn at `phase`.
fn shown(phase: &Phase) -> &'static str {
    match phase {
        Phase::Idle | Phase::AwaitBrain | Phase::AwaitTool => "working",
        Phase::AwaitCard | Phase::Ended(EndReason::Waiting) => "waiting",
        Phase::Ended(EndReason::Answered) => "answered",
        Phase::Ended(EndReason::Stopped) => "stopped",
        Phase::Ended(EndReason::Budget | EndReason::Timeout | EndReason::Failed(_)) => "failed",
    }
}

fn is_live(phase: &Phase) -> bool {
    !matches!(phase, Phase::Ended(_))
}

/// The turns of one person's own rows, in one transaction. It alone writes
/// `aqua_turns` and `aqua_steps`.
pub(crate) struct Turns<'r, 't, 'x> {
    pub(crate) rows: &'r AthanorTx<'t, 'x>,
    pub(crate) opus: &'r Opus,
    pub(crate) hand: &'r Hand,
}

impl Turns<'_, '_, '_> {
    /// Begins a turn that answers what `thread` holds unanswered, unless one
    /// goes on there: that one's end begins the next.
    pub(crate) fn begin(&self, thread: ThreadId) -> Result<Option<Carrying>, Refusal> {
        let last = self.last(thread)?;
        if let Some(turn) = last.as_ref().filter(|turn| !turn.live)
            && !self.hand.calls(turn.id)
        {
            // Whoever was calling a step of it went with the home, and the
            // runs of a home that closes end with it.
            self.leave(turn.id)?;
        }
        let answered = last.as_ref().map_or(Seq(0), |turn| turn.asked);
        if let Some(turn) = last.filter(|turn| turn.live) {
            if self.hand.has(Doing::Carrying(turn.id)) {
                return Ok(None);
            }
            self.take(turn, None, vec![TurnEvent::Stop(StopReason::Abandoned)])?;
        }
        let mut said = messages::latest(self.rows, ThreadRef::Own(thread), HISTORY)?;
        said.reverse();
        let (mut unanswered, before): (Vec<_>, Vec<_>) = said
            .into_iter()
            .partition(|message| !message.by_aqua && message.seq > answered);
        let Some(question) = unanswered.pop() else {
            return Ok(None);
        };
        let mut read_scopes = ScopeSet::from_iter([self.rows.scope()]);
        let before = before.into_iter().chain(unanswered).map(|message| {
            read_scopes.absorb(&message.source_scopes);
            told(message)
        });
        let transcript = Transcript(before.collect());
        let turn = TurnRow {
            id: TurnId::mint(self.rows.now().0, messages::random()?),
            thread,
            person: question.person,
            seq: messages::next(self.rows, ThreadRef::Own(thread))?,
            asked: question.seq,
            fence: Generation::FIRST,
            live: true,
            shown: shown(&Phase::Idle).to_owned(),
            state: TurnState {
                phase: Phase::Idle,
                thread_kind: OwnThreadKind::Daily,
                beside: None,
                offered: brain::offered(),
                read_scopes,
                pending: Vec::new(),
                held: None,
                budget: brain::BUDGET,
                transcript,
                saying: Delta::default(),
            },
        };
        self.add(&turn)?;
        let begun = self.hand.take(Doing::Carrying(turn.id));
        let carrying = Carrying {
            turn: turn.id,
            thread,
            person: question.person,
            standing: question.standing,
            fence: Mutex::new(turn.fence),
            begun: Mutex::new(Some(begun)),
        };
        let turn = self.take(turn, None, vec![TurnEvent::UserMessage(told(question))])?;
        carrying.comes_to(turn.fence);
        Ok(Some(carrying))
    }

    /// Says what the step `of` came to, and begins the next turn if this
    /// one's end leaves something unanswered. The turn is at that step, by
    /// which these rows were entered.
    pub(crate) fn land(&self, of: &Open, events: Vec<TurnEvent>) -> Result<Landed, Refusal> {
        let turn = self.take(self.turn(of.turn)?, Some(of.seq), events)?;
        let landed = if turn.live {
            Landed::At(turn.fence)
        } else {
            Landed::Ended(self.begin(turn.thread)?)
        };
        // The last thing before it commits: a stop that waits by now is
        // first, and nothing of this is.
        if self.hand.has(Doing::Stopping(turn.person, turn.thread)) {
            return Err(BEING_STOPPED);
        }
        Ok(landed)
    }

    /// Ends what goes on in `thread`, and says which turn it was: none when
    /// nothing does, or its answer landed first.
    pub(crate) fn stop(&self, thread: ThreadId) -> Result<Option<TurnId>, Refusal> {
        let Some(turn) = self.last(thread)?.filter(|turn| turn.live) else {
            return Ok(None);
        };
        let id = turn.id;
        self.take(turn, None, vec![TurnEvent::Stop(StopReason::Person)])?;
        Ok(Some(id))
    }

    /// Ends the turn `id`, which these rows were entered by, and begins the
    /// one that answers what was said meanwhile.
    pub(crate) fn give_up(&self, id: TurnId, why: StopReason) -> Result<Option<Carrying>, Refusal> {
        let turn = self.take(self.turn(id)?, None, vec![TurnEvent::Stop(why)])?;
        self.begin(turn.thread)
    }

    /// Writes down the run that does the step `of`, which the turn's end
    /// ends.
    pub(crate) fn note(&self, of: &Open, run: RunId) -> Result<(), Refusal> {
        let (turn, run) = (of.turn.to_string(), run.to_string());
        let noted = [
            ("turn", Value::Text(&turn)),
            ("seq", integer(of.seq)),
            ("run", Value::Text(&run)),
        ];
        self.rows.run(NOTE_RUN, noted)?;
        Ok(())
    }

    /// Ends `run`, which a call of the step `of` started and nobody wrote
    /// down in time, and closes the turn that ended meanwhile. A turn that
    /// goes on past that step had it from somebody else.
    pub(crate) fn close(&self, of: &Open, run: Option<RunId>) -> Result<(), Refusal> {
        let turn = self.turn(of.turn)?;
        if turn.live && turn.fence != of.fence {
            return Ok(());
        }
        if let Some(run) = run {
            self.opus.runs().end(self.rows, run)?;
        }
        self.leave(turn.id)
    }

    fn leave(&self, turn: TurnId) -> Result<(), Refusal> {
        let id = turn.to_string();
        self.rows.run(LEAVE, [("turn", Value::Text(&id))])?;
        Ok(())
    }

    fn last(&self, thread: ThreadId) -> Result<Option<TurnRow>, Refusal> {
        let id = thread.to_string();
        Ok(self.rows.one(LAST_TURN, [("thread", Value::Text(&id))])?)
    }

    fn turn(&self, id: TurnId) -> Result<TurnRow, Refusal> {
        let id = id.to_string();
        let row = self.rows.one(TURN, [("turn", Value::Text(&id))])?;
        row.ok_or(NOT_DECIDED)
    }

    /// Everything `events` do to `turn`: what is decided is written, and
    /// what others read of it is said. `landed` is the step they came of.
    fn take(
        &self,
        mut turn: TurnRow,
        landed: Option<u64>,
        events: Vec<TurnEvent>,
    ) -> Result<TurnRow, Refusal> {
        if let Some(seq) = landed {
            self.settle(turn.id, seq, "done")?;
        }
        for event in events {
            let (state, decided) = step(&turn.state, event);
            turn.state = state;
            for decision in decided {
                self.commit(&turn, decision)?;
            }
        }
        turn.live = is_live(&turn.state.phase);
        if !turn.live {
            self.let_go(turn.id)?;
        }
        let shown = shown(&turn.state.phase);
        if turn.shown != shown {
            turn.seq = messages::next(self.rows, ThreadRef::Own(turn.thread))?;
            shown.clone_into(&mut turn.shown);
        }
        turn.fence = turn.fence.next().ok_or(NOT_DECIDED)?;
        self.save(&turn)?;
        Ok(turn)
    }

    /// Writes one decision down. A message is posted by that; a brain or a
    /// tool is called once this has committed.
    fn commit(&self, turn: &TurnRow, decision: Decision) -> Result<(), Refusal> {
        let (name, call, outcome) = match &decision {
            Decision::CallBrain(_) => ("call_brain", None, "pending"),
            Decision::CallTool(call) => ("call_tool", Some(call.id.0.as_str()), "pending"),
            Decision::PostMessage(message) => {
                let by = By::Aqua(turn.person, turn.id, &turn.state.read_scopes);
                messages::add(self.rows, ThreadRef::Own(turn.thread), &by, message)?;
                ("post_message", None, "done")
            }
            Decision::EndTurn(_) => ("end_turn", None, "done"),
            Decision::SayAloud { .. }
            | Decision::PlaceCard(_)
            | Decision::WriteFrameState { .. }
            | Decision::RequestScopeCard(_)
            | Decision::Wait(_) => return Err(NOT_DECIDED),
        };
        let id = turn.id.to_string();
        let last: Option<StepRow> = self.rows.one(LAST_STEP, [("turn", Value::Text(&id))])?;
        let seq = last.map_or(1, |step| step.seq + 1);
        let idem = format!("{id}:{seq}");
        let row = [
            ("turn_id", Value::Text(&id)),
            ("seq", integer(seq)),
            ("decision", Value::Text(name)),
            ("call_id", maybe(call)),
            ("idem", Value::Text(&idem)),
            ("run_id", Value::Null),
            ("outcome", Value::Text(outcome)),
            ("at", integer(self.rows.now().0)),
        ];
        self.rows.run(ADD_STEP, row)?;
        Ok(())
    }

    /// Ends whatever an ended turn still had going.
    fn let_go(&self, turn: TurnId) -> Result<(), Refusal> {
        let id = turn.to_string();
        let steps: Vec<StepRow> = self
            .rows
            .many(PENDING_STEPS, [("turn", Value::Text(&id))])?;
        for step in steps {
            let calling = self.hand.has(Doing::Calling(turn, step.seq));
            let outcome = match step.run {
                Some(run) => {
                    self.opus.runs().end(self.rows, run)?;
                    "dropped"
                }
                // Whoever calls it ends what that started.
                None if calling => "leaving",
                None => "dropped",
            };
            self.settle(turn, step.seq, outcome)?;
        }
        Ok(())
    }

    fn settle(&self, turn: TurnId, seq: u64, outcome: &str) -> Result<(), Refusal> {
        let id = turn.to_string();
        let row = [
            ("turn", Value::Text(&id)),
            ("seq", integer(seq)),
            ("outcome", Value::Text(outcome)),
        ];
        self.rows.run(SETTLE_STEP, row)?;
        Ok(())
    }

    fn add(&self, turn: &TurnRow) -> Result<(), Refusal> {
        let (id, thread, person) = (
            turn.id.to_string(),
            turn.thread.to_string(),
            turn.person.to_string(),
        );
        let state = json(&turn.state)?;
        let row = [
            ("turn_id", Value::Text(&id)),
            ("thread_id", Value::Text(&thread)),
            ("person_id", Value::Text(&person)),
            ("seq", integer(turn.seq.0)),
            ("asked", integer(turn.asked.0)),
            ("fence", integer(turn.fence.get())),
            ("live", integer(turn.live.into())),
            ("shown", Value::Text(&turn.shown)),
            ("state", Value::Text(&state)),
            ("at", integer(self.rows.now().0)),
        ];
        self.rows.run(ADD_TURN, row)?;
        Ok(())
    }

    fn save(&self, turn: &TurnRow) -> Result<(), Refusal> {
        let (id, state) = (turn.id.to_string(), json(&turn.state)?);
        let row = [
            ("turn", Value::Text(&id)),
            ("seq", integer(turn.seq.0)),
            ("fence", integer(turn.fence.get())),
            ("live", integer(turn.live.into())),
            ("shown", Value::Text(&turn.shown)),
            ("state", Value::Text(&state)),
            ("at", integer(self.rows.now().0)),
        ];
        self.rows.run(SAVE_TURN, row)?;
        self.rows.signal(EVENTS);
        Ok(())
    }
}

/// A stored message as a brain is told it.
fn told(message: MessageRow) -> Message {
    if message.by_aqua {
        Message::Aqua {
            body: message.body,
            calls: Vec::new(),
        }
    } else {
        Message::Person {
            id: message.id,
            body: message.body,
        }
    }
}
