// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// chat-fixture: a reagent exporting `model:chat/chat@1.0.0` (`wit/chat.wit`,
// the model reagents' own file) whose `chat` plays the script its request
// carries and reports what it was given. It decides nothing: the events,
// the answer, a decline, a trap, a wait and the one request a step may make
// on its connection are all the script's. See ../README.md for the script
// and the rebuild.

wit_bindgen::generate!({ path: "wit", world: "model-reagent", generate_all });

use cyfr::host::http::{self, Method, Request as HttpRequest};
use cyfr::host::types::{Error, Refusal};
use cyfr::host::{clock, events, secrets};
use exports::model::chat::chat::{
    AnswerBlock, Block, DeclineKind, Declined, Description, Guest, Message, Model, ModelLimits,
    OptionValue, Request, Response, Role, StopReason, ToolCall, Usage,
};
use wit_bindgen::StreamResult;

use serde_json::{json, Map, Value};

const NAME: &str = "chat-fixture";
const KEY_FIELD: &str = "FIXTURE_API_KEY";
// The need a step's attached request names: CYFR attaches the key bound to
// it, and the fixture never holds that key.
const CONNECTION: &str = "api_key";
const CONTEXT_WINDOW: u64 = 1_000_000;
const MAX_OUTPUT_TOKENS: u64 = 4096;
const FENCE_OPEN: &str = "```chat-fixture";
const FENCE_CLOSE: &str = "```";
const KEY_OPEN: &str = "{{key";
const KEY_CLOSE: &str = "}}";

struct Fixture;

impl Guest for Fixture {
    async fn chat(request: Request) -> Result<Response, Declined> {
        let received = write_request(&request);
        let (index, step) = step(&request.messages).map_err(invalid)?;

        // A step that names an attached request plays in attach mode: the
        // request goes out on the connection first, CYFR attaches the key,
        // and the fixture reads no key at all, so its key words play as
        // nothing. A step without one reads the bound key, as a disclosed
        // key is read.
        let (key, attached) = match step.get("attached_request") {
            Some(request) => (String::new(), Some(attach(request).await?)),
            None => match secrets::get(KEY_FIELD.to_string()).await {
                Ok(key) => (key, None),
                Err(error) => {
                    return Err(declined(
                        DeclineKind::SecretDenied,
                        format!("{KEY_FIELD} was not read: {}", sentence(&error)),
                    ))
                }
            },
        };

        let mut emitted = Vec::new();
        for item in step.get("emit").and_then(Value::as_array).cloned().unwrap_or_default() {
            emitted.push(play(&item, &key).await);
        }

        if let Some(ms) = step.get("sleep_ms").and_then(Value::as_u64) {
            let _ = clock::sleep(ms).await;
        }

        if step.get("then").and_then(Value::as_str) == Some("trap") {
            core::arch::wasm32::unreachable();
        }

        let mut report = json!({"step": index, "received": received, "emitted": emitted});
        if let Some(answer) = attached {
            report["attached"] = answer;
        }

        // The report goes on the stream as the step's last event, unless
        // the step asks for it as its answer's text: a step whose events
        // used up the run's emit budget could not emit it.
        if step.get("report").and_then(Value::as_str) == Some("answer") {
            return Ok(answer_text(report.to_string()));
        }

        report["type"] = json!("fixture.report");
        let _ = events::emit(report.to_string()).await;

        if let Some(decline) = step.get("decline") {
            return Err(read_declined(&expand(decline, &key)).map_err(invalid)?);
        }

        read_response(&expand(step.get("answer").unwrap_or(&Value::Null), &key)).map_err(invalid)
    }

    async fn describe(model: Option<String>) -> Result<Description, Declined> {
        Ok(Description {
            provider: NAME.to_string(),
            tools: true,
            provider_tools: Vec::new(),
            media_types: Vec::new(),
            streaming: true,
            default_max_tokens: Some(1024),
            options: None,
            model: model.map(|id| ModelLimits {
                id,
                context_window: CONTEXT_WINDOW,
                max_output_tokens: Some(MAX_OUTPUT_TOKENS),
                max_input_tokens: None,
            }),
        })
    }

    async fn models() -> Result<Vec<Model>, Declined> {
        Ok(vec![Model {
            id: NAME.to_string(),
            name: "Chat fixture".to_string(),
            context_window: None,
            max_output_tokens: None,
        }])
    }
}

export!(Fixture);

// ---------------------------------------------------------------------------
// The script
// ---------------------------------------------------------------------------

// The step this call plays: the script is the last fenced block of the last
// user message that carries one, and the step is chosen by how many
// assistant messages follow that message, so every `chat` of a turn plays
// the next step with nothing kept between calls. A request with no script
// plays the greeting.
fn step(messages: &[Message]) -> Result<(usize, Value), String> {
    let mut found: Option<(usize, String)> = None;

    for (at, message) in messages.iter().enumerate() {
        if message.role == Role::User {
            if let Some(script) = fenced(&text_of(&message.content)) {
                found = Some((at, script));
            }
        }
    }

    let Some((at, script)) = found else {
        return Ok((0, greeting()));
    };

    let script: Value =
        serde_json::from_str(&script).map_err(|e| format!("the script is not JSON: {e}"))?;

    let index = messages[at + 1..].iter().filter(|m| m.role == Role::Assistant).count();

    script
        .get("steps")
        .and_then(Value::as_array)
        .and_then(|steps| steps.get(index))
        .cloned()
        .map(|step| (index, step))
        .ok_or_else(|| format!("the script has no step {index}"))
}

fn greeting() -> Value {
    let usage = json!({"input_tokens": 1, "output_tokens": 2});

    json!({
        "emit": [
            {"type": "text.delta", "text": "The fixture "},
            {"type": "text.delta", "text": "answers."},
            {"type": "usage", "usage": usage},
            {"type": "stop", "stop_reason": "end_turn"}
        ],
        "answer": {
            "model": NAME,
            "content": [{"text": "The fixture answers."}],
            "stop-reason": "end-turn",
            "usage": {"input-tokens": 1, "output-tokens": 2, "cache-read-tokens": 0, "cache-write-tokens": 0}
        }
    })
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

// The last fenced script of a message's text: a turn that left the model
// nothing to read is followed by the person's next line in the same `user`
// message, and the newer script is the one to play.
fn fenced(text: &str) -> Option<String> {
    let open = text.rfind(FENCE_OPEN)? + FENCE_OPEN.len();
    let close = text[open..].find(FENCE_CLOSE)? + open;
    Some(text[open..close].to_string())
}

// A step's attached request, `{method, url, headers, body, connection}`,
// sent on the connection (a script that names its own `connection` keeps
// it), its body read to the end, and CYFR's answer as it came:
// `{status, headers, body}`. CYFR's error on it ends the step as the chat's
// `declined`, `provider-error` with CYFR's sentence and, as its provider's
// account, the error's JSON form; nothing is emitted.
async fn attach(request: &Value) -> Result<Value, Declined> {
    let fields = request.as_object().ok_or_else(|| invalid("the attached request is not an object".into()))?;
    let text = |key: &str| fields.get(key).and_then(Value::as_str).unwrap_or_default().to_string();

    let method = match text("method").as_str() {
        "GET" => Method::Get,
        "POST" => Method::Post,
        "PUT" => Method::Put,
        other => return Err(invalid(format!("the attached request's method {other:?} is not GET, POST or PUT"))),
    };

    let headers = fields
        .get("headers")
        .and_then(Value::as_object)
        .map(|headers| {
            headers
                .iter()
                .map(|(name, value)| (name.clone(), value.as_str().unwrap_or_default().to_string()))
                .collect()
        })
        .unwrap_or_default();

    let connection = fields.get("connection").and_then(Value::as_str).unwrap_or(CONNECTION).to_string();

    let request = HttpRequest {
        method,
        url: text("url"),
        headers,
        body: text("body").into_bytes(),
        connection: Some(connection),
    };

    let response = http::send(request).await.map_err(attach_declined)?;
    let mut stream = response.body;
    let mut body = Vec::new();

    loop {
        let (result, bytes) = stream.read(Vec::with_capacity(65_536)).await;
        body.extend(bytes);
        if matches!(result, StreamResult::Dropped | StreamResult::Cancelled) {
            break;
        }
    }

    drop(stream);
    response.end.await.map_err(attach_declined)?;

    let headers: Vec<Value> = response.headers.into_iter().map(|(name, value)| json!([name, value])).collect();

    Ok(json!({
        "status": response.status,
        "headers": headers,
        "body": String::from_utf8_lossy(&body)
    }))
}

fn attach_declined(error: Error) -> Declined {
    Declined {
        kind: DeclineKind::ProviderError,
        message: sentence(&error),
        provider: Some(write_error(&error).to_string()),
    }
}

// One item of a step's `emit`: an event, emitted as it stands and reported
// with CYFR's answer, `"ok"` or `{"err": error}`; or
// `{"$repeat": n, "event": {...}}`, the event emitted n times and reported
// as counts with the first refusal.
async fn play(item: &Value, key: &str) -> Value {
    let Some(times) = item.get("$repeat").and_then(Value::as_u64) else {
        return write_emitted(&events::emit(expand(item, key).to_string()).await);
    };

    let event = expand(item.get("event").unwrap_or(&Value::Null), key).to_string();
    let (mut accepted, mut refused, mut first_refusal) = (0u64, 0u64, Value::Null);

    for _ in 0..times {
        match events::emit(event.clone()).await {
            Ok(()) => accepted += 1,
            Err(error) => {
                refused += 1;
                if first_refusal.is_null() {
                    first_refusal = write_error(&error);
                }
            }
        }
    }

    json!({"repeat": times, "accepted": accepted, "refused": refused, "first_refusal": first_refusal})
}

// A script value as it is played: `{{key}}` in a string is the bound key and
// `{{key:a:b}}` its bytes a..b (either bound may be left out), so a script
// names the key without holding it; `{"$fill": text, "bytes": n}` is `text`
// repeated to n bytes.
fn expand(value: &Value, key: &str) -> Value {
    match value {
        Value::String(text) => Value::String(expand_text(text, key)),
        Value::Array(items) => Value::Array(items.iter().map(|v| expand(v, key)).collect()),
        Value::Object(fields) => match (fields.get("$fill"), fields.get("bytes")) {
            (Some(Value::String(text)), Some(Value::Number(bytes))) if !text.is_empty() => {
                let bytes = bytes.as_u64().unwrap_or(0) as usize;
                let mut filled = text.repeat(bytes / text.len() + 1);
                let mut cut = bytes.min(filled.len());

                while !filled.is_char_boundary(cut) {
                    cut -= 1;
                }

                filled.truncate(cut);
                Value::String(filled)
            }
            _ => Value::Object(fields.iter().map(|(k, v)| (k.clone(), expand(v, key))).collect()),
        },
        other => other.clone(),
    }
}

fn expand_text(text: &str, key: &str) -> String {
    let mut out = String::new();
    let mut rest = text;

    while let Some(start) = rest.find(KEY_OPEN) {
        let after = &rest[start + KEY_OPEN.len()..];

        let Some(end) = after.find(KEY_CLOSE) else { break };
        out.push_str(&rest[..start]);
        out.push_str(slice(key, &after[..end]));
        rest = &after[end + KEY_CLOSE.len()..];
    }

    out.push_str(rest);
    out
}

fn slice<'a>(key: &'a str, range: &str) -> &'a str {
    let mut bounds = range.split(':').skip(1).map(|bound| bound.parse::<usize>().ok());
    let from = bounds.next().flatten().unwrap_or(0).min(key.len());
    let to = bounds.next().flatten().unwrap_or(key.len()).min(key.len());
    key.get(from..to).unwrap_or("")
}

fn answer_text(text: String) -> Response {
    Response {
        model: NAME.to_string(),
        content: vec![AnswerBlock::Text(text)],
        stop_reason: StopReason::EndTurn,
        usage: Usage { input_tokens: 0, output_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0 },
    }
}

fn declined(kind: DeclineKind, message: String) -> Declined {
    Declined { kind, message, provider: None }
}

fn invalid(message: String) -> Declined {
    declined(DeclineKind::InvalidRequest, message)
}

fn sentence(error: &Error) -> String {
    match error {
        Error::Refused(refusal) | Error::Failed(refusal) => refusal.message.clone(),
        Error::Uncertain(operation) => format!("the answer to {operation} was lost"),
    }
}

// ---------------------------------------------------------------------------
// The JSON form (contracts/vectors/json_form.json): the script's answer and
// decline are read in it, and the request and CYFR's errors written in it.
// ---------------------------------------------------------------------------

type Form<T> = Result<T, String>;

fn members<'a>(value: &'a Value, at: &str, known: &[&str]) -> Form<&'a Map<String, Value>> {
    let map = value.as_object().ok_or(format!("{at} is not an object"))?;
    match map.keys().find(|k| !known.contains(&k.as_str())) {
        Some(unknown) => Err(format!("{at}.{unknown} is not a member")),
        None => Ok(map),
    }
}

fn string(map: &Map<String, Value>, key: &str, at: &str) -> Form<String> {
    map.get(key).and_then(Value::as_str).map(str::to_string).ok_or(format!("{at}.{key} is not a string"))
}

fn unsigned(map: &Map<String, Value>, key: &str, at: &str) -> Form<u64> {
    map.get(key).and_then(Value::as_u64).ok_or(format!("{at}.{key} is not a u64"))
}

fn optional_string(map: &Map<String, Value>, key: &str, at: &str) -> Form<Option<String>> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) => Ok(Some(text.clone())),
        Some(_) => Err(format!("{at}.{key} is not a string or null")),
    }
}

fn read_response(value: &Value) -> Form<Response> {
    let at = "the answer";
    let map = members(value, at, &["model", "content", "stop-reason", "usage"])?;

    let content = map
        .get("content")
        .and_then(Value::as_array)
        .ok_or(format!("{at}.content is not a list"))?
        .iter()
        .enumerate()
        .map(|(i, block)| read_answer_block(block, &format!("{at}.content[{i}]")))
        .collect::<Form<Vec<_>>>()?;

    let stop_reason = match map.get("stop-reason").and_then(Value::as_str) {
        Some("end-turn") => StopReason::EndTurn,
        Some("tool-call") => StopReason::ToolCall,
        Some("max-tokens") => StopReason::MaxTokens,
        Some("content-filter") => StopReason::ContentFilter,
        Some("other") => StopReason::Other,
        _ => return Err(format!("{at}.stop-reason is not a stop reason")),
    };

    let usage_at = format!("{at}.usage");
    let usage = members(
        map.get("usage").unwrap_or(&Value::Null),
        &usage_at,
        &["input-tokens", "output-tokens", "cache-read-tokens", "cache-write-tokens"],
    )?;

    Ok(Response {
        model: string(map, "model", at)?,
        content,
        stop_reason,
        usage: Usage {
            input_tokens: unsigned(usage, "input-tokens", &usage_at)?,
            output_tokens: unsigned(usage, "output-tokens", &usage_at)?,
            cache_read_tokens: unsigned(usage, "cache-read-tokens", &usage_at)?,
            cache_write_tokens: unsigned(usage, "cache-write-tokens", &usage_at)?,
        },
    })
}

fn read_answer_block(value: &Value, at: &str) -> Form<AnswerBlock> {
    let map = value.as_object().filter(|m| m.len() == 1).ok_or(format!("{at} is not one case"))?;

    match map.iter().next() {
        Some((case, Value::String(text))) if case == "text" => Ok(AnswerBlock::Text(text.clone())),
        Some((case, call)) if case == "tool-call" => {
            let at = format!("{at}.tool-call");
            let call = members(call, &at, &["id", "name", "arguments", "provider-data"])?;

            Ok(AnswerBlock::ToolCall(ToolCall {
                id: string(call, "id", &at)?,
                name: string(call, "name", &at)?,
                arguments: string(call, "arguments", &at)?,
                provider_data: optional_string(call, "provider-data", &at)?,
            }))
        }
        _ => Err(format!("{at} is not a text or a tool-call")),
    }
}

fn read_declined(value: &Value) -> Form<Declined> {
    let at = "the decline";
    let map = members(value, at, &["kind", "message", "provider"])?;

    let kind = match map.get("kind").and_then(Value::as_str) {
        Some("invalid-request") => DeclineKind::InvalidRequest,
        Some("secret-denied") => DeclineKind::SecretDenied,
        Some("authentication") => DeclineKind::Authentication,
        Some("rate-limited") => DeclineKind::RateLimited,
        Some("overloaded") => DeclineKind::Overloaded,
        Some("provider-error") => DeclineKind::ProviderError,
        Some("incomplete-stream") => DeclineKind::IncompleteStream,
        Some("unknown-model") => DeclineKind::UnknownModel,
        _ => return Err(format!("{at}.kind is not a decline kind")),
    };

    Ok(Declined { kind, message: string(map, "message", at)?, provider: optional_string(map, "provider", at)? })
}

fn write_request(request: &Request) -> Value {
    json!({
        "model": request.model,
        "system": request.system,
        "messages": request.messages.iter().map(write_message).collect::<Vec<_>>(),
        "tools": request.tools.as_ref().map(|tools| {
            tools
                .iter()
                .map(|tool| json!({"name": tool.name, "description": tool.description, "parameters": tool.parameters}))
                .collect::<Vec<_>>()
        }),
        "provider-tools": request.provider_tools,
        "max-tokens": request.max_tokens,
        "temperature": request.temperature,
        "options": request.options.as_ref().map(|options| {
            options
                .iter()
                .map(|setting| {
                    let value = match &setting.value {
                        OptionValue::String(text) => json!({"string": text}),
                        OptionValue::Integer(n) => json!({"integer": n}),
                        OptionValue::Boolean(b) => json!({"boolean": b}),
                    };
                    json!({"name": setting.name, "value": value})
                })
                .collect::<Vec<_>>()
        }),
    })
}

fn write_message(message: &Message) -> Value {
    let role = match message.role {
        Role::User => "user",
        Role::Assistant => "assistant",
        Role::Tool => "tool",
    };

    let content: Vec<Value> = message
        .content
        .iter()
        .map(|block| match block {
            Block::Text(text) => json!({"text": text}),
            Block::Image(image) => json!({"image": {"media-type": image.media_type, "data": image.data}}),
            Block::Document(document) => json!({"document": {
                "media-type": document.media_type,
                "data": document.data,
                "filename": document.filename
            }}),
            Block::ToolCall(call) => json!({"tool-call": {
                "id": call.id,
                "name": call.name,
                "arguments": call.arguments,
                "provider-data": call.provider_data
            }}),
            Block::ToolResult(result) => json!({"tool-result": {
                "tool-call-id": result.tool_call_id,
                "name": result.name,
                "content": result.content,
                "is-error": result.is_error
            }}),
        })
        .collect();

    json!({"role": role, "content": content})
}

// CYFR's answer to an emit, as `result<_, error>`'s JSON form.
fn write_emitted(answer: &Result<(), Error>) -> Value {
    match answer {
        Ok(()) => json!("ok"),
        Err(error) => json!({"err": write_error(error)}),
    }
}

fn write_error(error: &Error) -> Value {
    let refusal = |r: &Refusal| json!({"kind": r.kind, "message": r.message, "remediation": r.remediation});

    match error {
        Error::Refused(r) => json!({"refused": refusal(r)}),
        Error::Failed(r) => json!({"failed": refusal(r)}),
        Error::Uncertain(operation) => json!({"uncertain": operation}),
    }
}
