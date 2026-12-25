// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::fmt;

use prima::json::{self, Document, Value};
use prima::{
    CardId, Class, MessageId, Reason, Refusal, Revision, RunId, ScopeSet, SharedThreadId, ThreadRef,
};
use serde::{Deserialize, Serialize};

use crate::Widening;

/// A thread turns run in. A shared thread is none of these: no turn runs in
/// one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OwnThreadKind {
    Daily,
    Workspace,
    Crew,
}

/// Where a turn is. `Ended` takes no further event and decides nothing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Idle,
    AwaitBrain,
    AwaitTool,
    AwaitCard,
    Ended(EndReason),
}

/// Why a turn ended. The first that is committed stands.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EndReason {
    Answered,
    Stopped,
    /// It waits for its person at a card, and nobody is watching. Settling
    /// the card starts another turn.
    Waiting,
    Budget,
    Timeout,
    Failed(Refusal),
}

/// The brain's own name for a call it asked for.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct CallId(pub String);

/// What a brain or a page named, by its length: it may be any text at all.
macro_rules! names_unsaid {
    ($($name:ident),+) => {$(
        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{} of {} bytes", stringify!($name), self.0.len())
            }
        }
    )+};
}
names_unsaid!(CallId, Delta, StateKey);

/// The operations a brain is offered, by name. It is an offer: the Gate
/// decides every call.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ToolList(pub Vec<String>);

/// A call the brain asked for, as it wrote it and not yet believed.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ToolCall {
    pub id: CallId,
    pub operation: String,
    /// JSON text, if it is any (`document`).
    pub args: String,
    /// The provider's own, given back to it with what the call came to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
}

/// How much it is. Its operation is the brain's word too, and may be none.
impl fmt::Debug for ToolCall {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a call of {} bytes", self.args.len())
    }
}

impl ToolCall {
    /// Its arguments, if they are an object as a call's are.
    pub fn document(&self) -> Result<Document, Refusal> {
        const UNREADABLE: Refusal = Refusal::new(
            Class::InvalidArgument,
            Reason::new("arguments_malformed"),
            "The call's arguments do not read.",
        );
        let read = Document::parse(&self.args).map_err(|_| UNREADABLE)?;
        read.value().as_object().ok_or(UNREADABLE)?;
        Ok(read)
    }
}

/// A call that is out, and the card it waits at.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PendingCall {
    pub call: ToolCall,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub card: Option<CardId>,
}

/// What a call came to.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolOutcome {
    Done(Document),
    Refused(Refusal),
    /// It may have happened. The brain is told so, and it is not repeated.
    Uncertain,
}

/// The most bytes of one result that a turn keeps and its brain is told.
pub const MAX_RESULT_BYTES: usize = 32 * 1024;

impl ToolOutcome {
    /// What was answered. One past `MAX_RESULT_BYTES` is its beginning, as a
    /// text that says so.
    pub fn of(answer: Value) -> Self {
        let mut text = json::write(&answer);
        if text.len() > MAX_RESULT_BYTES {
            text.truncate(text.floor_char_boundary(MAX_RESULT_BYTES));
            text = json::write(&Value::Text(text + " [cut: the rest was too long]"));
        }
        // What was just written reads.
        Document::parse(&text).map_or(Self::Uncertain, Self::Done)
    }
}

/// How much is left of what one turn may spend.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TurnBudget {
    pub brain_calls: u32,
    pub tool_calls: u32,
}

/// What was said so far, as the brain is told it.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Transcript(pub Vec<Message>);

impl Transcript {
    /// The same without its oldest question and all that came of it, or none
    /// when only one is left.
    pub fn shorter(&self) -> Option<Self> {
        let asks = |message: &Message| matches!(message, Message::Person { .. });
        let mut questions = (0..).zip(&self.0).filter(|(_, message)| asks(message));
        let (next, _) = questions.nth(1)?;
        Some(Self(self.0[next..].to_vec()))
    }
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Message {
    Person { id: MessageId, body: String },
    Aqua { body: String, calls: Vec<ToolCall> },
    Tool { call: CallId, outcome: ToolOutcome },
}

/// Whose it is and never what it says.
impl fmt::Debug for Message {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Person { id, body } => write!(f, "{id} of {} bytes", body.len()),
            Self::Aqua { body, calls } => {
                write!(
                    f,
                    "an answer of {} bytes and {} calls",
                    body.len(),
                    calls.len()
                )
            }
            Self::Tool { call, .. } => write!(f, "what {call:?} came to"),
        }
    }
}

/// A message about to be posted.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NewMessage {
    pub body: String,
}

/// A write into a shared thread that waits for its person's yes.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HeldWrite {
    pub call: CallId,
    /// What was refused, to be tried again as it was.
    pub write: Box<Decision>,
    pub widening: Widening,
}

/// Everything `step` needs to know of a turn.
///
/// One that begins is `Idle`, and its transcript what was said before.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TurnState {
    pub phase: Phase,
    pub thread_kind: OwnThreadKind,
    /// The shared thread its question was asked beside. It reaches that one
    /// and no other.
    pub beside: Option<SharedThreadId>,
    pub offered: ToolList,
    /// Everything it drew on. It only grows.
    pub read_scopes: ScopeSet,
    pub pending: Vec<PendingCall>,
    pub held: Option<HeldWrite>,
    pub budget: TurnBudget,
    pub transcript: Transcript,
    /// What the brain has said so far of the answer it is giving.
    pub saying: Delta,
}

/// A piece of what the brain is saying. An answer that ends the turn is
/// whole in `BrainDone`, and one that asks for calls says no more than its
/// pieces did.
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Delta(pub String);

/// How a brain's answer ended.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BrainEnd {
    /// It said this, and is done.
    Said(String),
    /// It could not answer.
    Failed(Refusal),
}

impl fmt::Debug for BrainEnd {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Said(body) => write!(f, "an answer of {} bytes", body.len()),
            Self::Failed(why) => write!(f, "{why:?}"),
        }
    }
}

/// What a person decided of a card.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Settlement {
    Allowed,
    Denied,
}

/// What a schedule says when it fires.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ScheduleNote {
    pub schedule: String,
    pub body: String,
}

prima::lengths_only! {
    NewMessage { body }
    ScheduleNote { body }
}

/// Who stopped a turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StopReason {
    Person,
    /// The right it was admitted under is gone.
    StandingEnded,
    /// Nobody carries it on: the home was closed on it.
    Abandoned,
}

/// What ran out of time.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TimerId {
    Turn,
    Brain,
}

/// What a step came to before the home was closed on it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StepRecord {
    pub decision: Decision,
    /// None when nothing says whether it happened.
    pub outcome: Option<ToolOutcome>,
}

/// Something that happened to a turn.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnEvent {
    UserMessage(Message),
    BrainDelta(Delta),
    /// One call the brain asked for. An answer that asks for several gives
    /// one event for each.
    BrainToolCall(ToolCall),
    BrainDone(BrainEnd),
    ToolResult {
        call: CallId,
        result: ToolOutcome,
        read: ScopeSet,
    },
    /// The answer of the call that raised the card.
    CardRaised {
        call: CallId,
        card: CardId,
    },
    CardSettled {
        call: CallId,
        outcome: Settlement,
    },
    /// A write into a shared thread was refused: someone there could not
    /// have read what it drew on.
    WriteHeld {
        call: CallId,
        widening: Widening,
    },
    FrameStateWritten {
        call: CallId,
        revision: Revision,
    },
    /// Someone wrote the key first: what stands, for the brain to decide
    /// again.
    FrameStateConflict {
        call: CallId,
        current: Document,
        revision: Revision,
    },
    ScheduleFired(ScheduleNote),
    Stop(StopReason),
    Timeout(TimerId),
    /// The home opened again: every step that was committed, in order.
    Recovered(Vec<StepRecord>),
}

/// What the brain is asked.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BrainRequest {
    pub transcript: Transcript,
    pub tools: ToolList,
}

/// What a turn waits for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WaitFor {
    Card(CardId),
    Run(RunId),
}

/// A thread card to place: content with acts of its own, which carries no
/// authority.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CardSpec {
    /// The turn's own thread, or the one it was asked beside.
    pub thread: ThreadRef,
    pub kind: String,
    pub content: Document,
}

impl fmt::Debug for CardSpec {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "a card in {} of {} bytes",
            self.thread,
            self.content.bytes()
        )
    }
}

/// The page whose state a write is of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct FrameTarget(pub ThreadRef);

/// One key of a page's state.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct StateKey(pub String);

/// What to do next. It is committed before it is done.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Decision {
    CallBrain(BrainRequest),
    CallTool(ToolCall),
    /// In the turn's own thread.
    PostMessage(NewMessage),
    /// Where others read, as the person's Aqua.
    SayAloud {
        thread: SharedThreadId,
        line: NewMessage,
    },
    PlaceCard(CardSpec),
    WriteFrameState {
        target: FrameTarget,
        key: StateKey,
        value: Document,
        /// The revision the brain read. A write of another is a conflict.
        at_revision: Revision,
    },
    /// Ask the person whether a held write may be made after all.
    RequestScopeCard(Widening),
    Wait(WaitFor),
    EndTurn(EndReason),
}

/// The most characters one message holds.
pub const MAX_MESSAGE_CHARS: usize = 32_768;

/// Where the turn is after `event`, and what to do about it.
///
/// An event that comes too late, or that this turn does not wait for,
/// changes nothing and decides nothing.
pub fn step(state: &TurnState, event: TurnEvent) -> (TurnState, Vec<Decision>) {
    let mut next = state.clone();
    let decided = next.take(event);
    (next, decided)
}

impl TurnState {
    /// What the turn did, in a sentence or two, and not what was said in it.
    pub fn summary(&self) -> String {
        let made = self.transcript.0.iter().flat_map(|message| match message {
            Message::Aqua { calls, .. } => calls.as_slice(),
            Message::Person { .. } | Message::Tool { .. } => &[],
        });
        let mut made: Vec<_> = made.map(|call| call.operation.as_str()).collect();
        made.sort_unstable();
        made.dedup();
        let ended = match &self.phase {
            Phase::Idle | Phase::AwaitBrain | Phase::AwaitTool | Phase::AwaitCard => "Goes on.",
            Phase::Ended(EndReason::Answered) => "Answered.",
            Phase::Ended(EndReason::Stopped) => "Was stopped.",
            Phase::Ended(EndReason::Waiting) => "Waits for its person.",
            Phase::Ended(EndReason::Budget) => "Ran out of what it may spend.",
            Phase::Ended(EndReason::Timeout) => "Ran out of time.",
            Phase::Ended(EndReason::Failed(_)) => "Failed.",
        };
        if made.is_empty() {
            ended.to_owned()
        } else {
            format!("Called {}. {ended}", made.join(", "))
        }
    }

    fn take(&mut self, event: TurnEvent) -> Vec<Decision> {
        // The first end that is committed stands, whatever comes after it.
        if matches!(self.phase, Phase::Ended(_)) {
            return Vec::new();
        }
        match event {
            TurnEvent::Stop(_) => self.end(EndReason::Stopped),
            TurnEvent::Timeout(_) => self.end(EndReason::Timeout),
            TurnEvent::UserMessage(message) if self.phase == Phase::Idle => {
                self.transcript.0.push(message);
                self.ask()
            }
            TurnEvent::BrainDelta(Delta(piece)) if self.phase == Phase::AwaitBrain => {
                self.saying.0.push_str(&piece);
                Vec::new()
            }
            TurnEvent::BrainToolCall(call) if self.still_calling() => self.call(call),
            TurnEvent::BrainDone(end) if self.phase == Phase::AwaitBrain => self.answered(end),
            TurnEvent::ToolResult { call, result, read } => self.result(call, result, &read),
            TurnEvent::UserMessage(_)
            | TurnEvent::BrainDelta(_)
            | TurnEvent::BrainToolCall(_)
            | TurnEvent::BrainDone(_)
            // Nothing this turn decides raises a card, holds a write or
            // writes a page, so none of these is an answer to it.
            | TurnEvent::CardRaised { .. }
            | TurnEvent::CardSettled { .. }
            | TurnEvent::WriteHeld { .. }
            | TurnEvent::FrameStateWritten { .. }
            | TurnEvent::FrameStateConflict { .. }
            | TurnEvent::ScheduleFired(_)
            | TurnEvent::Recovered(_) => Vec::new(),
        }
    }

    fn end(&mut self, why: EndReason) -> Vec<Decision> {
        self.phase = Phase::Ended(why.clone());
        self.pending.clear();
        self.held = None;
        self.saying = Delta::default();
        vec![Decision::EndTurn(why)]
    }

    /// Asks the brain what comes next, as often as the turn may.
    fn ask(&mut self) -> Vec<Decision> {
        let Some(left) = self.budget.brain_calls.checked_sub(1) else {
            return self.end(EndReason::Budget);
        };
        self.budget.brain_calls = left;
        self.phase = Phase::AwaitBrain;
        vec![Decision::CallBrain(BrainRequest {
            transcript: self.transcript.clone(),
            tools: self.offered.clone(),
        })]
    }

    /// Whether the brain may still ask for a call: its answer has not come,
    /// or is one whose calls are all out.
    fn still_calling(&self) -> bool {
        self.phase == Phase::AwaitBrain
            || self.phase == Phase::AwaitTool
                && matches!(self.transcript.0.last(), Some(Message::Aqua { .. }))
    }

    fn call(&mut self, call: ToolCall) -> Vec<Decision> {
        let Some(left) = self.budget.tool_calls.checked_sub(1) else {
            return self.end(EndReason::Budget);
        };
        if self.phase == Phase::AwaitBrain {
            self.phase = Phase::AwaitTool;
            self.transcript.0.push(Message::Aqua {
                body: std::mem::take(&mut self.saying).0,
                calls: Vec::new(),
            });
        }
        let Some(Message::Aqua { calls, .. }) = self.transcript.0.last_mut() else {
            return Vec::new();
        };
        // Two calls of one name could not be told apart by their results.
        if calls.iter().any(|asked| asked.id == call.id) {
            return Vec::new();
        }
        self.budget.tool_calls = left;
        calls.push(call.clone());
        self.pending.push(PendingCall {
            call: call.clone(),
            card: None,
        });
        vec![Decision::CallTool(call)]
    }

    fn answered(&mut self, end: BrainEnd) -> Vec<Decision> {
        let body = match end {
            BrainEnd::Said(body) => body,
            BrainEnd::Failed(why) => return self.end(EndReason::Failed(why)),
        };
        let mut decided: Vec<Decision> = pieces(&body)
            .map(|piece| {
                Decision::PostMessage(NewMessage {
                    body: piece.to_owned(),
                })
            })
            .collect();
        self.transcript.0.push(Message::Aqua {
            body,
            calls: Vec::new(),
        });
        decided.extend(self.end(EndReason::Answered));
        decided
    }

    fn result(&mut self, call: CallId, outcome: ToolOutcome, read: &ScopeSet) -> Vec<Decision> {
        let Some(at) = self.pending.iter().position(|it| it.call.id == call) else {
            return Vec::new();
        };
        self.pending.remove(at);
        self.read_scopes.absorb(read);
        self.transcript.0.push(Message::Tool { call, outcome });
        if self.pending.is_empty() {
            self.ask()
        } else {
            Vec::new()
        }
    }
}

/// `body` as messages that each hold no more than one may.
fn pieces(body: &str) -> impl Iterator<Item = &str> {
    let mut rest = body;
    std::iter::from_fn(move || {
        if rest.is_empty() {
            return None;
        }
        let end = rest.char_indices().nth(MAX_MESSAGE_CHARS);
        let (piece, after) = rest.split_at(end.map_or(rest.len(), |(at, _)| at));
        rest = after;
        Some(piece)
    })
}

#[cfg(test)]
mod tests {
    use prima::AthanorId;
    use prima::testkit::{read_back, stored};

    use super::*;

    const WHY: Refusal = Refusal::new(Class::Unavailable, Reason::new("test"), "Not now.");

    fn person(body: &str) -> Message {
        Message::Person {
            id: MessageId::mint(1, [1; 10]),
            body: body.to_owned(),
        }
    }

    fn call(id: &str) -> ToolCall {
        ToolCall {
            id: CallId(id.to_owned()),
            operation: "run.start".to_owned(),
            args: r#"{"entry":"r:local.http"}"#.to_owned(),
            provider: None,
        }
    }

    fn scope(n: u8) -> ScopeSet {
        ScopeSet::from_iter([prima::ScopeId::Athanor(AthanorId::mint(1, [n; 10]))])
    }

    fn came(id: &str, read: ScopeSet) -> TurnEvent {
        TurnEvent::ToolResult {
            call: CallId(id.to_owned()),
            result: ToolOutcome::of(Value::from("a page")),
            read,
        }
    }

    fn said(body: &str) -> TurnEvent {
        TurnEvent::BrainDone(BrainEnd::Said(body.to_owned()))
    }

    const STOP: TurnEvent = TurnEvent::Stop(StopReason::Person);

    fn idle() -> TurnState {
        TurnState {
            phase: Phase::Idle,
            thread_kind: OwnThreadKind::Daily,
            beside: None,
            offered: ToolList(vec!["run.start".to_owned()]),
            read_scopes: scope(1),
            pending: vec![],
            held: None,
            budget: TurnBudget {
                brain_calls: 3,
                tool_calls: 3,
            },
            transcript: Transcript::default(),
            saying: Delta::default(),
        }
    }

    /// Where `state` is after `events`, and everything they decided.
    fn after(
        mut state: TurnState,
        events: impl IntoIterator<Item = TurnEvent>,
    ) -> (TurnState, Vec<Decision>) {
        let mut all = Vec::new();
        for event in events {
            let (next, decided) = step(&state, event);
            state = next;
            all.extend(decided);
        }
        (state, all)
    }

    fn asked() -> TurnState {
        after(idle(), [TurnEvent::UserMessage(person("Hi"))]).0
    }

    fn post(body: &str) -> Decision {
        Decision::PostMessage(NewMessage {
            body: body.to_owned(),
        })
    }

    #[test]
    fn a_message_asks_the_brain_and_its_answer_ends_the_turn() {
        let (state, decided) = step(&idle(), TurnEvent::UserMessage(person("Hi")));
        let request = BrainRequest {
            transcript: Transcript(vec![person("Hi")]),
            tools: idle().offered,
        };
        assert_eq!(decided, [Decision::CallBrain(request)]);
        assert_eq!(
            (&state.phase, state.budget.brain_calls),
            (&Phase::AwaitBrain, 2)
        );

        let (state, decided) = step(&state, said("Hello."));
        let ends = Decision::EndTurn(EndReason::Answered);
        assert_eq!(decided, [post("Hello."), ends]);
        assert_eq!(state.phase, Phase::Ended(EndReason::Answered));
    }

    #[test]
    fn a_call_is_made_and_what_it_came_to_goes_back_to_the_brain() {
        let (state, decided) = after(
            asked(),
            [
                TurnEvent::BrainDelta(Delta("I will look.".to_owned())),
                TurnEvent::BrainToolCall(call("c1")),
            ],
        );
        assert_eq!(decided, [Decision::CallTool(call("c1"))]);
        assert_eq!(state.phase, Phase::AwaitTool);

        let (state, decided) = step(&state, came("c1", scope(2)));
        let [Decision::CallBrain(request)] = &decided[..] else {
            panic!("{decided:?}")
        };
        let told = [
            person("Hi"),
            Message::Aqua {
                body: "I will look.".to_owned(),
                calls: vec![call("c1")],
            },
            Message::Tool {
                call: CallId("c1".to_owned()),
                outcome: ToolOutcome::of(Value::from("a page")),
            },
        ];
        assert_eq!(request.transcript.0, told);
        assert_eq!((&state.phase, state.pending.len()), (&Phase::AwaitBrain, 0));
        // What it read is what it may only say to those who could.
        let mut read = scope(1);
        read.absorb(&scope(2));
        assert_eq!(state.read_scopes, read);
    }

    #[test]
    fn the_brain_is_asked_once_every_call_of_its_answer_came_back() {
        let calls = ["c1", "c2", "c2"].map(|id| TurnEvent::BrainToolCall(call(id)));
        let (state, decided) = after(asked(), calls);
        assert_eq!(decided.len(), 2);
        // One nobody asked for is no result of this turn's.
        let (state, decided) = after(state, [came("c9", scope(9)), came("c2", scope(1))]);
        assert_eq!((&state.phase, decided.len()), (&Phase::AwaitTool, 0));
        assert_eq!(state.read_scopes, scope(1));
        // Its answer is over: it asks for nothing more until it is told.
        let late = step(&state, TurnEvent::BrainToolCall(call("c3")));
        assert_eq!(late, (state.clone(), vec![]));
        let (state, decided) = step(&state, came("c1", scope(1)));
        assert_eq!(state.phase, Phase::AwaitBrain);
        assert!(matches!(decided[..], [Decision::CallBrain(_)]));
    }

    #[test]
    fn a_stop_that_is_first_leaves_nothing_of_a_late_answer() {
        let (stopped, decided) = step(&asked(), STOP);
        assert_eq!(decided, [Decision::EndTurn(EndReason::Stopped)]);
        assert_eq!(stopped.phase, Phase::Ended(EndReason::Stopped));
        for late in [
            said("Hello."),
            TurnEvent::BrainToolCall(call("c1")),
            TurnEvent::BrainDelta(Delta("Hel".to_owned())),
            STOP,
        ] {
            assert_eq!(step(&stopped, late), (stopped.clone(), vec![]));
        }
    }

    #[test]
    fn an_answer_that_is_first_stands_after_a_late_stop() {
        let (answered, decided) = step(&asked(), said("Hello."));
        assert_eq!(decided[0], post("Hello."));
        assert_eq!(step(&answered, STOP), (answered.clone(), vec![]));
        assert_eq!(answered.phase, Phase::Ended(EndReason::Answered));
        let last = Message::Aqua {
            body: "Hello.".to_owned(),
            calls: vec![],
        };
        assert_eq!(answered.transcript.0.last(), Some(&last));
    }

    #[test]
    fn a_stop_while_a_call_is_out_ends_the_turn_and_its_result_is_dropped() {
        let (state, _) = step(&asked(), TurnEvent::BrainToolCall(call("c1")));
        let (stopped, decided) = step(&state, STOP);
        assert_eq!(decided, [Decision::EndTurn(EndReason::Stopped)]);
        assert_eq!(stopped.pending, []);
        assert_eq!(
            step(&stopped, came("c1", scope(2))),
            (stopped.clone(), vec![])
        );
    }

    #[test]
    fn a_turn_ends_with_what_it_may_spend() {
        let poor = |brain_calls, tool_calls| TurnState {
            budget: TurnBudget {
                brain_calls,
                tool_calls,
            },
            ..idle()
        };
        let hi = || TurnEvent::UserMessage(person("Hi"));
        let calls = || TurnEvent::BrainToolCall(call("c1"));
        let cases = [
            (poor(0, 1), vec![hi()]),
            (poor(1, 0), vec![hi(), calls()]),
            (poor(1, 1), vec![hi(), calls(), came("c1", scope(1))]),
        ];
        for (state, events) in cases {
            let (state, decided) = after(state, events);
            assert_eq!(state.phase, Phase::Ended(EndReason::Budget));
            assert_eq!(decided.last(), Some(&Decision::EndTurn(EndReason::Budget)));
        }
    }

    #[test]
    fn a_brain_that_fails_or_is_too_slow_ends_the_turn_and_says_nothing() {
        let failed = TurnEvent::BrainDone(BrainEnd::Failed(WHY));
        for (event, why) in [
            (failed, EndReason::Failed(WHY)),
            (TurnEvent::Timeout(TimerId::Brain), EndReason::Timeout),
        ] {
            let (state, decided) = step(&asked(), event);
            assert_eq!(decided, [Decision::EndTurn(why.clone())]);
            assert_eq!(state.phase, Phase::Ended(why));
        }
    }

    #[test]
    fn no_end_is_ever_undone_and_no_event_is_a_defect() {
        let events = || {
            [
                TurnEvent::UserMessage(person("Ho")),
                TurnEvent::BrainDelta(Delta("Hel".to_owned())),
                TurnEvent::BrainToolCall(call("c1")),
                came("c1", scope(2)),
                said("Hello."),
                TurnEvent::ScheduleFired(ScheduleNote {
                    schedule: "s".to_owned(),
                    body: "b".to_owned(),
                }),
                TurnEvent::Recovered(vec![]),
                TurnEvent::Timeout(TimerId::Turn),
                STOP,
            ]
        };
        // Every order of three of them.
        for a in events() {
            for b in events() {
                for c in events() {
                    let mut state = idle();
                    for event in [a.clone(), b.clone(), c] {
                        let (next, decided) = step(&state, event);
                        assert!(
                            state
                                .read_scopes
                                .iter()
                                .all(|it| next.read_scopes.contains(it))
                        );
                        if let Phase::Ended(_) = state.phase {
                            assert_eq!((&next, decided.len()), (&state, 0));
                        }
                        state = next;
                    }
                }
            }
        }
    }

    #[test]
    fn an_answer_longer_than_a_message_is_several() {
        let long = "é".repeat(MAX_MESSAGE_CHARS) + "!";
        let (_, decided) = step(&asked(), said(&long));
        let posted: Vec<_> = decided
            .iter()
            .filter_map(|decision| match decision {
                Decision::PostMessage(message) => Some(message.body.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(posted.concat(), long);
        assert_eq!(posted[1], "!");
    }

    #[test]
    fn a_result_too_long_to_keep_is_its_beginning() {
        let long = Value::Text("é".repeat(MAX_RESULT_BYTES));
        let ToolOutcome::Done(kept) = ToolOutcome::of(long) else {
            panic!("it was done")
        };
        assert!(kept.bytes() < MAX_RESULT_BYTES + 100, "{}", kept.bytes());
        assert!(kept.value().as_text().unwrap().ends_with("too long]"));
    }

    #[test]
    fn a_transcript_is_shortened_a_question_at_a_time() {
        let answer = |body: &str| Message::Aqua {
            body: body.to_owned(),
            calls: vec![],
        };
        let whole = [
            answer("0"),
            person("a"),
            answer("1"),
            person("b"),
            answer("2"),
        ];
        let shorter = Transcript(whole.to_vec()).shorter().unwrap();
        assert_eq!(shorter.0, whole[3..]);
        assert_eq!(shorter.shorter(), None);
        assert_eq!(Transcript::default().shorter(), None);
    }

    #[test]
    fn arguments_that_are_no_object_are_none() {
        for args in ["", "{", "[1]", "null"] {
            let malformed = ToolCall {
                args: args.to_owned(),
                ..call("c1")
            };
            let why = malformed.document().unwrap_err();
            assert_eq!(why.class, Class::InvalidArgument, "{args}");
        }
        assert!(call("c1").document().is_ok());
    }

    #[test]
    fn a_turn_says_what_it_did_and_how_it_ended() {
        let call = TurnEvent::BrainToolCall(call("c1"));
        let (state, _) = after(asked(), [call, came("c1", scope(1)), said("Hello.")]);
        assert_eq!(state.summary(), "Called run.start. Answered.");
        assert_eq!(step(&asked(), STOP).0.summary(), "Was stopped.");
    }

    #[test]
    fn a_state_is_stored_and_read_back() {
        let (state, _) = after(
            asked(),
            [
                TurnEvent::BrainToolCall(call("c1")),
                TurnEvent::BrainToolCall(call("c2")),
                came("c1", scope(2)),
            ],
        );
        let text = stored(&state);
        assert_eq!(read_back::<TurnState>(&text), state);
        let (ended, _) = step(&state, STOP);
        let text = stored(&ended);
        assert!(text.contains(r#""phase":{"ended":"stopped"}"#), "{text}");
    }

    #[test]
    fn nothing_a_brain_wrote_is_printed() {
        const WRITTEN: &str = "hunter2";
        let text = || WRITTEN.to_owned();
        let id = || CallId(text());
        let call = ToolCall {
            id: id(),
            operation: text(),
            args: text(),
            provider: Some(text()),
        };
        let answer = Document::parse(r#"{"hunter2":"hunter2"}"#).unwrap();
        let state = TurnState {
            saying: Delta(text()),
            pending: vec![PendingCall {
                call: call.clone(),
                card: None,
            }],
            transcript: Transcript(vec![
                Message::Aqua {
                    body: text(),
                    calls: vec![call.clone()],
                },
                Message::Tool {
                    call: id(),
                    outcome: ToolOutcome::Done(answer.clone()),
                },
            ]),
            ..idle()
        };
        let events = [
            TurnEvent::BrainDelta(Delta(text())),
            TurnEvent::BrainToolCall(call.clone()),
            TurnEvent::BrainDone(BrainEnd::Said(text())),
            TurnEvent::ToolResult {
                call: id(),
                result: ToolOutcome::Done(answer.clone()),
                read: scope(1),
            },
            TurnEvent::CardSettled {
                call: id(),
                outcome: Settlement::Allowed,
            },
        ];
        let thread = ThreadRef::Own(prima::ThreadId::mint(1, [1; 10]));
        let decisions = [
            Decision::CallTool(call),
            Decision::CallBrain(BrainRequest {
                transcript: state.transcript.clone(),
                tools: idle().offered,
            }),
            Decision::PostMessage(NewMessage { body: text() }),
            Decision::PlaceCard(CardSpec {
                thread,
                kind: text(),
                content: answer.clone(),
            }),
            Decision::WriteFrameState {
                target: FrameTarget(thread),
                key: StateKey(text()),
                value: answer,
                at_revision: Revision(1),
            },
        ];
        for printed in [
            format!("{state:?}{state:#?}"),
            format!("{:?}", state.transcript),
            format!("{events:?}{events:#?}"),
            format!("{decisions:?}{decisions:#?}"),
        ] {
            // Nor is it here, when it is.
            assert!(!printed.contains(WRITTEN));
        }
    }
}
