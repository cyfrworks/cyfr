// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::fmt;

use prima::json::Document;
use prima::{CardId, MessageId, Refusal, Revision, RunId, ScopeSet, SharedThreadId, ThreadRef};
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
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct CallId(pub String);

/// The operations a brain is offered, by name. It is an offer: the Gate
/// decides every call.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ToolList(pub Vec<String>);

/// A call the brain asked for, not yet believed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ToolCall {
    pub id: CallId,
    pub operation: String,
    pub args: Document,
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
}

/// A piece of what the brain is saying, for whoever watches. The whole comes
/// with `BrainDone`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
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
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CardSpec {
    /// The turn's own thread, or the one it was asked beside.
    pub thread: ThreadRef,
    pub kind: String,
    pub content: Document,
}

/// The page whose state a write is of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct FrameTarget(pub ThreadRef);

/// One key of a page's state.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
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

/// Where the turn is after `event`, and what to do about it.
pub fn step(state: &TurnState, event: TurnEvent) -> (TurnState, Vec<Decision>) {
    todo!()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_state_is_stored_and_read_back() {
        let state = TurnState {
            phase: Phase::Ended(EndReason::Answered),
            thread_kind: OwnThreadKind::Daily,
            beside: None,
            offered: ToolList(vec!["run.start".to_owned()]),
            read_scopes: ScopeSet::new(),
            pending: vec![PendingCall {
                call: ToolCall {
                    id: CallId("c1".to_owned()),
                    operation: "run.start".to_owned(),
                    args: Document::parse(r#"{"entry":"r:local.http"}"#).unwrap(),
                },
                card: None,
            }],
            held: None,
            budget: TurnBudget {
                brain_calls: 3,
                tool_calls: 9,
            },
            transcript: Transcript(vec![Message::Aqua {
                body: "Hi".to_owned(),
                calls: vec![],
            }]),
        };
        let stored = prima::testkit::stored(&state);
        assert_eq!(prima::testkit::read_back::<TurnState>(&stored), state);
        assert!(
            stored.contains(r#""phase":{"ended":"answered"}"#),
            "{stored}"
        );
    }
}
