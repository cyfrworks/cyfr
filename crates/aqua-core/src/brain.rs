// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A turn and a model reagent, each in the other's words
//! (`prima::model`).

use prima::json;
use prima::model::{
    AnswerBlock, Block, DeclineKind, Message as Told, Request, Response, Role, Tool,
    ToolCall as ModelCall, ToolResult, Unanswerable, read_chat,
};
use prima::{Class, Reason, Refusal};

use crate::turn::{
    BrainEnd, BrainRequest, CallId, Delta, Message, ToolCall, ToolOutcome, Transcript, TurnEvent,
};

/// What `model` is asked, told `system` first and offered `tools`, each
/// under its operation's name.
pub fn asked(request: &BrainRequest, model: &str, system: &str, tools: &[Tool]) -> Request {
    let offered: Vec<Tool> = tools
        .iter()
        .filter(|tool| request.tools.0.contains(&tool.name))
        .map(|tool| Tool {
            name: to_model(&tool.name),
            ..tool.clone()
        })
        .collect();
    Request {
        model: model.to_owned(),
        system: Some(system.to_owned()),
        messages: told(&request.transcript),
        tools: (!offered.is_empty()).then_some(offered),
        provider_tools: None,
        max_tokens: None,
        temperature: None,
        options: None,
    }
}

/// An operation's name as a provider takes a tool's: no dot, and a hyphen no
/// catalog name has.
pub fn to_model(operation: &str) -> String {
    operation.replace('.', "-")
}

/// The operation a brain named by a tool's name.
pub fn from_model(tool: &str) -> String {
    tool.replacen('-', ".", 1)
}

fn told(transcript: &Transcript) -> Vec<Told> {
    let mut messages = Vec::new();
    for message in &transcript.0 {
        let (role, content) = match message {
            Message::Person { body, .. } | Message::Note { body } => {
                (Role::User, vec![Block::Text(body.clone())])
            }
            Message::Aqua { body, calls } => {
                let said = (!body.is_empty()).then(|| Block::Text(body.clone()));
                let calls = calls.iter().map(call);
                (Role::Assistant, said.into_iter().chain(calls).collect())
            }
            Message::Tool { call, outcome } => {
                (Role::Tool, vec![result(transcript, call, outcome)])
            }
        };
        if !content.is_empty() {
            messages.push(Told { role, content });
        }
    }
    messages
}

fn call(call: &ToolCall) -> Block {
    // A provider reads its own calls again, and takes none that is no
    // object. What was wrong with this one is in its result.
    let arguments = call.document().map(|_| call.args.clone());
    Block::ToolCall(ModelCall {
        id: call.id.0.clone(),
        name: to_model(&call.operation),
        arguments: arguments.unwrap_or_else(|_| "{}".to_owned()),
        provider_data: call.provider.clone(),
    })
}

fn result(transcript: &Transcript, id: &CallId, outcome: &ToolOutcome) -> Block {
    let mut calls = transcript.0.iter().flat_map(|message| match message {
        Message::Aqua { calls, .. } => calls.as_slice(),
        Message::Person { .. } | Message::Note { .. } | Message::Tool { .. } => &[],
    });
    let name = calls
        .find(|call| call.id == *id)
        .map(|call| to_model(&call.operation));
    let (content, failed) = match outcome {
        ToolOutcome::Done(answer) => (json::write(answer.value()), false),
        ToolOutcome::Refused(why) => (why.message.clone().into_owned(), true),
        ToolOutcome::Uncertain => (
            "It is not known whether this happened. Say so, and do not repeat it by yourself."
                .to_owned(),
            true,
        ),
    };
    Block::ToolResult(ToolResult {
        tool_call_id: id.0.clone(),
        name: name.unwrap_or_default(),
        content,
        is_error: Some(failed),
    })
}

const NO_ANSWER: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("model_answer_unreadable"),
    "The model's answer could not be read.",
);
const SAID_NOTHING: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("model_said_nothing"),
    "The model gave no answer.",
);

/// What a model reagent answered, as what happened to the turn that asked.
/// Every text is some: one that is no answer is a brain that failed.
pub fn heard(answer: &str) -> Vec<TurnEvent> {
    let end = match read_chat(answer) {
        Ok(Ok(response)) => return said(response),
        Ok(Err(declined)) => declined_as(declined.kind),
        Err(Unanswerable) => NO_ANSWER,
    };
    vec![TurnEvent::BrainDone(BrainEnd::Failed(end))]
}

fn said(response: Response) -> Vec<TurnEvent> {
    let (mut text, mut calls) = (String::new(), Vec::new());
    for block in response.content {
        match block {
            AnswerBlock::Text(piece) => text.push_str(&piece),
            AnswerBlock::ToolCall(call) => calls.push(TurnEvent::BrainToolCall(ToolCall {
                id: CallId(call.id),
                operation: from_model(&call.name),
                args: call.arguments,
                provider: call.provider_data,
            })),
        }
    }
    if calls.is_empty() {
        let end = if text.trim().is_empty() {
            BrainEnd::Failed(SAID_NOTHING)
        } else {
            BrainEnd::Said(text)
        };
        return vec![TurnEvent::BrainDone(end)];
    }
    // What it said before it asked is no reply yet.
    calls.insert(0, TurnEvent::BrainDelta(Delta(text)));
    calls.push(TurnEvent::BrainDone(BrainEnd::Asked));
    calls
}

/// Why there is no answer, for the person. What the provider itself wrote
/// may name anything, and is not repeated.
fn declined_as(kind: DeclineKind) -> Refusal {
    let (class, reason, message) = match kind {
        DeclineKind::SecretDenied => (
            Class::SetupRequired,
            "model_key_missing",
            "Connect a key for the model first.",
        ),
        DeclineKind::Authentication => (
            Class::SetupRequired,
            "model_key_refused",
            "The model's provider did not take the key.",
        ),
        DeclineKind::RateLimited => (
            Class::RateLimited,
            "model_rate_limited",
            "The model's provider asks to wait a moment.",
        ),
        DeclineKind::Overloaded | DeclineKind::ProviderError | DeclineKind::IncompleteStream => (
            Class::Unavailable,
            "model_unavailable",
            "The model's provider did not answer.",
        ),
        DeclineKind::UnknownModel => (
            Class::SetupRequired,
            "model_unknown",
            "The provider does not have this model.",
        ),
        DeclineKind::InvalidRequest => (
            Class::InvalidArgument,
            "model_refused_request",
            "The model's provider did not take the request.",
        ),
    };
    Refusal::new(class, Reason::new(reason), message)
}

#[cfg(test)]
mod tests {
    use prima::MessageId;
    use prima::testkit::vectors;

    use super::*;
    use crate::turn::ToolList;

    fn request(messages: Vec<Message>) -> BrainRequest {
        BrainRequest {
            transcript: Transcript(messages),
            tools: ToolList(vec!["run.start".to_owned()]),
        }
    }

    fn tool(name: &str) -> Tool {
        Tool {
            name: name.to_owned(),
            description: String::new(),
            parameters: "{}".to_owned(),
        }
    }

    #[test]
    fn every_answer_of_the_contract_is_heard() {
        let vectors = vectors("model_chat");
        let answers = vectors.cases("results").iter();
        let heard: Vec<_> = answers
            .filter(|case| case["function"] == prima::model::CHAT)
            .map(|case| heard(&case["result"].to_string()))
            .collect();
        let [calls, text, refused, cut] = &heard[..] else {
            panic!("{heard:?}")
        };
        let call = ToolCall {
            id: CallId("call_2".to_owned()),
            operation: "files.read".to_owned(),
            args: r#"{"path":"data/a.md"}"#.to_owned(),
            provider: None,
        };
        let before = Delta("Reading the file.".to_owned());
        assert_eq!(
            calls[..],
            [
                TurnEvent::BrainDelta(before),
                TurnEvent::BrainToolCall(call),
                TurnEvent::BrainDone(BrainEnd::Asked)
            ]
        );
        let done = |end| [TurnEvent::BrainDone(end)];
        assert_eq!(text[..], done(BrainEnd::Said("Done.".to_owned())));
        let failed = |events: &[TurnEvent]| match events {
            [TurnEvent::BrainDone(BrainEnd::Failed(why))] => (why.class, why.message.clone()),
            other => panic!("{other:?}"),
        };
        let (class, message) = failed(refused);
        assert_eq!(class, Class::SetupRequired);
        assert!(!message.contains("Incorrect"), "{message}");
        assert_eq!(failed(cut).0, Class::Unavailable);
    }

    #[test]
    fn what_is_no_answer_is_a_brain_that_failed() {
        let nothing = r#"{"ok":{"model":"m","content":[],"stop-reason":"end-turn","usage":{"input-tokens":1,"output-tokens":0,"cache-read-tokens":0,"cache-write-tokens":0}}}"#;
        for answer in [
            "",
            "null",
            "{}",
            r#"{"ok":{}}"#,
            r#"{"ok":1,"err":2}"#,
            nothing,
        ] {
            assert!(
                matches!(
                    heard(answer)[..],
                    [TurnEvent::BrainDone(BrainEnd::Failed(_))]
                ),
                "{answer}"
            );
        }
    }

    #[test]
    fn a_turn_is_told_to_the_model_in_order() {
        let call = |id: &str, args: &str| ToolCall {
            id: CallId(id.to_owned()),
            operation: "run.start".to_owned(),
            args: args.to_owned(),
            provider: Some(r#"{"item":"fc_1"}"#.to_owned()),
        };
        let came = |id: &str, outcome| Message::Tool {
            call: CallId(id.to_owned()),
            outcome,
        };
        let question = Message::Person {
            id: MessageId::mint(1, [1; 10]),
            body: "Hi".to_owned(),
        };
        let messages = vec![
            question,
            Message::Aqua {
                body: String::new(),
                calls: vec![call("c1", r#"{"a":1}"#), call("c2", "{")],
            },
            came("c1", ToolOutcome::of(json::Value::from("a page"))),
            came("c2", ToolOutcome::Uncertain),
        ];
        let tools = [tool("run.start"), tool("file.read")];
        let asked = asked(&request(messages), "m", "You are Aqua.", &tools);
        let names: Vec<_> = asked.tools.iter().flatten().map(|it| &it.name).collect();
        assert_eq!(names, ["run-start"]);
        let written = prima::testkit::stored(&asked.messages);
        assert_eq!(
            written,
            concat!(
                r#"[{"role":"user","content":[{"text":"Hi"}]},"#,
                r#"{"role":"assistant","content":["#,
                r#"{"tool-call":{"id":"c1","name":"run-start","arguments":"{\"a\":1}","provider-data":"{\"item\":\"fc_1\"}"}},"#,
                r#"{"tool-call":{"id":"c2","name":"run-start","arguments":"{}","provider-data":"{\"item\":\"fc_1\"}"}}]},"#,
                r#"{"role":"tool","content":[{"tool-result":{"tool-call-id":"c1","name":"run-start","content":"\"a page\"","is-error":false}}]},"#,
                r#"{"role":"tool","content":[{"tool-result":{"tool-call-id":"c2","name":"run-start","content":"It is not known whether this happened. Say so, and do not repeat it by yourself.","is-error":true}}]}]"#,
            )
        );
    }
}
