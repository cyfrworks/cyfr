// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::fmt;

use prima::answer::{MAX_RESULT_BYTES, begins};
use prima::json::{self, Document, Members, Value, object};
use prima::{
    CardId, Class, MessageId, Reason, Refusal, ScopeSet, SharedThreadId, ThreadId, ThreadRef,
};
use serde::{Deserialize, Serialize};

use crate::Widening;
use crate::brain::to_model;
use crate::parse::{Parsed, THREAD, parse};
use crate::tiles::TileEdit;
use crate::words::{Picture, Pointed, Sight};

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
    /// the card carries it on from what was said.
    Waiting,
    Budget,
    Timeout,
    Failed(Refusal),
}

/// The brain's own name for a call it asked for.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct CallId(pub String);

/// What a brain named, by its length: it may be any text at all.
macro_rules! names_unsaid {
    ($($name:ident),+) => {$(
        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{} of {} bytes", stringify!($name), self.0.len())
            }
        }
    )+};
}
names_unsaid!(CallId, Delta);

/// What a brain is offered, by name: operations of the catalog and what a
/// turn does itself (`crate::parse`). It is an offer: the Gate decides
/// every call.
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
    /// Whether both ask for the very same, however it is written down.
    fn asks_the_same_as(&self, other: &Self) -> bool {
        let same = self.document().ok().zip(other.document().ok());
        let same = same.is_some_and(|(one, other)| one.value() == other.value());
        self.operation == other.operation && same
    }

    /// Its arguments, if they are an object as a call's are.
    pub fn document(&self) -> Result<Document, Refusal> {
        const UNREADABLE: Refusal = Refusal::new(
            Class::InvalidArgument,
            Reason::new("arguments_malformed"),
            "The call's arguments couldn't be read.",
        );
        let read = Document::parse(&self.args).map_err(|_| UNREADABLE)?;
        read.value().as_object().ok_or(UNREADABLE)?;
        Ok(read)
    }
}

/// A call that is out, the card it waits at, and, of a turn that ended there,
/// how that card was settled since.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PendingCall {
    pub call: ToolCall,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub card: Option<CardId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settled: Option<Settlement>,
}

/// What a call came to.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolOutcome {
    Done(Document),
    /// It looked at a picture. What was answered says what it is, and the
    /// picture itself is kept by where it is.
    Looked {
        answer: Document,
        picture: Picture,
    },
    Refused(Refusal),
    /// It may have happened. The brain is told so, and it is not repeated.
    Uncertain,
}

/// What the beginning of a result ends with.
const CUT: &str = " [cut: the rest was too long]";

impl ToolOutcome {
    /// What an operation of CYFR's answered. Where that is past
    /// `MAX_RESULT_BYTES`, each row of a list and each thing it describes is told
    /// by what is short of it: what is long is left out, the longest first, and
    /// how long it was is said in its place. No row is cut and none is missing,
    /// so whoever reads on does so from the last.
    pub fn answered(mut answer: Value) -> Self {
        while json::write(&answer).len() > MAX_RESULT_BYTES {
            match without_the_longest(&answer) {
                Some(shorter) => answer = shorter,
                None => break,
            }
        }
        Self::of(answer)
    }

    /// What was answered. One past `MAX_RESULT_BYTES` is its beginning, as a
    /// text that says so.
    pub fn of(answer: Value) -> Self {
        let mut text = json::write(&answer);
        if text.len() > MAX_RESULT_BYTES {
            // Within the quotes around it.
            let kept = begins(&text, MAX_RESULT_BYTES - CUT.len() - 2);
            text = json::write(&Value::Text(format!("{kept}{CUT}")));
        }
        // What was just written reads.
        Document::parse(&text).map_or(Self::Uncertain, Self::Done)
    }
}

/// What a part of an answer says of what was left out of it: how many bytes
/// each was written in, by its name.
const LEFT_OUT: &str = "left_out";
/// What is no longer than this names a part, and is never left out.
const SHORT: usize = 256;

/// `answer` without the longest thing that a part of it holds. Its parts are the
/// rows of its lists and the things it describes, and a list within one is none
/// of what is left out: its beginning says more. None where there is nothing
/// long in any.
fn without_the_longest(answer: &Value) -> Option<Value> {
    let (case, held) = answer.as_object()?.iter().next()?;
    let held = held.as_object()?;
    let mut longest: Option<(usize, &str, usize, &str)> = None;
    for (name, value) in held.iter() {
        let rows = value.as_list().unwrap_or(std::slice::from_ref(value));
        for (row, part) in rows.iter().enumerate() {
            for (field, value) in part.as_object().into_iter().flat_map(Members::iter) {
                let bytes = json::write(value).len();
                let is_longer = longest.is_none_or(|(most, ..)| bytes > most);
                let goes = value.as_list().is_none() && field != LEFT_OUT && bytes > SHORT;
                if goes && is_longer {
                    longest = Some((bytes, name, row, field));
                }
            }
        }
    }
    let (bytes, name, row, field) = longest?;
    let without = |part: &Value| {
        let mut part = part.as_object().cloned().unwrap_or_default();
        part.remove(field);
        let said = part.get(LEFT_OUT).and_then(Value::as_object).cloned();
        let mut said = said.unwrap_or_default();
        said.insert(field.to_owned(), (bytes as u64).into());
        part.insert(LEFT_OUT.to_owned(), Value::Object(said));
        Value::Object(part)
    };
    let mut held = held.clone();
    let shorter = match held.get(name)? {
        Value::List(rows) => {
            let mut rows = rows.clone();
            rows[row] = without(&rows[row]);
            Value::List(rows)
        }
        part => without(part),
    };
    held.insert(name.to_owned(), shorter);
    Some(object([(case, Value::Object(held))]))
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
    /// The first complete exchange after the leading history fragment or
    /// oldest exchange. Everything from `history` onward is current work.
    pub fn history_cut(&self, history: usize) -> Option<usize> {
        let before = self.0.get(..history)?;
        let start = |at| {
            let context = before[..at]
                .iter()
                .rev()
                .take_while(|message| matches!(message, Message::Context { .. }))
                .count();
            at - context
        };
        before
            .iter()
            .enumerate()
            .filter_map(|(at, message)| message.starts_exchange().then_some(at))
            .map(start)
            .chain(std::iter::once(history))
            .find(|at| *at > 0)
    }

    /// The picture that was looked at last, the call that did, and the place
    /// of what that came to.
    pub fn newest_picture(&self) -> Option<(usize, &CallId, &Picture)> {
        let mut newest = self.0.iter().enumerate().rev();
        newest.find_map(|(at, message)| match message {
            Message::Tool {
                call,
                outcome: ToolOutcome::Looked { picture, .. },
            } => Some((at, call, picture)),
            _ => None,
        })
    }

    /// The tool that what stands at `at` came of, by the name a brain knows
    /// it by: that of the nearest call before it with its id. An id is one
    /// call's alone only within one answer, and a later answer may use it again.
    pub fn tool_at(&self, at: usize) -> String {
        let (before, after) = self.0.split_at(at.min(self.0.len()));
        let Some(Message::Tool { call: id, .. }) = after.first() else {
            return String::new();
        };
        let mut calls = before.iter().rev().flat_map(|message| match message {
            Message::Aqua { calls, .. } => calls.as_slice(),
            Message::Person { .. }
            | Message::Note { .. }
            | Message::Context { .. }
            | Message::Tool { .. } => &[],
        });
        let made = calls.find(|call| call.id == *id);
        made.map_or_else(String::new, |call| to_model(&call.operation))
    }

    /// The calls of the last answer that asked for any, each with what it came to,
    /// if that is here.
    fn last_calls(&self) -> impl Iterator<Item = (&ToolCall, Option<&ToolOutcome>)> {
        let at = self.0.iter().rposition(
            |message| matches!(message, Message::Aqua { calls, .. } if !calls.is_empty()),
        );
        let (asked, after) = at.map_or((&[][..], &[][..]), |at| match &self.0[at] {
            Message::Aqua { calls, .. } => (calls.as_slice(), &self.0[at + 1..]),
            Message::Person { .. }
            | Message::Note { .. }
            | Message::Context { .. }
            | Message::Tool { .. } => (&[][..], &[][..]),
        });
        asked.iter().map(move |call| {
            let came = after.iter().find_map(|message| match message {
                Message::Tool { call: of, outcome } if *of == call.id => Some(outcome),
                _ => None,
            });
            (call, came)
        })
    }
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Message {
    Person {
        id: MessageId,
        body: String,
        /// What they point at with it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        points: Option<Pointed>,
        /// When it was sent, in the home's words. None where that was not kept.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sent: Option<String>,
    },
    /// What the home says: a schedule's note, or what a card was settled as.
    Note {
        body: String,
        /// When it was sent, in the home's words. None where that was not kept.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sent: Option<String>,
    },
    /// What the home puts beside the next trigger for the brain to read.
    Context {
        body: String,
    },
    Aqua {
        body: String,
        calls: Vec<ToolCall>,
    },
    Tool {
        call: CallId,
        outcome: ToolOutcome,
    },
}

impl Message {
    pub fn starts_exchange(&self) -> bool {
        matches!(self, Self::Person { .. } | Self::Note { .. })
    }

    /// What it says, without who said it, and beside that, each by itself, what
    /// its person points at with it and when it was sent. It is the same each
    /// time it is told, so what stands after it is told after the same.
    pub fn said(&self) -> Vec<String> {
        match self {
            Self::Person {
                body, points, sent, ..
            } => {
                let points = points.iter().map(Pointed::told);
                let said = std::iter::once(body.clone()).chain(points);
                said.chain(sent.clone()).collect()
            }
            Self::Note { body, sent } => {
                std::iter::once(body.clone()).chain(sent.clone()).collect()
            }
            Self::Context { body } | Self::Aqua { body, .. } => vec![body.clone()],
            Self::Tool { outcome, .. } => vec![outcome.told(Sight::Older).0],
        }
    }
}

/// Whose it is and never what it says.
impl fmt::Debug for Message {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Person { id, body, .. } => write!(f, "{id} of {} bytes", body.len()),
            Self::Note { body, .. } => write!(f, "a note of {} bytes", body.len()),
            Self::Context { body } => write!(f, "context of {} bytes", body.len()),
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

/// A call that asks the same as another of its answer. That one is done, and this one
/// comes to what that does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Second {
    pub call: CallId,
    pub of: CallId,
}

/// Everything `step` needs to know of a turn.
///
/// One that begins is `Idle`, and its transcript what was said before.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TurnState {
    pub phase: Phase,
    /// The thread it is of, its person's own.
    pub thread: ThreadId,
    /// The shared thread its question was asked beside. It writes into that
    /// one and no other.
    pub beside: Option<SharedThreadId>,
    /// Whether its person is there to be asked. One nobody watches does not
    /// wait at a card: it ends, and the card waits.
    pub watched: bool,
    pub offered: ToolList,
    /// Everything it drew on. It only grows.
    pub read_scopes: ScopeSet,
    /// The calls that are out. Of a turn that ended at a card, those that
    /// wait at one.
    pub pending: Vec<PendingCall>,
    /// The calls of the last answer that are one step with another of it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub seconds: Vec<Second>,
    pub held: Option<HeldWrite>,
    pub budget: TurnBudget,
    /// The transcript prefix from before the messages this turn answers.
    #[serde(default)]
    pub history: usize,
    /// Whether a model request of this turn left out earlier person messages.
    #[serde(default)]
    pub omitted_history: bool,
    pub transcript: Transcript,
    /// What the brain has said so far of the answer it is giving.
    pub saying: Delta,
    /// Whether the brain is still asking for calls: what they come to is
    /// told once it is through.
    pub answering: bool,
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
    /// It asked for its calls, and waits for what they come to.
    Asked,
    /// It could not answer.
    Failed(Refusal),
}

impl fmt::Debug for BrainEnd {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Said(body) => write!(f, "an answer of {} bytes", body.len()),
            Self::Asked => f.write_str("calls"),
            Self::Failed(why) => write!(f, "{why:?}"),
        }
    }
}

/// What became of a card.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Settlement {
    Allowed,
    Denied,
    /// Its time ran out: its person said neither yes nor no.
    Unanswered,
    /// What it asked about is not so any more, its credential or who reads there, and
    /// nobody said no: the call is made again, and is told that or asked anew.
    Gone,
}

impl Settlement {
    /// Why what waited at the card is not done, where it is not.
    fn refusal(self) -> Option<Refusal> {
        match self {
            Self::Allowed | Self::Gone => None,
            Self::Denied => Some(DENIED),
            Self::Unanswered => Some(UNANSWERED),
        }
    }
}

/// What a schedule or a webhook says when it fires.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ScheduleNote {
    pub body: String,
    /// When it fired, in the home's words.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sent: Option<String>,
}

prima::lengths_only! {
    NewMessage { body }
    ScheduleNote { body }
}

/// A step that was committed before the home was closed on its turn.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StepRecord {
    pub decision: Decision,
    /// What it came to, or none when nothing says whether it happened.
    pub outcome: Option<ToolOutcome>,
    /// Whether doing it again under its key does it once all the same: a
    /// read, or what its owner knows again by that key.
    pub repeatable: bool,
}

/// Something that happened to a turn.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnEvent {
    UserMessage(Message),
    /// What the brain that is asked drew on to answer: the turn has read it.
    BrainDrew(ScopeSet),
    BrainDelta(Delta),
    /// One call the brain asked for. An answer that asks for several gives
    /// one event for each, and `BrainDone(BrainEnd::Asked)` after the last.
    BrainToolCall(ToolCall),
    BrainDone(BrainEnd),
    ToolResult {
        call: CallId,
        result: ToolOutcome,
        read: ScopeSet,
    },
    /// The answer of the call that raised the card, and what that was worked
    /// out from: whoever is told of the card has read it.
    CardRaised {
        call: CallId,
        card: CardId,
        read: ScopeSet,
    },
    /// The same of a card that was raised for another call of the same answer, `of`.
    CardShared {
        call: CallId,
        of: CallId,
        read: ScopeSet,
    },
    /// Of a card this turn waits at, or of one it ended at: that is kept beside
    /// its call until the turn is taken up again.
    CardSettled {
        call: CallId,
        outcome: Settlement,
    },
    /// Of a turn that ended at its cards, some of which were settled since: it
    /// goes on from where it was.
    TakenUp,
    /// Of such a turn too: what waited at the cards that were settled is not to
    /// be done, and the brain is not asked. It ends for good, unless another
    /// call of it waits at a card still.
    LeftUndone,
    /// A write into a shared thread was refused: someone there could not
    /// have read what it drew on.
    WriteHeld {
        call: CallId,
        widening: Widening,
    },
    ScheduleFired(ScheduleNote),
    /// Something else goes on in its thread while it waits at its cards: it
    /// ends there, and each of them waits for its person still.
    SetAside,
    /// Its person stopped it, the right it was admitted under is gone, they sit no
    /// more in the thread it was asked beside, or nobody carries it on.
    Stop,
    /// It cannot be carried on, for this, and nobody stopped it.
    Failed(Refusal),
    /// Its time ran out.
    Timeout,
    /// The home opened again: every step that was committed, in order.
    Recovered(Vec<StepRecord>),
}

/// What the brain is asked.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BrainRequest {
    pub transcript: Transcript,
    pub tools: ToolList,
    pub history: usize,
}

/// What a turn waits for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WaitFor {
    Card(CardId),
}

/// Where a turn writes: its own thread, or the one it was asked beside. It
/// names no other.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Place {
    Own,
    Beside(SharedThreadId),
}

/// Tiles to put in a thread, or to change there: all of them, or none.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TilesSpec {
    /// The call that asked for it.
    pub call: CallId,
    pub place: Place,
    pub tiles: Vec<TileEdit>,
}

impl fmt::Debug for TilesSpec {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?} in {:?}", self.tiles, self.place)
    }
}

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
        /// The call that asked for it.
        call: CallId,
        thread: SharedThreadId,
        line: NewMessage,
    },
    PutTiles(TilesSpec),
    /// Ask the person whether the held write may be made after all.
    RequestScopeCard(Widening),
    Wait(WaitFor),
    EndTurn(EndReason),
}

impl Decision {
    /// The call that asked for it, of what a call asks for.
    pub fn call(&self) -> Option<&CallId> {
        match self {
            Self::CallTool(call) => Some(&call.id),
            Self::SayAloud { call, .. } => Some(call),
            Self::PutTiles(spec) => Some(&spec.call),
            Self::CallBrain(_)
            | Self::PostMessage(_)
            | Self::RequestScopeCard(_)
            | Self::Wait(_)
            | Self::EndTurn(_) => None,
        }
    }

    /// Whether it writes where others read.
    fn is_aloud(&self) -> bool {
        match self {
            Self::SayAloud { .. } => true,
            Self::PutTiles(spec) => matches!(spec.place, Place::Beside(_)),
            Self::CallBrain(_)
            | Self::CallTool(_)
            | Self::PostMessage(_)
            | Self::RequestScopeCard(_)
            | Self::Wait(_)
            | Self::EndTurn(_) => false,
        }
    }
}

/// The most characters one message holds.
pub const MAX_MESSAGE_CHARS: usize = 32_768;

const NOT_OFFERED: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_offered"),
    "There is no such tool here.",
);
const NOT_BESIDE: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("no_thread_beside"),
    "This was not asked beside a shared thread, so nothing of it goes into one.",
);
const DENIED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("denied_by_person"),
    "Your person said no to this.",
);
const UNANSWERED: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("unanswered_by_person"),
    "Your person did not answer the card for this in time, so it was not done. That is not a no. \
     Tell them what is left undone, and do not ask again by yourself.",
);
const HELD_ALREADY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("write_already_held"),
    "Something else waits for your person's yes. Do this again once that is decided.",
);
const DROPPED: Refusal = Refusal::new(
    Class::Cancelled,
    Reason::new("turn_ended_first"),
    "This was not done: what asked for it ended first.",
);
const SAID_NOTHING: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("brain_said_nothing"),
    "The model or program gave no answer.",
);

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
    /// Whether `call` waits at `card`, and nobody has said yet how that was
    /// settled.
    pub fn waits_at(&self, call: &CallId, card: CardId) -> bool {
        let mut out = self.pending.iter();
        out.any(|it| it.call.id == *call && it.card == Some(card) && it.settled.is_none())
    }

    /// Whether `call` is one step with another, and so is none of its own.
    fn is_second(&self, call: &CallId) -> bool {
        self.seconds.iter().any(|it| it.call == *call)
    }

    /// Whether all that it does is wait for its person: nothing else of it is
    /// out, and its brain asks for nothing more.
    pub fn only_waits(&self) -> bool {
        let mut out = self.pending.iter();
        self.phase == Phase::AwaitCard && !self.answering && out.all(|it| it.card.is_some())
    }

    /// The calls of a turn that ended at its cards which were settled since,
    /// and how each was.
    pub fn settled(&self) -> impl Iterator<Item = (&ToolCall, Settlement)> {
        let waited = self.pending.iter();
        waited.filter_map(|it| Some((&it.call, it.settled?)))
    }

    /// What the turn did, in a sentence or two, and not what was said in it:
    /// what it called, and how it ended. Nothing of a turn that called nothing:
    /// there is what was said, and no more to it.
    pub fn summary(&self) -> String {
        let made = self.transcript.0.iter().flat_map(|message| match message {
            Message::Aqua { calls, .. } => calls.as_slice(),
            Message::Person { .. }
            | Message::Note { .. }
            | Message::Context { .. }
            | Message::Tool { .. } => &[],
        });
        let mut made: Vec<_> = made.map(|call| call.operation.as_str()).collect();
        made.sort_unstable();
        made.dedup();
        if made.is_empty() {
            return String::new();
        }
        let ended = match &self.phase {
            Phase::Idle | Phase::AwaitBrain | Phase::AwaitTool | Phase::AwaitCard => {
                "Still running."
            }
            Phase::Ended(EndReason::Answered) => "Answered.",
            Phase::Ended(EndReason::Stopped) => "Stopped.",
            Phase::Ended(EndReason::Waiting) => "Waiting for its person.",
            Phase::Ended(EndReason::Budget) => "Reached its limit.",
            Phase::Ended(EndReason::Timeout) => "Ran out of time.",
            Phase::Ended(EndReason::Failed(why)) => &format!("Failed: {}", why.message),
        };
        format!("Called {}. {ended}", made.join(", "))
    }

    fn take(&mut self, event: TurnEvent) -> Vec<Decision> {
        // The first end that is committed stands, whatever comes after it.
        if let Phase::Ended(_) = self.phase {
            if let TurnEvent::CardSettled { call, outcome } = event {
                self.keeps(&call, outcome);
            }
            return Vec::new();
        }
        let (idle, asked) = (self.phase == Phase::Idle, self.phase == Phase::AwaitBrain);
        match event {
            TurnEvent::Stop => self.end(EndReason::Stopped),
            TurnEvent::SetAside if self.phase == Phase::AwaitCard => self.end(EndReason::Waiting),
            TurnEvent::Failed(why) => self.end(EndReason::Failed(why)),
            TurnEvent::Timeout => self.end(EndReason::Timeout),
            TurnEvent::UserMessage(message) if idle => {
                self.transcript.0.push(message);
                self.ask()
            }
            TurnEvent::ScheduleFired(note) if idle => {
                let (body, sent) = (note.body, note.sent);
                self.transcript.0.push(Message::Note { body, sent });
                self.ask()
            }
            TurnEvent::TakenUp if idle => self.taken_up(),
            TurnEvent::LeftUndone if idle => self.leaves_undone(),
            TurnEvent::BrainDrew(read) if asked => {
                self.read_scopes.absorb(&read);
                Vec::new()
            }
            TurnEvent::BrainDelta(Delta(piece)) if asked => {
                self.saying.0.push_str(&piece);
                Vec::new()
            }
            TurnEvent::BrainToolCall(call) if asked || self.answering => self.call(call),
            TurnEvent::BrainDone(end) if asked => self.answered(end),
            TurnEvent::BrainDone(end) if self.answering => self.asked_all(end),
            TurnEvent::ToolResult { call, result, read } => self.result(&call, result, &read),
            TurnEvent::CardRaised { call, card, read } => self.raised(&call, card, &read),
            TurnEvent::CardShared { call, of, read } => self.shares(&call, of, &read),
            TurnEvent::CardSettled { call, outcome } => self.hears(&call, outcome),
            TurnEvent::WriteHeld { call, widening } => self.holds(&call, widening),
            TurnEvent::Recovered(steps) => self.recovered(steps),
            TurnEvent::SetAside
            | TurnEvent::TakenUp
            | TurnEvent::LeftUndone
            | TurnEvent::UserMessage(_)
            | TurnEvent::ScheduleFired(_)
            | TurnEvent::BrainDrew(_)
            | TurnEvent::BrainDelta(_)
            | TurnEvent::BrainToolCall(_)
            | TurnEvent::BrainDone(_) => Vec::new(),
        }
    }

    fn end(&mut self, why: EndReason) -> Vec<Decision> {
        self.phase = Phase::Ended(why.clone());
        let waits = why == EndReason::Waiting;
        self.pending.retain(|it| waits && it.card.is_some());
        let pending = &self.pending;
        let waits = |call: &CallId| pending.iter().any(|it| it.call.id == *call);
        self.seconds.retain(|it| waits(&it.of));
        self.held = None;
        self.saying = Delta::default();
        self.answering = false;
        vec![Decision::EndTurn(why)]
    }

    /// Asks the brain what comes next, as often as the turn may.
    fn ask(&mut self) -> Vec<Decision> {
        let Some(left) = self.budget.brain_calls.checked_sub(1) else {
            return self.end(EndReason::Budget);
        };
        self.budget.brain_calls = left;
        self.phase = Phase::AwaitBrain;
        vec![self.request()]
    }

    fn request(&self) -> Decision {
        Decision::CallBrain(BrainRequest {
            transcript: self.transcript.clone(),
            tools: self.offered.clone(),
            history: self.history,
        })
    }

    /// What the call `call` that is out asks for, as it was decided.
    pub fn decides(&self, call: &CallId) -> Option<Decision> {
        let out = self.pending.iter().find(|it| it.call.id == *call)?;
        self.decision(&out.call).ok()
    }

    /// The brain is to be asked as it was when the turn last asked it.
    pub fn asks(&self) -> Option<Decision> {
        (self.phase == Phase::AwaitBrain).then(|| self.request())
    }

    /// Where the turn is with what is out: at a card while a call waits at
    /// one, at its calls while any is out or the brain may still ask for
    /// one, and else at the brain, which is told what they came to.
    fn goes_on(&mut self) -> Vec<Decision> {
        let at_card = self.held.is_some() || self.pending.iter().any(|it| it.card.is_some());
        if at_card {
            self.phase = Phase::AwaitCard;
        } else if !self.pending.is_empty() || self.answering {
            self.phase = Phase::AwaitTool;
        } else {
            return self.ask();
        }
        Vec::new()
    }

    /// What `call` asks for, or why it is none: it does not read, the brain
    /// was not offered it, or it reaches where this turn does not.
    fn decision(&self, call: &ToolCall) -> Result<Decision, Refusal> {
        let parsed = parse(call)?;
        if !self.offered.0.contains(&call.operation) {
            return Err(NOT_OFFERED);
        }
        let id = || call.id.clone();
        let place = |beside: bool| match (beside, self.beside) {
            (false, _) => Ok(Place::Own),
            (true, Some(thread)) => Ok(Place::Beside(thread)),
            (true, None) => Err(NOT_BESIDE),
        };
        Ok(match parsed {
            Parsed::Operation => Decision::CallTool(call.clone()),
            Parsed::InThread { beside, mut args } => {
                let thread = match place(beside)? {
                    Place::Own => ThreadRef::Own(self.thread),
                    Place::Beside(thread) => ThreadRef::Shared(thread),
                };
                let thread = Value::Text(thread.to_string());
                args.insert(THREAD.to_owned(), thread);
                Decision::CallTool(ToolCall {
                    args: json::write(&Value::Object(args)),
                    ..call.clone()
                })
            }
            Parsed::Say { line } => Decision::SayAloud {
                call: id(),
                thread: self.beside.ok_or(NOT_BESIDE)?,
                line,
            },
            Parsed::Put { beside, tiles } => Decision::PutTiles(TilesSpec {
                call: id(),
                place: place(beside)?,
                tiles,
            }),
        })
    }

    fn call(&mut self, call: ToolCall) -> Vec<Decision> {
        let Some(left) = self.budget.tool_calls.checked_sub(1) else {
            return self.end(EndReason::Budget);
        };
        if self.phase == Phase::AwaitBrain {
            self.phase = Phase::AwaitTool;
            self.answering = true;
            self.transcript.0.push(Message::Aqua {
                body: std::mem::take(&mut self.saying).0,
                calls: Vec::new(),
            });
        }
        // The answer that is being given is the last there is.
        let answer = self.transcript.0.iter_mut().rev().find_map(|it| match it {
            Message::Aqua { calls, .. } => Some(calls),
            Message::Person { .. }
            | Message::Note { .. }
            | Message::Context { .. }
            | Message::Tool { .. } => None,
        });
        let Some(calls) = answer else {
            return Vec::new();
        };
        // Two calls of one name could not be told apart by their results.
        if calls.iter().any(|asked| asked.id == call.id) {
            return Vec::new();
        }
        self.budget.tool_calls = left;
        // The very same is done once, whatever stands for it.
        let first = calls.iter().find(|it| it.asks_the_same_as(&call));
        if let Some(of) = first.map(|it| it.id.clone()) {
            calls.push(call.clone());
            self.is_with(call.id, of);
            return Vec::new();
        }
        calls.push(call.clone());
        match self.decision(&call) {
            Ok(decision) => {
                self.pending.push(PendingCall {
                    call,
                    card: None,
                    settled: None,
                });
                vec![decision]
            }
            // What cannot be done is told with what the others came to.
            Err(why) => {
                self.comes_to(call.id, ToolOutcome::Refused(why));
                Vec::new()
            }
        }
    }

    /// Has the brain know what `call` came to, and with it each that is one step with
    /// it.
    fn comes_to(&mut self, call: CallId, outcome: ToolOutcome) {
        let all = std::mem::take(&mut self.seconds).into_iter();
        let (same, others): (Vec<_>, Vec<_>) = all.partition(|it| it.of == call);
        self.seconds = others;
        for call in std::iter::once(call).chain(same.into_iter().map(|it| it.call)) {
            self.transcript.0.push(Message::Tool {
                call,
                outcome: outcome.clone(),
            });
        }
    }

    /// `call` is one step with `of`, another of its answer: the first of that step is
    /// done, and this one comes to what that does, or did already.
    fn is_with(&mut self, call: CallId, of: CallId) {
        let first = self.seconds.iter().find(|it| it.call == of);
        let of = first.map_or(of, |it| it.of.clone());
        let came = self.transcript.last_calls().find(|(it, _)| it.id == of);
        if let Some(outcome) = came.and_then(|(_, came)| came.cloned()) {
            return self.comes_to(call, outcome);
        }
        for it in &mut self.seconds {
            if it.of == call {
                it.of = of.clone();
            }
        }
        self.seconds.push(Second { call, of });
    }

    fn answered(&mut self, end: BrainEnd) -> Vec<Decision> {
        let body = match end {
            BrainEnd::Said(body) => body,
            BrainEnd::Failed(why) => return self.end(EndReason::Failed(why)),
            // It asked for nothing: what it said meanwhile is all there is.
            BrainEnd::Asked if self.saying.0.trim().is_empty() => {
                return self.end(EndReason::Failed(SAID_NOTHING));
            }
            BrainEnd::Asked => std::mem::take(&mut self.saying).0,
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

    /// The brain is through asking for calls.
    fn asked_all(&mut self, end: BrainEnd) -> Vec<Decision> {
        self.answering = false;
        match end {
            BrainEnd::Failed(why) => self.end(EndReason::Failed(why)),
            BrainEnd::Said(_) | BrainEnd::Asked => self.goes_on(),
        }
    }

    fn result(&mut self, call: &CallId, outcome: ToolOutcome, read: &ScopeSet) -> Vec<Decision> {
        let Some(at) = self.pending.iter().position(|it| it.call.id == *call) else {
            return Vec::new();
        };
        self.pending.remove(at);
        if self.held.as_ref().is_some_and(|held| held.call == *call) {
            self.held = None;
        }
        self.read_scopes.absorb(read);
        self.comes_to(call.clone(), outcome);
        self.goes_on()
    }

    /// The call waits at `card`, if its person is there to be asked. If
    /// nobody is, the turn ends and the card waits for them. Whatever becomes
    /// of it, the turn has read what the card was raised from before anything
    /// else: it holds that whether they say yes, say no or never answer, and
    /// where nothing waits for a card any more.
    fn raised(&mut self, call: &CallId, card: CardId, read: &ScopeSet) -> Vec<Decision> {
        self.read_scopes.absorb(read);
        let Some(waiting) = self.pending.iter_mut().find(|it| it.call.id == *call) else {
            return Vec::new();
        };
        waiting.card = Some(card);
        if !self.watched {
            return self.end(EndReason::Waiting);
        }
        self.phase = Phase::AwaitCard;
        vec![Decision::Wait(WaitFor::Card(card))]
    }

    /// The call came to the card of `of`, whatever its words are: to whoever does it
    /// both are the same. It is no step of its own, also where that card was answered
    /// before this was heard.
    fn shares(&mut self, call: &CallId, of: CallId, read: &ScopeSet) -> Vec<Decision> {
        self.read_scopes.absorb(read);
        let Some(at) = self.pending.iter().position(|it| it.call.id == *call) else {
            return Vec::new();
        };
        self.pending.remove(at);
        self.is_with(call.clone(), of);
        self.goes_on()
    }

    /// A card was settled: what waited at it is tried again as it was, and
    /// checked again where it is done, or the brain is told that they said no,
    /// or nothing.
    fn hears(&mut self, call: &CallId, outcome: Settlement) -> Vec<Decision> {
        let is_held = self.held.as_ref().is_some_and(|held| held.call == *call);
        let waits = |it: &&mut PendingCall| it.call.id == *call && (it.card.is_some() || is_held);
        let Some(waiting) = self.pending.iter_mut().find(waits) else {
            return Vec::new();
        };
        if let Some(why) = outcome.refusal() {
            return self.result(call, ToolOutcome::Refused(why), &ScopeSet::new());
        }
        waiting.card = None;
        let asked = waiting.call.clone();
        let again = match self.held.take_if(|_| is_held) {
            Some(held) => Ok(*held.write),
            None => self.decision(&asked),
        };
        match again {
            Ok(decision) => {
                let mut decided = vec![decision];
                decided.extend(self.goes_on());
                decided
            }
            Err(why) => self.result(call, ToolOutcome::Refused(why), &ScopeSet::new()),
        }
    }

    /// A write where others read was refused for now: its person is asked.
    /// One such write waits at a time.
    fn holds(&mut self, call: &CallId, widening: Widening) -> Vec<Decision> {
        let Some(waiting) = self.pending.iter().find(|it| it.call.id == *call) else {
            return Vec::new();
        };
        // Nothing else is held: no other write is refused so.
        let Some(write) = self.decision(&waiting.call).ok().filter(Decision::is_aloud) else {
            return Vec::new();
        };
        match &self.held {
            // It is asked about already.
            Some(held) if held.call == *call => return Vec::new(),
            Some(_) => {
                return self.result(call, ToolOutcome::Refused(HELD_ALREADY), &ScopeSet::new());
            }
            None => {}
        }
        self.held = Some(HeldWrite {
            call: call.clone(),
            write: Box::new(write),
            widening: widening.clone(),
        });
        self.phase = Phase::AwaitCard;
        vec![Decision::RequestScopeCard(widening)]
    }

    /// Keeps how the card was settled that `call` of this turn, which ended
    /// there, waits at. What was heard of it first stands, and it says nothing
    /// of any other.
    fn keeps(&mut self, call: &CallId, outcome: Settlement) {
        let mut waited = self.pending.iter_mut();
        if let Some(it) = waited.find(|it| it.call.id == *call && it.card.is_some()) {
            it.settled.get_or_insert(outcome);
        }
    }

    /// A turn that ended at its cards goes on from what was said, now that one
    /// of them is settled. A call that its person said yes to is made again. One
    /// they said no to, or nothing, is told the brain as that. Each other waits
    /// at the card it has: nothing but what is said there is the answer to it.
    /// Whatever else was out then was not done.
    fn taken_up(&mut self) -> Vec<Decision> {
        let waited = std::mem::take(&mut self.pending);
        let left: Vec<ToolCall> = self
            .transcript
            .last_calls()
            .filter(|(call, came)| came.is_none() && !self.is_second(&call.id))
            .map(|(call, _)| call.clone())
            .collect();
        let mut again = Vec::new();
        for asked in left {
            let of_it = waited.iter().find(|it| it.call.id == asked.id);
            let made = match of_it.map(|it| it.settled) {
                Some(None) => {
                    self.pending.extend(of_it.cloned());
                    continue;
                }
                Some(Some(outcome)) => match outcome.refusal() {
                    Some(why) => Err(why),
                    None => self.decision(&asked),
                },
                None => Err(DROPPED),
            };
            match made {
                Ok(decision) => {
                    self.pending.push(PendingCall {
                        call: asked,
                        card: None,
                        settled: None,
                    });
                    again.push(decision);
                }
                Err(why) => self.comes_to(asked.id, ToolOutcome::Refused(why)),
            }
        }
        again.extend(self.goes_on());
        again
    }

    /// What waited at the cards that were settled is not done, each for its own
    /// reason, and nobody asks the brain what comes of that: the turn is over
    /// once nothing of it waits.
    fn leaves_undone(&mut self) -> Vec<Decision> {
        for it in std::mem::take(&mut self.pending) {
            let Some(outcome) = it.settled else {
                self.pending.push(it);
                continue;
            };
            let why = outcome.refusal().unwrap_or(DROPPED);
            self.comes_to(it.call.id, ToolOutcome::Refused(why));
        }
        self.end(match self.pending[..] {
            [] => EndReason::Answered,
            _ => EndReason::Waiting,
        })
    }

    /// The home opened again on this turn. What a step came to and the turn
    /// has not heard is told to it. A step nothing is known of is done again
    /// under its key where that does it once, and is told as uncertain where
    /// it does not: it is never repeated silently.
    fn recovered(&mut self, steps: Vec<StepRecord>) -> Vec<Decision> {
        let mut decided = Vec::new();
        for step in steps {
            if let Phase::Ended(_) = self.phase {
                break;
            }
            let call = step.decision.call().cloned();
            // What waits for its person is not out: it is done again by
            // their yes and by nothing else.
            let is_out = |state: &Self, call: &CallId| {
                let is_held = state.held.as_ref().is_some_and(|held| held.call == *call);
                let mut out = state.pending.iter();
                !is_held && out.any(|it| it.call.id == *call && it.card.is_none())
            };
            match (step.outcome, call) {
                (Some(outcome), Some(call)) => {
                    decided.extend(self.result(&call, outcome, &ScopeSet::new()));
                }
                (None, Some(call)) if !is_out(self, &call) => {}
                (None, Some(_)) if step.repeatable => decided.push(step.decision),
                (None, Some(call)) => {
                    decided.extend(self.result(&call, ToolOutcome::Uncertain, &ScopeSet::new()));
                }
                (None, None) => match step.decision {
                    Decision::CallBrain(_) if self.phase == Phase::AwaitBrain => {
                        decided.push(self.request());
                    }
                    Decision::RequestScopeCard(widening)
                        if self.held.as_ref().is_some_and(|it| it.widening == widening) =>
                    {
                        decided.push(Decision::RequestScopeCard(widening));
                    }
                    Decision::CallBrain(_)
                    | Decision::RequestScopeCard(_)
                    | Decision::CallTool(_)
                    | Decision::PostMessage(_)
                    | Decision::SayAloud { .. }
                    | Decision::PutTiles(_)
                    | Decision::Wait(_)
                    | Decision::EndTurn(_) => {}
                },
                (Some(_), None) => {}
            }
        }
        // Only the last asking of the brain is still owed.
        let asks = |it: &Decision| matches!(it, Decision::CallBrain(_));
        let last = decided.iter().rposition(asks);
        let mut at = 0;
        decided.retain(|it| {
            at += 1;
            !asks(it) || Some(at - 1) == last
        });
        decided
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
