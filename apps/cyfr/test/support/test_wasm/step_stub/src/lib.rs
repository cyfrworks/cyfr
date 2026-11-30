// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// step-stub: a reagent exporting `model:chat/chat@1.0.0` (`wit/chat.wit`,
// the model reagents' own file) that answers at once. `describe` answers
// what it can do (and a window for any named model); `chat` emits a few
// `text.delta` events, `usage` and `stop` on its run's stream, and answers
// one text block. It reads no credential. A `chat` whose last user
// message's text is a JSON object naming `bench_fetch`, whole or after a
// display name, first sends that one request through `cyfr:host/http`,
// before its first delta, and declines unless it is answered 200; any
// other `chat` sends nothing. See ../README.md for the rebuild.

wit_bindgen::generate!({ path: "wit", world: "model-reagent", generate_all });

use cyfr::host::http::{self, Method, Request as HttpRequest};
use cyfr::host::types::Error;
use cyfr::host::events;
use exports::model::chat::chat::{
    AnswerBlock, Block, DeclineKind, Declined, Description, Guest, Message, Model, ModelLimits,
    Request, Response, Role, StopReason, Usage,
};
use wit_bindgen::StreamResult;

use serde_json::{json, Value};

const CONTEXT_WINDOW: u64 = 1_000_000;
const MAX_TOKENS: u64 = 1024;
const DELTAS: [&str; 4] = ["The stub ", "answers ", "at ", "once."];

struct Stub;

impl Guest for Stub {
    async fn chat(request: Request) -> Result<Response, Declined> {
        if let Some(fetch) = bench_fetch(&request.messages) {
            fetched(fetch).await?;
        }

        for text in DELTAS {
            emit(json!({"type": "text.delta", "text": text})).await;
        }

        let output = DELTAS.len() as u64;
        emit(json!({"type": "usage", "usage": {"input_tokens": 1, "output_tokens": output}})).await;
        emit(json!({"type": "stop", "stop_reason": "end_turn"})).await;

        Ok(Response {
            model: "step-stub".to_string(),
            content: vec![AnswerBlock::Text(DELTAS.concat())],
            stop_reason: StopReason::EndTurn,
            usage: Usage {
                input_tokens: 1,
                output_tokens: output,
                cache_read_tokens: 0,
                cache_write_tokens: 0,
            },
        })
    }

    async fn describe(model: Option<String>) -> Result<Description, Declined> {
        Ok(Description {
            provider: "step-stub".to_string(),
            tools: true,
            provider_tools: Vec::new(),
            media_types: Vec::new(),
            streaming: true,
            default_max_tokens: Some(MAX_TOKENS),
            options: None,
            model: model.map(|id| ModelLimits {
                id,
                context_window: CONTEXT_WINDOW,
                max_output_tokens: Some(MAX_TOKENS),
                max_input_tokens: None,
            }),
        })
    }

    async fn models() -> Result<Vec<Model>, Declined> {
        Ok(vec![Model {
            id: "step-stub".to_string(),
            name: "Step stub".to_string(),
            context_window: None,
            max_output_tokens: None,
        }])
    }
}

export!(Stub);

/// The bench's request: `bench_fetch` of the last user message, when that
/// message's text is a JSON object naming it, either whole or after the
/// display name and ": " the turn loop writes before a line where several
/// people talk (split at the first ": ", since a display name holds none).
/// A person's words, or a chat with no messages, name none.
fn bench_fetch(messages: &[Message]) -> Option<Value> {
    let last = messages.iter().rev().find(|m| m.role == Role::User)?;
    let text = text_of(&last.content);

    named_fetch(&text).or_else(|| text.split_once(": ").and_then(|(_name, line)| named_fetch(line)))
}

fn named_fetch(text: &str) -> Option<Value> {
    match serde_json::from_str::<Value>(text) {
        Ok(Value::Object(fields)) => fields.get("bench_fetch").cloned(),
        _ => None,
    }
}

fn text_of(content: &[Block]) -> String {
    content
        .iter()
        .filter_map(|block| match block {
            Block::Text(text) => Some(text.as_str()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// Sends the bench's request, `{method, url, connection}`, and reads its
/// body to the end; anything but a 200 answered whole is the chat's
/// `declined`, so a bench step never measures a request that did not
/// happen.
async fn fetched(fetch: Value) -> Result<(), Declined> {
    let method = match fetch.get("method").and_then(Value::as_str) {
        Some("GET") | None => Method::Get,
        Some("POST") => Method::Post,
        Some(other) => return Err(declined(DeclineKind::InvalidRequest, format!("the bench sends GET or POST, not {other}"))),
    };
    let url = fetch.get("url").and_then(Value::as_str).unwrap_or_default().to_string();
    let connection = fetch.get("connection").and_then(Value::as_str).map(str::to_string);

    let request = HttpRequest { method, url, headers: Vec::new(), body: Vec::new(), connection };
    let response = http::send(request).await.map_err(host_declined)?;
    let mut body = response.body;

    loop {
        let (result, _bytes) = body.read(Vec::with_capacity(65_536)).await;
        if matches!(result, StreamResult::Dropped | StreamResult::Cancelled) {
            break;
        }
    }

    drop(body);
    response.end.await.map_err(host_declined)?;

    match response.status {
        200 => Ok(()),
        status => Err(declined(DeclineKind::ProviderError, format!("the bench request was answered {status}, not 200"))),
    }
}

/// CYFR's error on the bench's request, as the chat's `declined`: the
/// stub's answer, never its run's error.
fn host_declined(error: Error) -> Declined {
    let message = match error {
        Error::Refused(refusal) | Error::Failed(refusal) => refusal.message,
        Error::Uncertain(operation) => format!("the bench request's answer was lost: {operation}"),
    };
    declined(DeclineKind::ProviderError, message)
}

fn declined(kind: DeclineKind, message: String) -> Declined {
    Declined { kind, message, provider: None }
}

// A refused event is dropped: the answer still returns.
async fn emit(event: Value) {
    let _ = events::emit(event.to_string()).await;
}
