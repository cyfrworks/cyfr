// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The brain of a turn: a model asked through a reagent, or a program in a
//! session of its own, and what either is told of itself and of what it may
//! do.

use aqua_core::{
    BrainEnd, BrainRequest, CallId, Delta, Message, Picture, Seen, Sight, ToolCall, ToolList,
    ToolOutcome, Transcript, TurnBudget, TurnEvent,
};
use opus::ops::RunStartArgs;
use opus::{
    BrainAsks, BrainBlock, BrainFailure, BrainNo, BrainOption, BrainProgram, BrainQuestion,
    BrainReply, BrainSaid, BrainStop, BrainTool, BrainToolKind, RunEnd,
};
use prima::json::{self, Document, Value};
use prima::model::{CHAT, ChatArgs, DESCRIBE, DescribeArgs, Tool, read_description};
use prima::{Catalog, Class, EntryRef, OpName, Plane, Reason, Refusal};

use crate::crew::Crewed;
use crate::ops::crew::{Brain, Model};

/// What one turn may spend.
pub(crate) const BUDGET: TurnBudget = TurnBudget {
    brain_calls: 16,
    tool_calls: 32,
};

/// The operation of `name`, if a turn may call it at all.
fn of_turns(catalog: &Catalog, name: &str) -> Option<&'static prima::OpDecl> {
    let decl = catalog.operation(&OpName::parse(name)?)?;
    decl.planes.contains(&Plane::Turn).then_some(decl)
}

/// What a turn is offered of `tools`: those that are operations a turn may
/// call, and what a turn does itself. One that is of a shared thread alone is
/// offered where the turn was asked `beside` one. It is an offer, and the Gate
/// decides every call.
pub(crate) fn offered(catalog: &Catalog, tools: &[String], beside: bool) -> ToolList {
    let mut names: Vec<String> = Vec::new();
    for name in tools {
        let told = of_turns(catalog, name).and_then(|decl| declared(decl, beside));
        if told.is_some() && !names.contains(name) {
            names.push(name.clone());
        }
    }
    names.extend(aqua_core::tools(beside).into_iter().map(|tool| tool.name));
    ToolList(names)
}

/// Each tool of `offered` as a brain is told it, under its own name.
pub(crate) fn told(catalog: &Catalog, offered: &ToolList, beside: bool) -> Vec<Tool> {
    let own = aqua_core::tools(beside);
    let tools = offered.0.iter().filter_map(|name| {
        let own = own.iter().find(|tool| tool.name == *name).cloned();
        own.or_else(|| declared(of_turns(catalog, name)?, beside))
    });
    tools.collect()
}

/// An operation as its catalog file has it: what it does, and what it takes
/// as a brain writes that, whose turn was asked `beside` a shared thread or
/// was not. None of one that says nothing of that, which no turn calls.
fn declared(decl: &prima::OpDecl, beside: bool) -> Option<Tool> {
    Some(Tool {
        name: decl.name.to_string(),
        description: decl.summary.to_owned(),
        parameters: aqua_core::form(decl.name.as_str(), decl.args_schema?, beside)?,
    })
}

/// The most bytes a run takes in, as its catalog entry says.
const MAX_INPUT_BYTES: usize = 262_144;
const TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("question_too_long"),
    "This is more than the model can be asked at once.",
);
const UNWRITABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("question_unwritable"),
    "Something went wrong.",
);

fn model_input(
    request: &BrainRequest,
    model: &Model,
    who: &Crewed,
    tools: &[Tool],
    seen: Seen<'_>,
) -> Result<String, Refusal> {
    let input = ChatArgs {
        request: aqua_core::asked(request, &model.model, &who.text, tools, seen),
    };
    serde_json::to_string(&input).map_err(|_| UNWRITABLE)
}

/// What a turn takes along besides what it answers has half of what its brain
/// is told at most, so that the other half is for what was asked with it.
const MOST_TAKEN_ALONG: usize = MAX_INPUT_BYTES / 2;
/// The home's own words around that, and around each message.
const AROUND: usize = 4_096;

/// The newest of `lines`, which come the newest first, that fit whole in what
/// is left of `room`, the oldest first, and whether any was left out. A line
/// counts as a model's input has it, as JSON in JSON.
pub(crate) fn newest<T>(lines: Vec<(String, T)>, room: &mut usize) -> (Vec<(String, T)>, bool) {
    let all = lines.len();
    let mut kept = Vec::new();
    for line in lines {
        let Some(left) = room.checked_sub(as_written(&line.0)) else {
            break;
        };
        *room = left;
        kept.push(line);
    }
    kept.reverse();
    let left_out = kept.len() < all;
    (kept, left_out)
}

/// How many bytes `line` and the break before it are in a model's input.
fn as_written(line: &str) -> usize {
    json::write(&Value::from(line)).len()
}

/// What the brain of a turn can be told at once.
pub(crate) enum Takes<'a> {
    Model {
        model: &'a Model,
        who: &'a Crewed,
        tools: &'a [Tool],
    },
    /// What it is asked itself is told a program besides.
    Program,
}

impl<'a> Takes<'a> {
    pub(crate) fn of(who: &'a Crewed, tools: &'a [Tool]) -> Self {
        match &who.brain {
            Brain::Model(model) => Self::Model { model, who, tools },
            Brain::Program(_) => Self::Program,
        }
    }

    /// How much there is room for besides `first`, the one message a turn
    /// answers whatever else it does.
    pub(crate) fn room(&self, first: &Message) -> Result<usize, Refusal> {
        let taken = match self {
            Self::Model { .. } => self.asks(std::slice::from_ref(first), &[])?,
            Self::Program => 0,
        };
        let left = self.most().saturating_sub(taken + AROUND);
        Ok(left.min(MOST_TAKEN_ALONG))
    }

    /// How many of `messages`, the oldest first, it can be told whole with
    /// `context` and nothing that was said before. One that is too long by
    /// itself still gets its own turn and refusal.
    pub(crate) fn count(
        &self,
        messages: &[Message],
        context: &[Message],
    ) -> Result<usize, Refusal> {
        let (mut first, mut last) = (1, messages.len());
        while first < last {
            let count = (first + last).div_ceil(2);
            if self.asks(&messages[..count], context)? <= self.most() {
                first = count;
            } else {
                last = count - 1;
            }
        }
        Ok(first)
    }

    fn most(&self) -> usize {
        match self {
            Self::Model { .. } => MAX_INPUT_BYTES,
            Self::Program => MAX_TOLD_BYTES,
        }
    }

    /// How many bytes it is told where `messages` are asked, the last of them
    /// beside `context`.
    fn asks(&self, messages: &[Message], context: &[Message]) -> Result<usize, Refusal> {
        let mut transcript = messages.to_vec();
        let question = transcript.len().saturating_sub(1);
        transcript.splice(question..question, context.iter().cloned());
        let transcript = Transcript(transcript);
        match self {
            Self::Model { model, who, tools } => {
                let request = BrainRequest {
                    transcript,
                    tools: ToolList(tools.iter().map(|tool| tool.name.clone()).collect()),
                    history: 0,
                };
                Ok(model_input(&request, model, who, tools, Err(Sight::Older))?.len())
            }
            Self::Program => {
                let before = 0..transcript.0.len().saturating_sub(1);
                let told = before.map(|at| read(&transcript, at, Sight::Older).len());
                Ok(told.sum::<usize>() + LEFT_OUT.len())
            }
        }
    }
}

/// The run that answers `request`, and whether its input omits a person's
/// message. Drops completed history first, then retries without the picture
/// if the current exchange still does not fit.
pub(crate) fn run(
    request: &BrainRequest,
    model: &Model,
    who: &Crewed,
    tools: &[Tool],
    seen: Seen<'_>,
) -> Result<(RunStartArgs, bool), Refusal> {
    let fits = |seen: Seen<'_>| -> Result<Option<(String, usize)>, Refusal> {
        let mut kept = request.clone();
        let mut dropped = 0;
        loop {
            let input = model_input(&kept, model, who, tools, seen)?;
            if input.len() <= MAX_INPUT_BYTES {
                return Ok(Some((input, dropped)));
            }
            let Some(cut) = kept.transcript.history_cut(kept.history) else {
                return Ok(None);
            };
            kept.transcript.0.drain(..cut);
            kept.history -= cut;
            dropped += cut;
        }
    };
    let chosen = match fits(seen)? {
        None if seen.is_ok() => fits(Err(Sight::NoRoom))?,
        input => input,
    };
    let (input, dropped) = chosen.ok_or(TOO_LONG)?;
    let omitted_person = request.transcript.0[..dropped]
        .iter()
        .any(|message| matches!(message, Message::Person { .. }));
    Ok((starts(model, CHAT, &input)?, omitted_person))
}

/// A run of `function` of the reagent `model` is asked through.
fn starts(model: &Model, function: &str, input: &str) -> Result<RunStartArgs, Refusal> {
    Ok(RunStartArgs {
        entry: EntryRef::parse(&model.reagent).map_err(|_| UNWRITABLE)?,
        function: function.to_owned(),
        input: Document::parse(input).map_err(|_| UNWRITABLE)?,
    })
}

/// The run that says what the reagent of `model` takes. It is asked of no
/// model: what a reagent says of one is its limits, and may use its key.
pub(crate) fn describes(model: &Model) -> Result<RunStartArgs, Refusal> {
    let of_none = DescribeArgs { model: None };
    let input = serde_json::to_string(&of_none).map_err(|_| UNWRITABLE)?;
    starts(model, DESCRIBE, &input)
}

/// The key the step of the key `idem` has that run made under.
pub(crate) fn describing(idem: &str) -> String {
    format!("{idem}:describe")
}

/// The kinds of file a model takes, as its reagent said by `end`. None where
/// it said nothing of that.
pub(crate) fn takes(end: RunEnd) -> Option<Vec<String>> {
    let answer = json::write(&end.returned().ok()?);
    let said = read_description(&answer).ok()?.ok()?;
    Some(said.media_types)
}

/// Each tool as a program is offered it.
pub(crate) fn for_program(tools: &[Tool]) -> Result<Vec<BrainTool>, Refusal> {
    let offered = tools.iter().map(|tool| {
        let schema = json::read(tool.parameters.as_bytes()).map_err(|_| UNWRITABLE)?;
        let parameters = schema.as_object().ok_or(UNWRITABLE)?.clone();
        Ok(BrainTool {
            name: aqua_core::to_model(&tool.name),
            description: tool.description.clone(),
            parameters,
        })
    });
    offered.collect()
}

/// The most bytes a program is told at once of what was said before, and of
/// what its calls came to: what is longest ago is left out, which is said, and
/// so is the end of what is too long.
const MAX_TOLD_BYTES: usize = 262_144;
const LEFT_OUT: &str = "The home said:\nWhat was said before this is left out here, as it is more \
    than you can be told at once. If your person asks about that, say that you were not given it.";

/// What a program is told next, and all that was said before it.
pub(crate) struct Telling<'a> {
    pub(crate) next: Next<'a>,
    /// All that was said, the oldest first, and how much of it was before
    /// that.
    said: &'a Transcript,
    before: usize,
    /// Which of those a program that goes on with its session was not told.
    unheard: Vec<usize>,
    /// The picture that was looked at last, and the place of what the call
    /// that did came to.
    newest: Option<(usize, Look<'a>)>,
}

pub(crate) enum Next<'a> {
    /// The question the turn answers, what its person points at with it, and
    /// when it was sent.
    Question(Vec<String>),
    /// What the calls it made in this turn came to since it last spoke.
    Results(Vec<Came<'a>>),
}

/// What a call came to, as a program is told it.
pub(crate) struct Came<'a> {
    pub(crate) call: &'a str,
    /// The tool it called, under the name the program knows it by.
    tool: String,
    outcome: &'a ToolOutcome,
    /// Whether it looked at the newest picture there is.
    is_newest: bool,
}

impl Came<'_> {
    /// What the program is told of it, and whether it failed, where it sees
    /// the newest picture as `sight` says.
    pub(crate) fn told(&self, sight: Sight) -> (String, bool) {
        let sight = if self.is_newest { sight } else { Sight::Older };
        self.outcome.told(sight)
    }
}

/// A picture, and the call that looked at it.
#[derive(Clone)]
pub(crate) struct Look<'a> {
    pub(crate) picture: &'a Picture,
    call: &'a CallId,
    tool: String,
}

impl Look<'_> {
    /// What a program is shown of it: the home's words, and the picture.
    pub(crate) fn blocks(&self, bytes: Vec<u8>) -> [BrainBlock; 2] {
        let words = self.picture.shown(self.call, &self.tool);
        let media_type = self.picture.media_type.clone();
        [
            BrainBlock::Text(words),
            BrainBlock::File { media_type, bytes },
        ]
    }
}

/// What the post is kept as by which a program is shown a picture beside
/// what the step of the key `idem` answers it.
pub(crate) fn showing(idem: &str) -> String {
    format!("{idem}:picture")
}

/// What of `request` a program is to be told. `unheard` says which of what
/// the turn began with is the first its session was not told, counted from
/// the oldest: none once this turn has told it that. `missed` are those from
/// before that it was not told either.
pub(crate) fn telling<'a>(
    request: &'a BrainRequest,
    unheard: Option<usize>,
    missed: &[usize],
) -> Telling<'a> {
    let said = &request.transcript.0;
    let newest = request.transcript.newest_picture();
    let newest = newest.map(|(at, call, picture)| {
        let tool = request.transcript.tool_at(at);
        (
            at,
            Look {
                picture,
                call,
                tool,
            },
        )
    });
    // Only this turn's own calls are told as calls: what was said in the
    // turns before it is words.
    let called = said
        .iter()
        .rposition(|message| matches!(message, Message::Aqua { calls, .. } if !calls.is_empty()));
    let unheard = |before: usize| -> Vec<usize> {
        let first = unheard.map_or(before, |at| at.min(before));
        let missed = missed.iter().copied().filter(|at| *at < first);
        missed.chain(first..before).collect()
    };
    let Some(at) = called else {
        let asks = said.iter().rposition(Message::starts_exchange);
        let (before, question) = match asks {
            Some(at) => (at, said[at].said()),
            None => (said.len(), vec![String::new()]),
        };
        return Telling {
            next: Next::Question(question),
            unheard: unheard(before),
            said: &request.transcript,
            before,
            newest,
        };
    };
    let results = (at + 1..).zip(&said[at + 1..]);
    let results = results.filter_map(|(at, message)| match message {
        Message::Tool { call, outcome } => Some(Came {
            call: &call.0,
            tool: request.transcript.tool_at(at),
            outcome,
            is_newest: newest.as_ref().is_some_and(|(newest, _)| *newest == at),
        }),
        Message::Person { .. }
        | Message::Note { .. }
        | Message::Context { .. }
        | Message::Aqua { .. } => None,
    });
    Telling {
        next: Next::Results(results.collect()),
        unheard: unheard(at + 1),
        said: &request.transcript,
        before: at + 1,
        newest,
    }
}

/// Which of what was said before a post of a turn told its program, and which it
/// left out, counted from the oldest.
#[derive(Clone, Default, Debug, PartialEq, Eq)]
pub(crate) struct Given {
    pub(crate) told: Vec<usize>,
    pub(crate) left_out: Vec<usize>,
}

/// How much of what was said before a program is told with what is next.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Past {
    /// All of it: its session is new.
    Whole,
    /// All from the first it was not told: it goes on with its session. What
    /// its own turns said after that is among it, in its place.
    Unheard,
    /// Nothing: it heard it all.
    Heard,
}

impl<'a> Telling<'a> {
    /// What of all that was said before `past` tells it, the oldest first.
    fn places(&self, past: Past) -> Vec<usize> {
        match past {
            Past::Whole => (0..self.before).collect(),
            Past::Unheard => self.unheard.clone(),
            Past::Heard => Vec::new(),
        }
    }

    /// The picture it is to be shown with this: the newest, where what the
    /// call that looked at it came to is told now. One it was told of before
    /// it was shown then.
    pub(crate) fn looks(&self, past: Past) -> Option<&Look<'a>> {
        let (at, look) = self.newest.as_ref()?;
        (*at >= self.before || self.places(past).contains(at)).then_some(look)
    }

    /// What goes before what it is told next, of what `past` tells it, for a
    /// program that did not hear it. `beside` is how many bytes it is shown
    /// besides, which count as if they were told, and `sight` how it sees the
    /// newest picture. What is longest ago is left out where that is too much,
    /// and it is told so.
    ///
    /// Which places that were, and which were left out, stands beside it.
    pub(crate) fn context(
        &self,
        past: Past,
        beside: usize,
        sight: Sight,
    ) -> (Vec<BrainBlock>, Given) {
        let mut places = self.places(past);
        let unheard = places.iter().map(|&at| {
            let newest = self.newest.as_ref().filter(|(newest, _)| *newest == at);
            read(self.said, at, newest.map_or(Sight::Older, |_| sight))
        });
        let unheard: Vec<_> = unheard.collect();
        let all = unheard.len();
        let mut bytes = beside + LEFT_OUT.len();
        let mut told: Vec<_> = unheard
            .into_iter()
            .rev()
            .take_while(|it| {
                bytes += it.len();
                bytes <= MAX_TOLD_BYTES
            })
            .map(BrainBlock::Text)
            .collect();
        let left_out = all - told.len();
        if left_out > 0 {
            told.push(BrainBlock::Text(LEFT_OUT.to_owned()));
        }
        told.reverse();
        let told_of = places.split_off(left_out);
        let given = Given {
            told: told_of,
            left_out: places,
        };
        (told, given)
    }
}

/// What a program's calls came to, in words: for one that is not the
/// process that made them, which takes no answer to a call it does not wait
/// for.
pub(crate) fn in_words(results: &[Came<'_>], sight: Sight) -> String {
    let most = MAX_TOLD_BYTES / results.len().max(1);
    let mut said = String::from("What the calls you made came to:");
    for came in results {
        let (content, failed) = came.told(sight);
        let how = if failed { "was not done" } else { "came to" };
        let end = content.floor_char_boundary(most);
        said.push_str(&format!(
            "\n\n{} ({}) {how}:\n{}",
            came.tool,
            came.call,
            &content[..end]
        ));
    }
    said
}

/// The message at `at` as a program reads it that was not there when it was
/// said. Each says by itself what it is, since what stands before it may be
/// left out. `sight` is of the picture a call looked at.
fn read(said: &Transcript, at: usize, sight: Sight) -> String {
    match &said.0[at] {
        it @ Message::Person { .. } => format!("Your person said:\n{}", it.said().join("\n\n")),
        it @ (Message::Note { .. } | Message::Context { .. }) => {
            format!("The home said:\n{}", it.said().join("\n\n"))
        }
        Message::Aqua { body, calls } => {
            let mut said = format!("You said:\n{body}");
            for call in calls {
                let tool = aqua_core::to_model(&call.operation);
                said.push_str(&format!(
                    "\nYou called {tool} ({}): {}",
                    call.id.0, call.args
                ));
            }
            said
        }
        Message::Tool { call, outcome } => {
            let (content, failed) = outcome.told(sight);
            let how = if failed { "was not done" } else { "came to" };
            let tool = said.tool_at(at);
            format!("Your call {tool} ({}) {how}:\n{content}", call.0)
        }
    }
}

/// The program cannot go on with what it was given.
const BRAIN_FAILED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("program_brain_failed"),
    "The program could not answer.",
);
const BRAIN_OVER: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("program_brain_ended"),
    "The program ended before it answered.",
);
const SAID_TOO_MUCH: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("program_said_too_much"),
    "The program said more than one answer holds.",
);
const SAID_NOTHING: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("program_said_nothing"),
    "The program gave no answer.",
);
/// The program may have what it was asked, and nobody heard. Its post stays
/// named, for the program to answer still.
const PERHAPS_TOLD: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("program_uncertain"),
    "It is not known whether the program was asked this.",
);
pub(crate) const SIGNED_OUT: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("program_signed_out"),
    "Sign the program in first.",
);
const NOT_READY: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("program_not_ready"),
    "Install or update the program first.",
);

/// A turn can use a one-time rejection or decline a prompt that permits it.
pub(crate) fn rejection(question: &BrainQuestion) -> Option<BrainReply> {
    if let BrainAsks::Leave { options, .. } = &question.asks
        && let Some(reject) = options
            .iter()
            .find(|option| option.is == BrainOption::RejectOnce)
    {
        return Some(BrainReply::Chosen(reject.id.clone()));
    }
    question.declines.then_some(BrainReply::Declined)
}

pub(crate) const UNANSWERABLE_PROMPT: &str =
    "CYFR turned down a program prompt it cannot answer in a turn.";

/// What the turn says it turned down, from the wire's kind alone.
pub(crate) fn prompt_notice(question: &BrainQuestion) -> &'static str {
    let BrainAsks::Leave { about, .. } = &question.asks else {
        return UNANSWERABLE_PROMPT;
    };
    match about.as_ref().map(|(_, kind, _)| kind) {
        Some(BrainToolKind::Read) => "CYFR turned down the program’s request to read a file.",
        Some(BrainToolKind::Edit) => "CYFR turned down the program’s request to edit a file.",
        Some(BrainToolKind::Run) => "CYFR turned down the program’s request to run a command.",
        Some(BrainToolKind::Search) => "CYFR turned down the program’s request to search.",
        Some(BrainToolKind::Fetch) => {
            "CYFR turned down the program’s request to read from the web."
        }
        Some(BrainToolKind::Other) | None => {
            "CYFR turned down the program’s request to use a tool."
        }
    }
}

/// Nobody knows whether the program was told what the turn asks, and it is
/// not told again by itself.
pub(crate) const NOT_KNOWN_TOLD: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("program_post_uncertain"),
    "It is not known whether the program was asked this. Ask again if you like.",
);

/// Why a program that did not take what the turn asks gave no answer to it.
pub(crate) fn not_taken(how: &BrainNo) -> Refusal {
    match how {
        BrainNo::NotDone {
            program: Some(BrainProgram::Missing | BrainProgram::Blocked | BrainProgram::Outdated(_)),
            ..
        } => NOT_READY,
        BrainNo::NotDone {
            signed_out: true, ..
        } => SIGNED_OUT,
        BrainNo::Uncertain => PERHAPS_TOLD,
        BrainNo::NotDone { .. } | BrainNo::Unsupported | BrainNo::Skipped => BRAIN_FAILED,
    }
}

/// How a failure of a program reads to the turn's person.
pub(crate) fn failed(kind: BrainFailure) -> Refusal {
    let (class, reason, message) = match kind {
        BrainFailure::Authentication => return SIGNED_OUT,
        BrainFailure::RateLimited | BrainFailure::UsageLimited => (
            Class::RateLimited,
            "program_rate_limited",
            "The program's provider asks to wait.",
        ),
        BrainFailure::UnknownModel => (
            Class::SetupRequired,
            "program_model_unknown",
            "The program does not have this model.",
        ),
        BrainFailure::InvalidRequest => (
            Class::InvalidArgument,
            "program_refused_request",
            "The program did not take the request.",
        ),
        BrainFailure::Overloaded | BrainFailure::TimedOut | BrainFailure::ProviderError => {
            return BRAIN_FAILED;
        }
    };
    Refusal::new(class, Reason::new(reason), message)
}

/// The most bytes of what a program says before it calls something or rests:
/// as much as a model's answer may have, which is one run's output.
const MAX_SAID_BYTES: usize = 1024 * 1024;

/// What a program has said so far of the answer it is giving to one turn.
///
/// A program that goes on with its session may answer first what an earlier
/// turn asked it, which that turn's person stopped. Whatever it says of
/// that is no answer of this turn's: a program names the posts it answered
/// as it rests, and only an answer to one this turn posted and waits for is
/// taken for one.
///
/// Nor has a program answered while it is still to answer the picture it was
/// shown beside what its call came to. One that takes nothing in the middle
/// of a turn of its own ends that first, and what it said by then is how its
/// answer begins.
pub(crate) struct Hearing {
    said: String,
    /// The posts of this turn's that its program is to answer.
    posts: Vec<String>,
    /// The one of those it is shown a picture by.
    shown: Option<String>,
}

impl Hearing {
    pub(crate) fn of(posts: Vec<String>, shown: Option<String>) -> Self {
        Self {
            said: String::new(),
            posts,
            shown,
        }
    }

    /// A cancelled native turn that could be the one we are listening to.
    pub(crate) fn cancelled_here(&self, answered: &[String]) -> bool {
        answered.is_empty() || answered.iter().any(|post| self.posts.contains(post))
    }

    /// Takes the next thing a program said, and answers what happened to
    /// the turn if that ends its asking: a call, an answer or a failure.
    /// None is something the turn goes on listening after.
    pub(crate) fn hears(&mut self, said: BrainSaid) -> Option<Vec<TurnEvent>> {
        let done = |end| Some(vec![TurnEvent::BrainDone(end)]);
        let own = |post: &String| self.posts.contains(post);
        match said {
            BrainSaid::Said { text, .. } => {
                let apart = if self.said.is_empty() { "" } else { "\n\n" };
                if self.said.len() + apart.len() + text.len() > MAX_SAID_BYTES {
                    return done(BrainEnd::Failed(SAID_TOO_MUCH));
                }
                self.said.push_str(apart);
                self.said.push_str(&text);
                None
            }
            BrainSaid::Calls(call) => {
                let asked = ToolCall {
                    id: CallId(call.call),
                    operation: aqua_core::from_model(&call.tool),
                    args: json::write(&Value::Object(call.arguments)),
                    provider: None,
                };
                Some(vec![
                    TurnEvent::BrainDelta(Delta(std::mem::take(&mut self.said))),
                    TurnEvent::BrainToolCall(asked),
                    TurnEvent::BrainDone(BrainEnd::Asked),
                ])
            }
            // It answered what another turn asked, and this one is still
            // to be answered.
            BrainSaid::Rests { answered, stop, .. }
                if !answered.iter().any(own)
                    && (stop == BrainStop::EndTurn || !answered.is_empty()) =>
            {
                self.said.clear();
                None
            }
            BrainSaid::Rests {
                answered,
                stop: BrainStop::EndTurn,
                ..
            } if self
                .shown
                .as_ref()
                .is_some_and(|post| !answered.contains(post)) =>
            {
                None
            }
            BrainSaid::NotTaken { post, .. } if !own(&post) => None,
            BrainSaid::Rests {
                stop: BrainStop::EndTurn,
                ..
            } => {
                let said = std::mem::take(&mut self.said);
                if said.trim().is_empty() {
                    done(BrainEnd::Failed(SAID_NOTHING))
                } else {
                    done(BrainEnd::Said(said))
                }
            }
            BrainSaid::NotTaken { why, .. } => done(BrainEnd::Failed(not_taken(&why.how))),
            BrainSaid::Rests { .. } => done(BrainEnd::Failed(BRAIN_FAILED)),
            BrainSaid::Failed { kind, .. } => done(BrainEnd::Failed(failed(kind))),
            BrainSaid::Over(_) => done(BrainEnd::Failed(BRAIN_OVER)),
            // What it writes is whole in what it says, and the rest is its
            // own: what it runs, what it used, and what it began by itself.
            BrainSaid::Writes { .. }
            | BrainSaid::Runs(_)
            | BrainSaid::Asks(_)
            | BrainSaid::Unasked(_)
            | BrainSaid::Used(_)
            | BrainSaid::Background(_)
            | BrainSaid::Woke
            | BrainSaid::Written => None,
        }
    }
}

/// That the program ended, as what happened to the turn that asked it.
pub(crate) fn over() -> Vec<TurnEvent> {
    vec![TurnEvent::BrainDone(BrainEnd::Failed(BRAIN_OVER))]
}

#[cfg(test)]
mod tests {
    use aqua_core::Transcript;
    use prima::MessageId;
    use prima::op::Bounded as _;

    use super::*;
    use crate::crew::Crew;

    fn catalog() -> Catalog {
        opus::ops::declare(crate::ops::declare(Catalog::default()))
    }

    fn person(body: &str) -> Message {
        Message::Person {
            id: MessageId::mint(1, [1; 10]),
            body: body.to_owned(),
            points: None,
            sent: None,
        }
    }

    fn request(bodies: &[String], tools: ToolList) -> BrainRequest {
        BrainRequest {
            transcript: Transcript(bodies.iter().map(|body| person(body)).collect()),
            tools,
            history: bodies.len().saturating_sub(1),
        }
    }

    fn aqua() -> (Crewed, Model) {
        let who = Crew::unwritten();
        let Brain::Model(model) = who.brain.clone() else {
            panic!("a model")
        };
        (who, model)
    }

    #[test]
    fn a_turn_is_offered_what_a_turn_may_call_and_what_it_does_itself() {
        let (who, _) = aqua();
        let asked = [
            "run.start",
            "message.send",
            "nothing.here",
            "note.add",
            "run.start",
        ];
        let offered = offered(&catalog(), &asked.map(str::to_owned), true);
        let expected = ["run.start", "note.add", "put_tiles", "say_aloud"];
        assert_eq!(offered.0, expected);
        let alone = super::offered(&catalog(), &who.tools, false);
        let beside = super::offered(&catalog(), &who.tools, true);
        for shared in ["say_aloud", "file.offer", "file.withdraw"] {
            let is_offered = |tools: &ToolList| tools.0.iter().any(|it| it == shared);
            assert!(is_offered(&beside) && !is_offered(&alone), "{shared}");
        }
        for tool in told(&catalog(), &offered, true) {
            assert!(Document::parse(&tool.parameters).is_ok(), "{}", tool.name);
            assert!(!tool.description.is_empty(), "{}", tool.name);
        }
    }

    /// Whatever it thinks with is told what the catalog says of each: a model
    /// in the run that asks it, and a program as its session begins.
    #[test]
    fn what_a_tool_takes_is_told_as_the_catalog_has_it() {
        let ((who, _), catalog) = (aqua(), catalog());
        let offered = offered(&catalog, &who.tools, false);
        let tools = told(&catalog, &offered, false);
        assert_eq!(tools.len(), offered.0.len());
        let programs = for_program(&tools).unwrap();
        let mut of_the_catalog = 0;
        for (tool, program) in tools.iter().zip(&programs) {
            let parameters = json::read(tool.parameters.as_bytes()).unwrap();
            assert_eq!(parameters.as_object(), Some(&program.parameters));
            assert_eq!(tool.description, program.description);
            if let Some(decl) = of_turns(&catalog, &tool.name) {
                of_the_catalog += 1;
                assert_eq!(Some(&*tool.parameters), decl.args_schema);
                assert_eq!(tool.description, decl.summary);
            }
        }
        // Each that this crate and those below it declare.
        assert!(of_the_catalog > 5, "{of_the_catalog}");
        let run = tools.iter().find(|tool| tool.name == "run.start").unwrap();
        let takes: serde_json::Value = serde_json::from_str(&run.parameters).unwrap();
        assert_eq!(
            takes["required"],
            serde_json::json!(["entry", "function", "input"])
        );
        assert_eq!(takes["properties"]["input"]["type"], "object");
    }

    #[test]
    fn a_brain_is_asked_as_a_run_and_told_the_tools_it_is_offered() {
        let ((who, model), catalog) = (aqua(), catalog());
        let offered = offered(&catalog, &who.tools, false);
        let tools = told(&catalog, &offered, false);
        let nothing = Err(Sight::Older);
        let (run, omitted_person) = run(
            &request(&["Hi".to_owned()], offered),
            &model,
            &who,
            &tools,
            nothing,
        )
        .unwrap();
        assert!(!omitted_person);
        assert!(run.check().is_ok());
        let asked = run.input.value().get("request").unwrap();
        let tool = &asked.get("tools").unwrap().as_list().unwrap()[0];
        assert_eq!(tool.get("name").unwrap().as_text(), Some("run-start"));
        let schema = tool.get("parameters").unwrap().as_text().unwrap();
        assert!(Document::parse(schema).is_ok());
    }

    #[test]
    fn what_was_said_longest_ago_is_left_out_of_a_question_too_long() {
        let ((who, model), long) = (aqua(), |of: &str| of.repeat(100_000));
        let asked = request(&[long("a"), long("b"), long("c")], ToolList::default());
        let (run_of, omitted_person) = run(&asked, &model, &who, &[], Err(Sight::Older)).unwrap();
        assert!(omitted_person);
        assert!(run_of.check().is_ok());
        let asked = run_of.input.value().get("request").unwrap();
        let told = asked.get("messages").unwrap().as_list().unwrap();
        assert_eq!(told.len(), 2);
        let asked = request(&["a".repeat(300_000)], ToolList::default());
        let refused = run(&asked, &model, &who, &[], Err(Sight::Older));
        assert_eq!(refused.unwrap_err(), TOO_LONG);
    }

    #[test]
    fn model_requests_leave_out_the_oldest_home_exchange_when_full() {
        let (who, model) = aqua();
        let mut history = Vec::new();
        for exchange in 1..=5 {
            history.push(Message::Note {
                body: format!("Scheduled trigger {exchange}\n{}", "n".repeat(29_000)),
                sent: None,
            });
            history.push(Message::Aqua {
                body: format!("Scheduled reply {exchange}\n{}", "a".repeat(29_000)),
                calls: Vec::new(),
            });
        }
        history.push(Message::Note {
            body: "Current webhook trigger".to_owned(),
            sent: None,
        });
        let asked = looks(BrainRequest {
            history: history.len() - 1,
            transcript: Transcript(history),
            tools: ToolList::default(),
        });
        let (run, omitted_person) = run(&asked, &model, &who, &[], Err(Sight::Older)).unwrap();
        assert!(!omitted_person);
        assert!(run.check().is_ok());
        let input = json::write(run.input.value());
        assert!(!input.contains("Scheduled trigger 1"));
        assert!(!input.contains("Scheduled reply 1"));
        for text in [
            "Scheduled trigger 2",
            "Scheduled reply 2",
            "Current webhook trigger",
            r#""name":"file-look""#,
            r#""tool-call-id":"c1""#,
        ] {
            assert!(input.contains(text), "model request is missing {text}");
        }
    }

    #[test]
    fn model_requests_fit_after_a_window_of_replies_without_their_trigger() {
        let (who, model) = aqua();
        let mut asked = request(&["New question".to_owned()], ToolList::default());
        let replies = (0..39).map(|_| Message::Aqua {
            body: "a".repeat(30_000),
            calls: Vec::new(),
        });
        asked.transcript.0.splice(..0, replies);
        asked.history = 39;
        let (run, omitted_person) = run(&asked, &model, &who, &[], Err(Sight::Older)).unwrap();
        assert!(!omitted_person);
        let input = json::write(run.input.value());
        assert!(input.contains("New question"));
        assert!(!input.contains(&"a".repeat(30_000)));
    }

    /// `asked`, whose turn then looked at a picture.
    fn looks(mut asked: BrainRequest) -> BrainRequest {
        let call = CallId("c1".to_owned());
        asked.transcript.0.push(Message::Aqua {
            body: String::new(),
            calls: vec![ToolCall {
                id: call.clone(),
                operation: "file.look".to_owned(),
                args: r#"{"path":"data/a.png"}"#.to_owned(),
                provider: None,
            }],
        });
        asked.transcript.0.push(Message::Tool {
            call,
            outcome: ToolOutcome::Looked {
                answer: Document::parse(r#"{"picture":{}}"#).unwrap(),
                picture: Picture {
                    path: "data/a.png".to_owned(),
                    revision: prima::Revision(1),
                    hash: prima::digest::Digest::of(b"a"),
                    media_type: "image/png".to_owned(),
                },
            },
        });
        asked
    }

    /// A picture counts like everything else. What was said longest ago goes
    /// first. Only where the rest has no room beside it is the picture left
    /// out, which its result says, and then what was said is told again as
    /// far as it fits.
    #[test]
    fn a_picture_stays_while_anything_older_can_go_and_is_left_out_after_that() {
        let ((who, model), largest) = (aqua(), vec![0; 131_072]);
        let says = |of: &str, long: usize| of.repeat(long);
        let told = |said: &[String]| {
            let asked = looks(request(said, ToolList::default()));
            let (run, omitted_person) = run(&asked, &model, &who, &[], Ok(&largest)).unwrap();
            assert!(run.check().is_ok());
            let text = json::write(run.input.value());
            assert!(text.len() <= MAX_INPUT_BYTES, "{}", text.len());
            let is_told = said.iter().map(|it| text.contains(it.as_str()));
            let is_told: Vec<_> = is_told.collect();
            assert_eq!(omitted_person, is_told.contains(&false));
            let is_shown = text.contains(r#""image":{"#);
            assert_eq!(text.contains("there is no room for it"), !is_shown);
            assert_eq!(text.contains("shown the picture itself"), is_shown);
            (is_told, is_shown)
        };
        // It leaves some 85 KiB for the rest.
        let fits = [says("a", 40_000), says("b", 40_000)];
        assert_eq!(told(&fits), (vec![true, true], true));
        let older_goes = [says("a", 60_000), says("b", 60_000)];
        assert_eq!(told(&older_goes), (vec![false, true], true));
        let it_goes = [says("a", 100_000), says("b", 100_000)];
        assert_eq!(told(&it_goes), (vec![true, true], false));
        // What does not fit without it either is refused as it ever was.
        let asked = looks(request(&["a".repeat(300_000)], ToolList::default()));
        let refused = run(&asked, &model, &who, &[], Ok(&largest));
        assert_eq!(refused.unwrap_err(), TOO_LONG);
    }

    /// One whose session is new is shown the newest picture whenever it was
    /// looked at. One that goes on was shown it as it was told of it, and one
    /// that is told of it now is shown it now.
    #[test]
    fn a_program_is_shown_a_picture_as_it_is_told_of_it_and_not_again() {
        let mut asked = looks(request(&["Hi".to_owned()], ToolList::default()));
        let shows = |asked: &BrainRequest, past| telling(asked, None, &[]).looks(past).is_some();
        for past in [Past::Whole, Past::Unheard, Past::Heard] {
            assert!(shows(&asked, past));
        }
        let call = |id: &str| ToolCall {
            id: CallId(id.to_owned()),
            operation: "note.list".to_owned(),
            args: "{}".to_owned(),
            provider: None,
        };
        asked.transcript.0.push(Message::Aqua {
            body: String::new(),
            calls: vec![call("c2")],
        });
        asked.transcript.0.push(Message::Tool {
            call: CallId("c2".to_owned()),
            outcome: ToolOutcome::of(Value::from("nothing")),
        });
        assert!(shows(&asked, Past::Whole));
        assert!(!shows(&asked, Past::Unheard) && !shows(&asked, Past::Heard));
        let told = telling(&asked, None, &[]);
        let look = told.looks(Past::Whole).unwrap();
        let [
            BrainBlock::Text(words),
            BrainBlock::File { media_type, bytes },
        ] = look.blocks(b"a".to_vec())
        else {
            panic!("words, and the picture")
        };
        assert!(words.contains("your call c1 (file-look)"), "{words}");
        assert_eq!((media_type.as_str(), &bytes[..]), ("image/png", &b"a"[..]));
        // What it is told before says how it sees it.
        let before = told.context(Past::Whole, 0, Sight::Beside);
        let Some(BrainBlock::Text(came)) = before.0.get(2) else {
            panic!("what the call came to")
        };
        assert!(came.contains("shown the picture itself"), "{came}");
    }

    /// A program may give a call the id of one in an earlier answer: what it
    /// came to is said of its own tool, and so is the picture it looked at.
    #[test]
    fn a_program_is_told_of_its_own_tool_where_an_id_is_used_again() {
        let mut asked = request(&["Hi".to_owned()], ToolList::default());
        let id = || CallId("c1".to_owned());
        asked.transcript.0.push(Message::Aqua {
            body: String::new(),
            calls: vec![ToolCall {
                id: id(),
                operation: "note.list".to_owned(),
                args: "{}".to_owned(),
                provider: None,
            }],
        });
        asked.transcript.0.push(Message::Tool {
            call: id(),
            outcome: ToolOutcome::of(Value::from("nothing")),
        });
        let asked = looks(asked);
        let told = telling(&asked, None, &[]);
        let Next::Results(results) = &told.next else {
            panic!("results")
        };
        assert!(in_words(results, Sight::Beside).contains("file-look (c1) came to:"));
        let [BrainBlock::Text(words), _] = told.looks(Past::Heard).unwrap().blocks(Vec::new())
        else {
            panic!("words, and the picture")
        };
        assert!(words.contains("your call c1 (file-look)"), "{words}");
    }

    /// What a call came to says which tool it was, also where the call itself
    /// is left out and another has its id. That counts like all it is told.
    #[test]
    fn a_result_that_stays_says_its_tool_where_its_call_is_left_out() {
        let mut asked = request(&["Hi".to_owned()], ToolList::default());
        let id = || CallId("c1".to_owned());
        asked.transcript.0.push(Message::Aqua {
            body: "a".repeat(100_000),
            calls: vec![ToolCall {
                id: id(),
                operation: "note.list".to_owned(),
                args: "{}".to_owned(),
                provider: None,
            }],
        });
        asked.transcript.0.push(Message::Tool {
            call: id(),
            outcome: ToolOutcome::of(Value::from("nothing")),
        });
        let asked = looks(asked);
        let told = telling(&asked, None, &[]);
        let kept = |beside| texts(told.context(Past::Whole, beside, Sight::Beside).0);
        let whole = kept(0);
        let [.., came, called] = &whole[..] else {
            panic!("what the call came to, and the next")
        };
        assert_eq!(came, "Your call note-list (c1) came to:\n\"nothing\"");
        assert!(called.contains("You called file-look (c1)"), "{called}");
        let room = MAX_TOLD_BYTES - LEFT_OUT.len() - came.len() - called.len();
        let after = |from: usize| [&[LEFT_OUT.to_owned()][..], &whole[from..]].concat();
        assert_eq!(kept(room), after(2));
        assert_eq!(kept(room + 1), after(3));
    }

    /// What goes before what a program is told next, as it reads that.
    fn before(told: &Telling<'_>, past: Past) -> Vec<String> {
        texts(told.context(past, 0, Sight::Older).0)
    }

    fn texts(blocks: Vec<BrainBlock>) -> Vec<String> {
        let texts = blocks.into_iter().map(|block| match block {
            BrainBlock::Text(text) => text,
            BrainBlock::File { .. } => panic!("it is told words"),
        });
        texts.collect()
    }

    #[test]
    fn a_program_is_told_the_question_and_then_what_its_calls_came_to() {
        let call = ToolCall {
            id: CallId("c1".to_owned()),
            operation: "note.add".to_owned(),
            args: "{}".to_owned(),
            provider: None,
        };
        let asked = request(&["Hi".to_owned()], ToolList::default());
        let told = telling(&asked, Some(0), &[]);
        assert!(matches!(&told.next, Next::Question(words) if words[..] == ["Hi"]));
        assert!(before(&told, Past::Whole).is_empty());
        let mut said = asked.transcript.0.clone();
        said.push(Message::Aqua {
            body: String::new(),
            calls: vec![call],
        });
        said.push(Message::Tool {
            call: CallId("c1".to_owned()),
            outcome: ToolOutcome::Uncertain,
        });
        let asked = BrainRequest {
            transcript: Transcript(said),
            tools: ToolList::default(),
            history: 0,
        };
        // Its turn has told it what it began with.
        let told = telling(&asked, None, &[]);
        let Next::Results(results) = &told.next else {
            panic!("results")
        };
        assert_eq!(results.len(), 1);
        assert!(results[0].told(Sight::Older).1);
        // The process that made the call heard all of it. Another is told
        // it in words, and one whose session is new what went before.
        assert!(before(&told, Past::Unheard).is_empty());
        let whole = before(&told, Past::Whole);
        assert_eq!(whole.len(), 2);
        assert_eq!(whole[0], "Your person said:\nHi");
        assert!(whole[1].contains("You called note-add (c1)"));
        assert!(in_words(results, Sight::Older).contains("note-add (c1) was not done:"));
    }

    #[test]
    fn a_program_is_told_what_it_did_not_hear_and_all_of_it_when_it_is_new() {
        let said = vec![
            person("One."),
            Message::Aqua {
                body: "One.".to_owned(),
                calls: Vec::new(),
            },
            Message::Note {
                body: "Good morning".to_owned(),
                sent: None,
            },
            person("My sister is called Ada."),
            person("What is she called?"),
        ];
        let asked = BrainRequest {
            transcript: Transcript(said),
            tools: ToolList::default(),
            history: 0,
        };
        // It was told the first, and said the second itself.
        let told = telling(&asked, Some(2), &[]);
        let Next::Question(words) = &told.next else {
            panic!("a question")
        };
        assert_eq!(words[..], ["What is she called?"]);
        let since = before(&told, Past::Unheard);
        let unheard = [
            "The home said:\nGood morning",
            "Your person said:\nMy sister is called Ada.",
        ];
        assert_eq!(since, unheard);
        let all = before(&told, Past::Whole);
        assert_eq!(all[..2], ["Your person said:\nOne.", "You said:\nOne."]);
        assert_eq!(all[2..], unheard);
    }

    #[test]
    fn what_was_said_longest_ago_is_left_out_of_what_a_program_is_told_before() {
        let long = |of: &str| person(&of.repeat(100_000));
        let said = vec![long("a"), long("b"), long("c"), person("And?")];
        let asked = BrainRequest {
            transcript: Transcript(said),
            tools: ToolList::default(),
            history: 0,
        };
        let told = telling(&asked, Some(0), &[]);
        let whole = before(&told, Past::Whole);
        assert_eq!(whole.len(), 3);
        assert_eq!(whole[0], LEFT_OUT);
        assert!(whole[1].ends_with('b'));
        // What it is shown beside that counts as if it were told.
        let (shown, given) = told.context(Past::Whole, 100_000, Sight::Older);
        assert_eq!(texts(shown), [LEFT_OUT, &whole[2]]);
        assert_eq!((given.told, given.left_out), (vec![2], vec![0, 1]));
    }

    /// What was said and held back is told to the program that goes on
    /// with its session, also when an older turn of that session has
    /// answered since: that it spoke later is not that it heard.
    #[test]
    fn what_a_program_did_not_hear_is_told_whoever_spoke_after_it() {
        let said = vec![
            person("Hi"),
            person("And tidy up"),
            Message::Aqua {
                body: "Watered.".to_owned(),
                calls: Vec::new(),
            },
            person("Go on"),
        ];
        let asked = BrainRequest {
            transcript: Transcript(said),
            tools: ToolList::default(),
            history: 0,
        };
        let since = before(&telling(&asked, Some(1), &[]), Past::Unheard);
        let unheard = ["Your person said:\nAnd tidy up", "You said:\nWatered."];
        assert_eq!(since, unheard);
        // One whose turn has told it all of that is told none of it again.
        assert!(before(&telling(&asked, None, &[]), Past::Unheard).is_empty());
    }

    /// However a program divides what it says, it says no more in one answer
    /// than an answer holds. What it said before it called something is no
    /// part of what it says after.
    #[test]
    fn a_program_that_never_stops_saying_something_has_failed() {
        let says = |text: &str| BrainSaid::Said {
            message: "m".to_owned(),
            text: text.to_owned(),
        };
        let calls = || {
            BrainSaid::Calls(opus::BrainCall {
                call: "c".to_owned(),
                tool: "files".to_owned(),
                arguments: prima::json::Members::new(),
            })
        };
        for piece in ["x".repeat(1_000), "x".to_owned()] {
            let mut hearing = Hearing::of(Vec::new(), None);
            for _ in 0..2 {
                assert!(hearing.hears(says(&"x".repeat(MAX_SAID_BYTES))).is_none());
                assert!(hearing.hears(calls()).is_some());
            }
            let mut said = (1..=MAX_SAID_BYTES).map(|_| hearing.hears(says(&piece)));
            let ended = said.find_map(|said| said).unwrap();
            let failed = BrainEnd::Failed(SAID_TOO_MUCH);
            assert_eq!(ended, [TurnEvent::BrainDone(failed)]);
        }
    }

    /// What stands between two parts of an answer is as much of it as they
    /// are.
    #[test]
    fn an_answer_in_parts_is_held_to_the_byte() {
        let says = |bytes: usize| BrainSaid::Said {
            message: "m".to_owned(),
            text: "x".repeat(bytes),
        };
        let calls = BrainSaid::Calls(opus::BrainCall {
            call: "c".to_owned(),
            tool: "files".to_owned(),
            arguments: prima::json::Members::new(),
        });
        let rests = BrainSaid::Rests {
            answered: vec!["p".to_owned()],
            stop: BrainStop::EndTurn,
        };
        let half = MAX_SAID_BYTES / 2;
        for ends in [calls, rests] {
            let mut hearing = Hearing::of(vec!["p".to_owned()], None);
            assert!(hearing.hears(says(half)).is_none());
            assert!(hearing.hears(says(half - 2)).is_none());
            let ended = hearing.hears(ends).unwrap();
            let (TurnEvent::BrainDelta(Delta(said)) | TurnEvent::BrainDone(BrainEnd::Said(said))) =
                &ended[0]
            else {
                panic!("{ended:?}")
            };
            assert_eq!(said.len(), MAX_SAID_BYTES);
        }
        let mut hearing = Hearing::of(Vec::new(), None);
        assert!(hearing.hears(says(half)).is_none());
        let ended = hearing.hears(says(half - 1)).unwrap();
        let failed = BrainEnd::Failed(SAID_TOO_MUCH);
        assert_eq!(ended, [TurnEvent::BrainDone(failed)]);
    }

    /// A program that goes on with its session answers first what an
    /// earlier turn asked, which its person stopped. That is no answer of
    /// the turn it thinks for now, and neither is an answer to a post this
    /// turn never made, whatever it is called.
    #[test]
    fn only_an_answer_to_a_post_this_turn_waits_for_is_its_answer() {
        use prima::TurnId;
        let (turn, other) = (TurnId::mint(1, [1; 10]), TurnId::mint(1, [2; 10]));
        let says = |text: &str| BrainSaid::Said {
            message: "m".to_owned(),
            text: text.to_owned(),
        };
        let rests = |answered: Vec<String>, stop| BrainSaid::Rests { answered, stop };
        let posted = || vec![format!("{turn}:1")];
        let mut hearing = Hearing::of(posted(), None);
        assert!(hearing.hears(says("About the first.")).is_none());
        let theirs = vec![format!("{other}:1")];
        let rested = rests(theirs.clone(), BrainStop::EndTurn);
        assert!(hearing.hears(rested).is_none());
        // Nor is its failing at that one a failure of this.
        assert!(hearing.hears(rests(theirs, BrainStop::Error)).is_none());
        // A post of this turn's name that it never made is none of its own.
        assert!(hearing.hears(says("About nothing.")).is_none());
        let unknown = vec![format!("{turn}:987")];
        let rested = rests(unknown.clone(), BrainStop::EndTurn);
        assert!(hearing.hears(rested).is_none());
        let not_taken = BrainSaid::NotTaken {
            post: unknown[0].clone(),
            why: opus::BrainRefused {
                how: opus::BrainNo::Unsupported,
                says: String::new(),
            },
        };
        assert!(hearing.hears(not_taken).is_none());
        assert!(hearing.hears(says("About the second.")).is_none());
        let ended = hearing.hears(rests(posted(), BrainStop::EndTurn)).unwrap();
        let said = BrainEnd::Said("About the second.".to_owned());
        assert_eq!(ended, [TurnEvent::BrainDone(said)]);

        // One that rests and names no post has answered none of this turn's.
        let mut hearing = Hearing::of(posted(), None);
        assert!(hearing.hears(says("Hello.")).is_none());
        let rested = rests(Vec::new(), BrainStop::EndTurn);
        assert!(hearing.hears(rested).is_none());
        // One that could not go on, and names none, was at this turn's.
        let failed = hearing.hears(rests(Vec::new(), BrainStop::Error)).unwrap();
        assert!(matches!(
            failed[..],
            [TurnEvent::BrainDone(BrainEnd::Failed(_))]
        ));
    }
}
