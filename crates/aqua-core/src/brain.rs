// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A turn and a model reagent, each in the other's words
//! (`prima::model`).

use prima::b64;
use prima::model::{
    AnswerBlock, Block, DeclineKind, Image, Message as Told, Request, Response, Role, Tool,
    ToolCall as ModelCall, ToolResult, Unanswerable, read_chat,
};
use prima::{Class, Reason, Refusal};

use crate::turn::{
    BrainEnd, BrainRequest, CallId, Delta, Message, ToolCall, Transcript, TurnEvent,
};
use crate::words::Sight;

/// The picture a turn looked at last, as its brain is asked: its bytes, or
/// how the brain sees it in their place.
pub type Seen<'a> = Result<&'a [u8], Sight>;

/// What `model` is asked, told `system` first and offered `tools`, each
/// under its operation's name. `seen` is of the newest picture the request
/// has, and of nothing where it has none.
pub fn asked(
    request: &BrainRequest,
    model: &str,
    system: &str,
    tools: &[Tool],
    seen: Seen<'_>,
) -> Request {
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
        messages: told(&request.transcript, seen),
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

/// Each message in the model's words. The newest picture goes behind
/// everything its answer's calls came to: a provider takes nothing between
/// the calls of an answer and their results.
fn told(transcript: &Transcript, seen: Seen<'_>) -> Vec<Told> {
    let newest = transcript.newest_picture();
    let sight = seen.err().unwrap_or(Sight::Beside);
    let (mut messages, mut shown) = (Vec::new(), None);
    for (at, message) in transcript.0.iter().enumerate() {
        if !matches!(message, Message::Tool { .. }) {
            messages.extend(shown.take());
        }
        let (role, content) = match message {
            Message::Person { body, points, .. } => {
                let points = points.iter().map(|it| Block::Text(it.told()));
                let said = std::iter::once(Block::Text(body.clone()));
                (Role::User, said.chain(points).collect())
            }
            Message::Note { body } | Message::Context { body } => {
                (Role::User, vec![Block::Text(body.clone())])
            }
            Message::Aqua { body, calls } => {
                let said = (!body.is_empty()).then(|| Block::Text(body.clone()));
                let calls = calls.iter().map(call);
                (Role::Assistant, said.into_iter().chain(calls).collect())
            }
            Message::Tool { call, outcome } => {
                let name = transcript.tool_at(at);
                let picture = newest.filter(|(newest, ..)| *newest == at);
                if let (Some((_, _, picture)), Ok(bytes)) = (picture, seen) {
                    let image = Image {
                        media_type: picture.media_type.clone(),
                        data: b64::encode(bytes),
                    };
                    let of = Block::Text(picture.shown(call, &name));
                    shown = Some(Told {
                        role: Role::User,
                        content: vec![of, Block::Image(image)],
                    });
                }
                let sight = picture.map_or(Sight::Older, |_| sight);
                let (content, failed) = outcome.told(sight);
                let result = Block::ToolResult(ToolResult {
                    tool_call_id: call.0.clone(),
                    name,
                    content,
                    is_error: Some(failed),
                });
                (Role::Tool, vec![result])
            }
        };
        if !content.is_empty() {
            messages.push(Told { role, content });
        }
    }
    messages.extend(shown);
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

/// Why a model did not answer that no key of its person's fits.
pub const NO_KEY: &str = "model_key_missing";

/// Why there is no answer, for the person. What the provider itself wrote
/// may name anything, and is not repeated.
fn declined_as(kind: DeclineKind) -> Refusal {
    let (class, reason, message) = match kind {
        DeclineKind::SecretDenied => (
            Class::SetupRequired,
            NO_KEY,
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
    use prima::canvas::Pointing;
    use prima::digest::Digest;
    use prima::json::{Document, Value};
    use prima::testkit::vectors;
    use prima::{MessageId, Revision};

    use super::*;
    use crate::turn::{ToolList, ToolOutcome};
    use crate::words::{Board, Picture, Pointed};

    fn request(messages: Vec<Message>) -> BrainRequest {
        BrainRequest {
            transcript: Transcript(messages),
            tools: ToolList(vec!["run.start".to_owned()]),
            history: 0,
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
            points: None,
        };
        let messages = vec![
            question,
            Message::Aqua {
                body: String::new(),
                calls: vec![call("c1", r#"{"a":1}"#), call("c2", "{")],
            },
            came("c1", ToolOutcome::of(Value::from("a page"))),
            came("c2", ToolOutcome::Uncertain),
        ];
        let tools = [tool("run.start"), tool("file.read")];
        let nothing = Err(Sight::Older);
        let asked = asked(&request(messages), "m", "You are Aqua.", &tools, nothing);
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
    fn looked(path: &str, revision: u64) -> ToolOutcome {
        ToolOutcome::Looked {
            answer: Document::parse(r#"{"picture":{}}"#).unwrap(),
            picture: Picture {
                path: path.to_owned(),
                revision: Revision(revision),
                hash: Digest::of(path.as_bytes()),
                media_type: "image/png".to_owned(),
            },
        }
    }

    /// Everything a model is told of a turn that looked at two pictures in
    /// one answer and called for something else beside them.
    fn sees(seen: Seen<'_>) -> Vec<Told> {
        let call = |id: &str| ToolCall {
            id: CallId(id.to_owned()),
            operation: "file.look".to_owned(),
            args: "{}".to_owned(),
            provider: None,
        };
        let came = |id: &str, outcome| Message::Tool {
            call: CallId(id.to_owned()),
            outcome,
        };
        let messages = vec![
            Message::Note {
                body: "Look".to_owned(),
            },
            Message::Aqua {
                body: String::new(),
                calls: ["c1", "c2", "c3"].map(call).to_vec(),
            },
            came("c1", looked("data/a.png", 4)),
            came("c2", looked("data/b \"c\".png", 7)),
            came("c3", ToolOutcome::of(Value::from("a page"))),
        ];
        asked(&request(messages), "m", "You are Aqua.", &[], seen).messages
    }

    fn result(message: &Told) -> &str {
        let [Block::ToolResult(result)] = &message.content[..] else {
            panic!("a result")
        };
        assert_eq!(result.is_error, Some(false));
        &result.content
    }

    /// The newest picture alone is shown, in a message of its person's side
    /// behind all that its answer's calls came to: a provider takes nothing
    /// between the two. The older one is named.
    #[test]
    fn a_model_is_shown_the_newest_picture_behind_what_its_calls_came_to() {
        let told = sees(Ok(b"\x89PNG"));
        let roles: Vec<_> = told.iter().map(|it| it.role).collect();
        let expected = [
            Role::User,
            Role::Assistant,
            Role::Tool,
            Role::Tool,
            Role::Tool,
            Role::User,
        ];
        assert_eq!(roles, expected);
        let older = result(&told[2]);
        assert!(older.starts_with(r#"{"picture":{}}"#), "{older}");
        assert!(older.contains(r#""data/a.png" at revision 4"#), "{older}");
        assert!(older.contains("is not shown here"), "{older}");
        assert!(result(&told[3]).contains("shown the picture itself beside this"));
        assert_eq!(result(&told[4]), r#""a page""#);
        let [Block::Text(words), Block::Image(image)] = &told[5].content[..] else {
            panic!("a picture")
        };
        assert!(words.contains("your call c2 (file-look)"), "{words}");
        assert!(words.contains(r#""data/b \"c\".png" at revision 7"#));
        assert_eq!(image.media_type, "image/png");
        assert_eq!(image.data, b64::encode(b"\x89PNG"));
    }

    /// A provider may give a call the id of one in an earlier answer. What
    /// each came to is said of its own tool, and so is the picture that the
    /// later one looked at.
    #[test]
    fn what_a_call_came_to_is_of_its_own_tool_where_an_id_is_used_again() {
        let calls = |operation: &str| Message::Aqua {
            body: String::new(),
            calls: vec![ToolCall {
                id: CallId("c1".to_owned()),
                operation: operation.to_owned(),
                args: "{}".to_owned(),
                provider: None,
            }],
        };
        let came = |outcome| Message::Tool {
            call: CallId("c1".to_owned()),
            outcome,
        };
        let messages = vec![
            Message::Note {
                body: "Look".to_owned(),
            },
            calls("note.list"),
            came(ToolOutcome::of(Value::from("nothing"))),
            calls("file.look"),
            came(looked("data/a.png", 4)),
        ];
        let told = asked(&request(messages), "m", "You are Aqua.", &[], Ok(b"a")).messages;
        let results = told.iter().flat_map(|it| &it.content);
        let results = results.filter_map(|block| match block {
            Block::ToolResult(result) => Some(result.name.as_str()),
            _ => None,
        });
        assert_eq!(results.collect::<Vec<_>>(), ["note-list", "file-look"]);
        let Some([Block::Text(words), Block::Image(_)]) = told.last().map(|it| &it.content[..])
        else {
            panic!("a picture")
        };
        assert!(words.contains("your call c1 (file-look)"), "{words}");
    }

    /// Whatever keeps the picture from being shown is in the result, and
    /// nothing stands in its place.
    #[test]
    fn a_picture_that_is_not_shown_is_said_in_its_result_and_nothing_is_in_its_place() {
        for (sight, says) in [
            (Sight::NotTaken, "takes image/png"),
            (Sight::Gone, "another by now, or is gone"),
            (Sight::NoRoom, "no room"),
        ] {
            let told = sees(Err(sight));
            assert_eq!(told.len(), 5, "{sight:?}");
            assert!(told.iter().all(|it| {
                !it.content
                    .iter()
                    .any(|block| matches!(block, Block::Image(_)))
            }));
            let said = result(&told[3]);
            assert!(said.starts_with(r#"{"picture":{}}"#), "{said}");
            assert!(said.contains("You do not see this picture"), "{said}");
            assert!(said.contains(says), "{sight:?}: {said}");
            // The other is said to be the older one, as it is.
            assert!(result(&told[2]).contains("is not shown here"));
        }
    }

    /// What a person points at is data beside their words, and says which
    /// canvas it is on as the turn reaches that.
    #[test]
    fn a_model_is_told_what_its_person_points_at_beside_their_words() {
        let at = Pointing {
            revision: Revision(57),
            nodes: vec![prima::canvas::NodeId::parse("bracket").unwrap()],
            spot: None,
            row: None,
            pick: None,
        };
        for (on, says) in [
            (Board::Own, "on this thread's canvas"),
            (Board::Beside, "which you read with beside: true"),
            (Board::Elsewhere, "which you do not reach"),
        ] {
            let points = Some(Pointed { at: at.clone(), on });
            let message = |points| Message::Person {
                id: MessageId::mint(1, [1; 10]),
                body: "Move this".to_owned(),
                points,
            };
            let nothing = Err(Sight::Older);
            let said = request(vec![message(None), message(points)]);
            let said = asked(&said, "m", "You are Aqua.", &[], nothing).messages;
            assert_eq!(said[0].content, [Block::Text("Move this".to_owned())]);
            let [Block::Text(words), Block::Text(data)] = &said[1].content[..] else {
                panic!("words, and what they point at")
            };
            assert_eq!(words, "Move this");
            assert!(data.contains("your person points at"), "{data}");
            assert!(data.contains(says), "{on:?}: {data}");
            assert!(data.ends_with("\n{\"revision\":57,\"nodes\":[\"bracket\"]}"));
        }
    }
}
