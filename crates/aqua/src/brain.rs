// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The brain of a turn: a model asked through a reagent, or a program in a
//! session of its own, and what either is told of itself and of what it may
//! do.

use aqua_core::{
    BrainEnd, BrainRequest, CallId, Delta, Message, ToolCall, ToolList, ToolOutcome, TurnBudget,
    TurnEvent,
};
use opus::ops::RunStartArgs;
use opus::{BrainBlock, BrainFailure, BrainSaid, BrainStop, BrainTool};
use prima::json::{self, Document, Value};
use prima::model::{CHAT, ChatArgs, Tool};
use prima::{Catalog, Class, EntryRef, OpName, Plane, Reason, Refusal};

use crate::crew::Crewed;
use crate::ops::crew::Model;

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
/// call, and what a turn does itself. It is an offer, and the Gate decides
/// every call.
pub(crate) fn offered(catalog: &Catalog, tools: &[String], beside: bool) -> ToolList {
    let mut names: Vec<String> = Vec::new();
    for name in tools {
        if of_turns(catalog, name).is_some() && !names.contains(name) {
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
        own.or_else(|| declared(of_turns(catalog, name)?))
    });
    tools.collect()
}

/// An operation as its catalog file has it: what it does, and what it takes.
/// None of one that says nothing of that, which no turn calls.
fn declared(decl: &prima::OpDecl) -> Option<Tool> {
    Some(Tool {
        name: decl.name.to_string(),
        description: decl.summary.to_owned(),
        parameters: decl.args_schema?.to_owned(),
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

/// The run that answers `request` by `model`, told `who` it is. What was
/// said longest ago is left out as far as it must be for the rest to fit.
pub(crate) fn run(
    request: &BrainRequest,
    model: &Model,
    who: &Crewed,
    tools: &[Tool],
) -> Result<RunStartArgs, Refusal> {
    let mut request = request.clone();
    let input = loop {
        let asked = ChatArgs {
            request: aqua_core::asked(&request, &model.model, &who.text, tools),
        };
        let input = serde_json::to_string(&asked).map_err(|_| UNWRITABLE)?;
        if input.len() <= MAX_INPUT_BYTES {
            break input;
        }
        request.transcript = request.transcript.shorter().ok_or(TOO_LONG)?;
    };
    Ok(RunStartArgs {
        entry: EntryRef::parse(&model.reagent).map_err(|_| UNWRITABLE)?,
        function: CHAT.to_owned(),
        input: Document::parse(&input).map_err(|_| UNWRITABLE)?,
    })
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
/// what its calls came to: what is longest ago, and the end of what is too
/// long, is left out.
const MAX_TOLD_BYTES: usize = 262_144;

/// What a program is told next, and all that was said before it.
pub(crate) struct Telling {
    pub(crate) next: Next,
    /// What was said before that, each as a program reads it, the oldest
    /// first.
    before: Vec<String>,
    /// Which of those is the first a program that goes on with its session
    /// was not told.
    unheard: usize,
}

pub(crate) enum Next {
    /// The question the turn answers.
    Question(String),
    /// What the calls it made in this turn came to since it last spoke.
    Results(Vec<Came>),
}

/// What a call came to, as a program is told it.
pub(crate) struct Came {
    pub(crate) call: String,
    /// The tool it called, under the name the program knows it by.
    tool: String,
    pub(crate) content: String,
    pub(crate) failed: bool,
}

/// What of `request` a program is to be told. `unheard` says which of what
/// the turn began with is the first its session was not told, counted from
/// the oldest: none once this turn has told it all of that.
pub(crate) fn telling(request: &BrainRequest, unheard: Option<usize>) -> Telling {
    let said = &request.transcript.0;
    // Only this turn's own calls are told as calls: what was said in the
    // turns before it is words.
    let called = said
        .iter()
        .rposition(|message| matches!(message, Message::Aqua { calls, .. } if !calls.is_empty()));
    let unheard = |before: &[Message]| unheard.map_or(before.len(), |at| at.min(before.len()));
    let Some(at) = called else {
        let asks = said
            .iter()
            .rposition(|message| matches!(message, Message::Person { .. } | Message::Note { .. }));
        let (before, question) = match asks {
            Some(at) => (&said[..at], words(&said[at])),
            None => (&said[..], String::new()),
        };
        return Telling {
            next: Next::Question(question),
            unheard: unheard(before),
            before: before.iter().map(read).collect(),
        };
    };
    let calls = match &said[at] {
        Message::Aqua { calls, .. } => calls.as_slice(),
        Message::Person { .. } | Message::Note { .. } | Message::Tool { .. } => &[],
    };
    let results = said[at + 1..].iter().filter_map(|message| match message {
        Message::Tool { call, outcome } => {
            let made = calls.iter().find(|it| it.id == *call);
            let tool = made.map_or_else(String::new, |it| aqua_core::to_model(&it.operation));
            let (content, failed) = result(outcome);
            Some(Came {
                call: call.0.clone(),
                tool,
                content,
                failed,
            })
        }
        Message::Person { .. } | Message::Note { .. } | Message::Aqua { .. } => None,
    });
    Telling {
        next: Next::Results(results.collect()),
        unheard: unheard(&said[..=at]),
        before: said[..=at].iter().map(read).collect(),
    }
}

impl Telling {
    /// What goes before what it is told next, for a program that did not
    /// hear it: all of it for one whose session is new, and for one that
    /// goes on with its session all from the first it was not told. What
    /// its own turns said after that is among it, in its place.
    pub(crate) fn context(&self, fresh: bool) -> Vec<BrainBlock> {
        let unheard = if fresh {
            &self.before[..]
        } else {
            &self.before[self.unheard..]
        };
        let mut bytes = 0;
        let mut told: Vec<_> = unheard
            .iter()
            .rev()
            .take_while(|it| {
                bytes += it.len();
                bytes <= MAX_TOLD_BYTES
            })
            .map(|it| BrainBlock::Text(it.clone()))
            .collect();
        told.reverse();
        told
    }
}

/// What a program's calls came to, in words: for one that is not the
/// process that made them, which takes no answer to a call it does not wait
/// for.
pub(crate) fn in_words(results: &[Came]) -> String {
    let most = MAX_TOLD_BYTES / results.len().max(1);
    let mut said = String::from("What the calls you made came to:");
    for came in results {
        let how = if came.failed {
            "was not done"
        } else {
            "came to"
        };
        let mut end = came.content.len().min(most);
        while !came.content.is_char_boundary(end) {
            end -= 1;
        }
        said.push_str(&format!(
            "\n\n{} ({}) {how}:\n{}",
            came.tool,
            came.call,
            &came.content[..end]
        ));
    }
    said
}

/// What a message says, without who said it.
fn words(message: &Message) -> String {
    match message {
        Message::Person { body, .. } | Message::Note { body } | Message::Aqua { body, .. } => {
            body.clone()
        }
        Message::Tool { outcome, .. } => result(outcome).0,
    }
}

/// A message as a program reads it that was not there when it was said.
fn read(message: &Message) -> String {
    match message {
        Message::Person { body, .. } => format!("Your person said:\n{body}"),
        Message::Note { body } => format!("The home said:\n{body}"),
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
            let (content, failed) = result(outcome);
            let how = if failed { "was not done" } else { "came to" };
            format!("Your call {} {how}:\n{content}", call.0)
        }
    }
}

/// What a call came to, as a program is told it: the words, and whether it
/// failed.
fn result(outcome: &ToolOutcome) -> (String, bool) {
    match outcome {
        ToolOutcome::Done(answer) => (json::write(answer.value()), false),
        ToolOutcome::Refused(why) => (why.message.clone().into_owned(), true),
        ToolOutcome::Uncertain => (
            "It is not known whether this happened. Say so, and do not repeat it by yourself."
                .to_owned(),
            true,
        ),
    }
}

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
const SAID_NOTHING: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("program_said_nothing"),
    "The program gave no answer.",
);

/// Nobody knows whether the program was told what the turn asks, and it is
/// not told again by itself.
pub(crate) const NOT_KNOWN_TOLD: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("program_post_uncertain"),
    "It is not known whether the program was asked this. Ask again if you like.",
);

/// How a failure of a program reads to the turn's person.
pub(crate) fn failed(kind: BrainFailure) -> Refusal {
    let (class, reason, message) = match kind {
        BrainFailure::Authentication => (
            Class::SetupRequired,
            "program_signed_out",
            "Sign the program in first.",
        ),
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

/// What a program has said so far of the answer it is giving to one turn.
///
/// A program that goes on with its session may answer first what an earlier
/// turn asked it, which that turn's person stopped. Whatever it says of
/// that is no answer of this turn's: a program names the posts it answered
/// as it rests, and only an answer to one this turn posted and waits for is
/// taken for one.
pub(crate) struct Hearing {
    said: String,
    /// The posts of this turn's that its program is to answer.
    posts: Vec<String>,
}

impl Hearing {
    pub(crate) fn of(posts: Vec<String>) -> Self {
        Self {
            said: String::new(),
            posts,
        }
    }

    /// Takes the next thing a program said, and answers what happened to
    /// the turn if that ends its asking: a call, an answer or a failure.
    /// None is something the turn goes on listening after.
    pub(crate) fn hears(&mut self, said: BrainSaid) -> Option<Vec<TurnEvent>> {
        let done = |end| Some(vec![TurnEvent::BrainDone(end)]);
        let own = |post: &String| self.posts.contains(post);
        match said {
            BrainSaid::Said { text, .. } => {
                if !self.said.is_empty() {
                    self.said.push_str("\n\n");
                }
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
            BrainSaid::Rests { .. } | BrainSaid::NotTaken { .. } => {
                done(BrainEnd::Failed(BRAIN_FAILED))
            }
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
            | BrainSaid::Woke => None,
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
    use crate::ops::crew::Brain;

    fn catalog() -> Catalog {
        opus::ops::declare(crate::ops::declare(Catalog::default()))
    }

    fn person(body: &str) -> Message {
        Message::Person {
            id: MessageId::mint(1, [1; 10]),
            body: body.to_owned(),
        }
    }

    fn request(bodies: &[String], tools: ToolList) -> BrainRequest {
        BrainRequest {
            transcript: Transcript(bodies.iter().map(|body| person(body)).collect()),
            tools,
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
        let expected = [
            "run.start",
            "note.add",
            "put_cards",
            "write_frame_state",
            "say_aloud",
        ];
        assert_eq!(offered.0, expected);
        let alone = super::offered(&catalog(), &who.tools, false);
        assert!(!alone.0.contains(&"say_aloud".to_owned()));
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
        let run = run(&request(&["Hi".to_owned()], offered), &model, &who, &tools).unwrap();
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
        let run_of = run(&asked, &model, &who, &[]).unwrap();
        assert!(run_of.check().is_ok());
        let asked = run_of.input.value().get("request").unwrap();
        let told = asked.get("messages").unwrap().as_list().unwrap();
        assert_eq!(told.len(), 2);
        let asked = request(&["a".repeat(300_000)], ToolList::default());
        assert_eq!(run(&asked, &model, &who, &[]).unwrap_err(), TOO_LONG);
    }

    fn texts(blocks: &[BrainBlock]) -> Vec<&str> {
        let texts = blocks.iter().map(|block| match block {
            BrainBlock::Text(text) => text.as_str(),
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
        let told = telling(&asked, Some(0));
        assert!(matches!(&told.next, Next::Question(body) if body == "Hi"));
        assert!(told.context(true).is_empty());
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
        };
        // Its turn has told it what it began with.
        let told = telling(&asked, None);
        let Next::Results(results) = &told.next else {
            panic!("results")
        };
        assert_eq!(results.len(), 1);
        assert!(results[0].failed);
        // The process that made the call heard all of it. Another is told
        // it in words, and one whose session is new what went before.
        assert!(told.context(false).is_empty());
        let before = told.context(true);
        assert_eq!(before.len(), 2);
        assert_eq!(texts(&before)[0], "Your person said:\nHi");
        assert!(texts(&before)[1].contains("You called note-add (c1)"));
        assert!(in_words(results).contains("note-add (c1) was not done:"));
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
            },
            person("My sister is called Ada."),
            person("What is she called?"),
        ];
        let asked = BrainRequest {
            transcript: Transcript(said),
            tools: ToolList::default(),
        };
        // It was told the first, and said the second itself.
        let told = telling(&asked, Some(2));
        assert!(matches!(&told.next, Next::Question(body) if body == "What is she called?"));
        let since = told.context(false);
        let since = texts(&since);
        let unheard = [
            "The home said:\nGood morning",
            "Your person said:\nMy sister is called Ada.",
        ];
        assert_eq!(since, unheard);
        let all = told.context(true);
        assert_eq!(
            texts(&all)[..2],
            ["Your person said:\nOne.", "You said:\nOne."]
        );
        assert_eq!(texts(&all)[2..], unheard);
    }

    #[test]
    fn what_was_said_longest_ago_is_left_out_of_what_a_program_is_told_before() {
        let long = |of: &str| person(&of.repeat(100_000));
        let said = vec![long("a"), long("b"), long("c"), person("And?")];
        let asked = BrainRequest {
            transcript: Transcript(said),
            tools: ToolList::default(),
        };
        let before = telling(&asked, Some(0)).context(true);
        assert_eq!(before.len(), 2);
        assert!(texts(&before)[0].ends_with('b'));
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
        };
        let since = telling(&asked, Some(1)).context(false);
        let unheard = ["Your person said:\nAnd tidy up", "You said:\nWatered."];
        assert_eq!(texts(&since), unheard);
        // One whose turn has told it all of that is told none of it again.
        assert!(telling(&asked, None).context(false).is_empty());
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
        let rests = |answered: Vec<String>, stop| BrainSaid::Rests {
            answered,
            stop,
            from: None,
        };
        let posted = || vec![format!("{turn}:1")];
        let mut hearing = Hearing::of(posted());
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
        let mut hearing = Hearing::of(posted());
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
