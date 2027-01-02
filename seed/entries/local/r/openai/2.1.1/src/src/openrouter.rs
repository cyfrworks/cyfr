// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! OpenRouter's Chat Completions API: the request a chat becomes, the
//! stream read back into the answer, and the model listing, which also
//! gives a model's limits.

use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::chat::{self, declined, status_kind, Chat, Message, Part};
use crate::cyfr::host::http::{Method, Request as HttpRequest};
use crate::exports::model::chat::chat::{
    AnswerBlock, DeclineKind, Declined, Model, ModelLimits, Response, Role, StopReason, ToolCall,
    Usage,
};
use crate::host::Host;
use crate::ids;
use crate::stream::{self, Assemble, Deltas, Frame};

pub const NAME: &str = "openrouter";

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

/// Whether `model` keeps to the grammar of OpenRouter's model ids
/// (`ids::valid`, with the `/`, `:` and `~` its ids use).
pub fn model_id(model: &str) -> bool {
    ids::valid(model, &['/', ':', '~'])
}

/// A model's limits, as the model listing reports them, asked on the
/// connection. A model the listing does not hold is unknown.
pub async fn limits<H: Host>(host: &H, model: &str) -> Result<ModelLimits, Declined> {
    let listing = chat::get_json(host, models_url(&chat::base_url(host)?)).await?;
    let found = models(&listing)
        .into_iter()
        .find(|m| m.id == model)
        .ok_or_else(|| chat::unknown_model(model))?;
    let context_window = found.context_window.ok_or_else(|| {
        declined(
            DeclineKind::ProviderError,
            format!("the provider's listing names no context window for '{model}'"),
        )
    })?;
    Ok(ModelLimits {
        id: found.id,
        context_window,
        max_output_tokens: found.max_output_tokens,
        max_input_tokens: None,
    })
}

/// The model listing's address, which `describe` of a model reads too.
pub fn models_url(base: &str) -> String {
    format!("{base}/models")
}

/// The listing as the interface's models, with the limits it reports.
pub fn models(listing: &Value) -> Vec<Model> {
    listing
        .get("data")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| {
            let id = m.get("id").and_then(Value::as_str)?;
            let positive = |v: Option<&Value>| v.and_then(Value::as_u64).filter(|n| *n > 0);
            Some(Model {
                id: id.to_string(),
                name: m.get("name").and_then(Value::as_str).unwrap_or(id).to_string(),
                context_window: positive(m.get("context_length")),
                max_output_tokens: positive(
                    m.get("top_provider").and_then(|p| p.get("max_completion_tokens")),
                ),
            })
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Chat
// ---------------------------------------------------------------------------

/// The streamed Chat Completions request a chat becomes, usage included.
pub fn chat_request(base: &str, chat: &Chat) -> HttpRequest {
    let mut body = build_body(chat);
    body["stream"] = json!(true);
    body["stream_options"] = json!({"include_usage": true});
    chat::request(Method::Post, format!("{base}/chat/completions"), body.to_string().into_bytes())
}

/// The Chat Completions body for a chat.
pub fn build_body(chat: &Chat) -> Value {
    let mut messages: Vec<Value> = Vec::new();
    if let Some(system) = &chat.system {
        messages.push(json!({"role": "system", "content": system}));
    }
    for message in &chat.messages {
        to_messages(message, &mut messages);
    }

    let mut body = json!({"model": chat.model, "messages": messages});

    let tools: Vec<Value> = chat
        .tools
        .iter()
        .map(|t| {
            json!({
                "type": "function",
                "function": {
                    "name": t.name,
                    "description": t.description,
                    "parameters": t.parameters,
                    // OpenRouter may ask a provider that makes a tool strict
                    // where nothing is said of it: every member is then required.
                    "strict": false
                }
            })
        })
        .collect();
    if !tools.is_empty() {
        body["tools"] = json!(tools);
    }
    if chat.provider_tools.iter().any(|t| t == "web_search") {
        body["plugins"] = json!([{"id": "web"}]);
    }

    body["max_tokens"] = json!(chat.max_tokens);
    if let Some(temperature) = chat.temperature {
        body["temperature"] = json!(temperature);
    }

    body
}

fn to_messages(message: &Message, messages: &mut Vec<Value>) {
    match message.role {
        Role::User => {
            let parts: Vec<Value> = message
                .content
                .iter()
                .filter_map(|part| match part {
                    Part::Text(text) => Some(json!({"type": "text", "text": text})),
                    Part::Image { media_type, data } => Some(json!({
                        "type": "image_url",
                        "image_url": {"url": format!("data:{media_type};base64,{data}")}
                    })),
                    Part::Document {
                        media_type,
                        data,
                        filename,
                    } => Some(json!({
                        "type": "file",
                        "file": {
                            "filename": filename.as_deref().unwrap_or("attachment"),
                            "file_data": format!("data:{media_type};base64,{data}")
                        }
                    })),
                    _ => None,
                })
                .collect();
            messages.push(json!({"role": "user", "content": parts}));
        }
        Role::Assistant => {
            let text: String = message
                .content
                .iter()
                .filter_map(|part| match part {
                    Part::Text(text) => Some(text.as_str()),
                    _ => None,
                })
                .collect();
            let calls: Vec<Value> = message
                .content
                .iter()
                .filter_map(|part| match part {
                    Part::ToolCall {
                        id,
                        name,
                        arguments,
                        ..
                    } => Some(json!({
                        "id": id,
                        "type": "function",
                        "function": {"name": name, "arguments": arguments.to_string()}
                    })),
                    _ => None,
                })
                .collect();
            let mut entry = json!({"role": "assistant", "content": text});
            if !calls.is_empty() {
                entry["tool_calls"] = json!(calls);
            }
            messages.push(entry);
        }
        Role::Tool => {
            for part in &message.content {
                if let Part::ToolResult {
                    tool_call_id,
                    content,
                    ..
                } = part
                {
                    messages.push(json!({
                        "role": "tool",
                        "tool_call_id": tool_call_id,
                        "content": content
                    }));
                }
            }
        }
    }
}

/// One streamed tool call: its id and name from the fragment that started
/// it, its arguments joined across the fragments that continue it.
struct Call {
    id: String,
    name: String,
    arguments: String,
}

/// A Chat Completions response rebuilt from its streamed chunks, pushing
/// the stream's events as it goes. Tool calls are kept in the order they
/// start and numbered so; the stream's own index only says which open call
/// a fragment continues. A fragment with an id continues the open call
/// that has it, or else starts a call of its own, ending the call open at
/// its index; a fragment without an id continues the call open at its
/// index. Every call still open ends when the choice finishes. The stream
/// is whole once the choice has its `finish_reason` and `[DONE]` closes
/// the stream.
#[derive(Default)]
pub struct Assembly {
    model: Option<Value>,
    text: String,
    calls: Vec<Call>,
    // A stream index to the position of the call open at it.
    open: BTreeMap<u64, usize>,
    finish_reason: Option<Value>,
    usage: Option<Value>,
    done: bool,
    error: Option<Value>,
}

impl Assemble for Assembly {
    async fn apply<H: Host>(&mut self, frame: &Frame, deltas: &mut Deltas<'_, H>) {
        if let Some(error) = stream::named_error(frame) {
            self.error = Some(error);
            return;
        }
        if frame.data == "[DONE]" {
            self.done = true;
            return;
        }
        let Ok(data) = serde_json::from_str::<Value>(&frame.data) else {
            return;
        };
        if let Some(error) = chat::error_of(&data) {
            self.error = Some(error.clone());
            return;
        }

        if let Some(model) = data.get("model") {
            self.model = Some(model.clone());
        }
        if let Some(usage) = data.get("usage").filter(|u| u.is_object()) {
            self.usage = Some(usage.clone());
        }

        let Some(choice) = data.get("choices").and_then(|c| c.get(0)) else {
            return;
        };
        let delta = &choice["delta"];

        if let Some(text) = delta.get("content").and_then(Value::as_str) {
            self.text.push_str(text);
            deltas.text(text).await;
        }
        for fragment in delta["tool_calls"].as_array().into_iter().flatten() {
            self.call_fragment(fragment, deltas).await;
        }

        if let Some(reason) = choice.get("finish_reason").filter(|r| !r.is_null()) {
            self.finish_reason = Some(reason.clone());
            self.end_calls(deltas).await;
        }
    }
}

impl Assembly {
    async fn call_fragment<H: Host>(&mut self, fragment: &Value, deltas: &mut Deltas<'_, H>) {
        let index = fragment["index"].as_u64().unwrap_or(0);
        let function = &fragment["function"];
        let id = fragment["id"].as_str().filter(|id| !id.is_empty());

        let continued = match id {
            Some(id) => self
                .open
                .values()
                .copied()
                .find(|position| self.calls[*position].id == id),
            None => self.open.get(&index).copied(),
        };
        let position = match continued {
            Some(position) => position,
            None => {
                if let Some(replaced) = self.open.remove(&index) {
                    deltas.event(stream::tool_call_end(replaced as u64)).await;
                }
                let call = Call {
                    id: id.unwrap_or("").to_string(),
                    name: function["name"].as_str().unwrap_or("").to_string(),
                    arguments: String::new(),
                };
                let position = self.calls.len();
                deltas
                    .event(stream::tool_call_start(position as u64, &call.id, &call.name))
                    .await;
                self.calls.push(call);
                self.open.insert(index, position);
                position
            }
        };

        if let Some(arguments) = function.get("arguments").and_then(Value::as_str) {
            self.calls[position].arguments.push_str(arguments);
            if !arguments.is_empty() {
                deltas.arguments(position as u64, arguments).await;
            }
        }
    }

    /// End every call still open, in the order they started.
    async fn end_calls<H: Host>(&mut self, deltas: &mut Deltas<'_, H>) {
        let mut open: Vec<usize> = std::mem::take(&mut self.open).into_values().collect();
        open.sort_unstable();
        for position in open {
            deltas.event(stream::tool_call_end(position as u64)).await;
        }
    }

    /// The whole response, as Chat Completions answers it without a stream.
    fn response(&self) -> Value {
        let mut message = json!({"role": "assistant", "content": self.text});
        if !self.calls.is_empty() {
            message["tool_calls"] = self
                .calls
                .iter()
                .map(|call| {
                    json!({
                        "id": call.id,
                        "type": "function",
                        "function": {"name": call.name, "arguments": call.arguments}
                    })
                })
                .collect();
        }

        let mut data = json!({
            "choices": [{
                "message": message,
                "finish_reason": self.finish_reason.clone().unwrap_or(Value::Null)
            }]
        });
        if let Some(model) = &self.model {
            data["model"] = model.clone();
        }
        if let Some(usage) = &self.usage {
            data["usage"] = usage.clone();
        }
        data
    }
}

/// The answer a stream read to its end came to: the failure it reported,
/// `incomplete-stream` when the choice did not finish or `[DONE]` did not
/// close the stream, or the response.
pub fn finish(assembly: Assembly, requested_model: &str) -> Result<Response, Declined> {
    if let Some(error) = &assembly.error {
        return Err(stream_refusal(error));
    }
    if assembly.finish_reason.is_none() || !assembly.done {
        return Err(declined(
            DeclineKind::IncompleteStream,
            "the stream ended before the provider finished its choice and closed the stream",
        ));
    }
    Ok(normalize(&assembly.response(), requested_model))
}

/// An error chunk in the stream, its kind read from its code when the code
/// is an HTTP status.
fn stream_refusal(error: &Value) -> Declined {
    let status = error
        .get("code")
        .and_then(Value::as_u64)
        .filter(|code| (400..600).contains(code))
        .unwrap_or(502);
    chat::reported(status_kind(status as u16), error)
}

/// A Chat Completions response as the interface's response.
pub fn normalize(data: &Value, requested_model: &str) -> Response {
    let choice = data
        .get("choices")
        .and_then(Value::as_array)
        .and_then(|c| c.first());
    let message = choice.and_then(|c| c.get("message"));
    let mut content: Vec<AnswerBlock> = Vec::new();

    if let Some(text) = message
        .and_then(|m| m.get("content"))
        .and_then(Value::as_str)
    {
        if !text.is_empty() {
            content.push(AnswerBlock::Text(text.to_string()));
        }
    }

    let mut tool_calls = 0;
    for call in message
        .and_then(|m| m.get("tool_calls"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        tool_calls += 1;
        let function = call.get("function").cloned().unwrap_or(json!({}));
        content.push(AnswerBlock::ToolCall(ToolCall {
            id: call.get("id").and_then(Value::as_str).unwrap_or("").to_string(),
            name: function.get("name").and_then(Value::as_str).unwrap_or("").to_string(),
            arguments: chat::arguments(function.get("arguments")),
            provider_data: None,
        }));
    }

    let stop_reason = match choice
        .and_then(|c| c.get("finish_reason"))
        .and_then(Value::as_str)
    {
        Some("tool_calls") => StopReason::ToolCall,
        Some("stop") if tool_calls > 0 => StopReason::ToolCall,
        Some("stop") => StopReason::EndTurn,
        Some("length") => StopReason::MaxTokens,
        Some("content_filter") => StopReason::ContentFilter,
        _ => StopReason::Other,
    };

    let usage = data.get("usage").cloned().unwrap_or(json!({}));
    let count = |key: &str| usage.get(key).and_then(Value::as_u64).unwrap_or(0);
    let cache_read = usage
        .get("prompt_tokens_details")
        .and_then(|d| d.get("cached_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);

    Response {
        model: data
            .get("model")
            .and_then(Value::as_str)
            .unwrap_or(requested_model)
            .to_string(),
        content,
        stop_reason,
        usage: Usage {
            input_tokens: count("prompt_tokens"),
            output_tokens: count("completion_tokens"),
            cache_read_tokens: cache_read,
            cache_write_tokens: 0,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::exports::model::chat::chat::Request;
    use crate::form::{self, write_response};
    use crate::testing::{run, Fake, Script};

    fn request(document: Value) -> Request {
        form::request(&document, "request").unwrap()
    }

    fn least(model: &str) -> Request {
        request(json!({"model": model, "messages": [{"role": "user", "content": [{"text": "hi"}]}]}))
    }

    fn chunk(choice: Value) -> String {
        let data = json!({"id": "gen-1", "model": "vendor/model-x", "choices": [choice]});
        format!("data: {data}\n\n")
    }

    /// The answer a transcript comes to, and the events on the stream.
    fn streamed(transcript: &str) -> (Result<Response, Declined>, Vec<Value>) {
        let fake = Fake::new();
        fake.reply(200, Script::whole(transcript));
        let answer = run(&fake, chat::chat(&fake, least("m")));
        (answer, fake.stream())
    }

    fn described(model: &str, listing: Value) -> Result<Value, Declined> {
        let fake = Fake::new();
        fake.reply(200, Script::whole(listing.to_string()));
        let answer = run(&fake, chat::describe(&fake, Some(model.into())));
        assert_eq!(fake.sent.borrow()[0].url, "https://openrouter.ai/api/v1/models");
        answer.map(|d| form::write_description(&d)["model"].clone())
    }

    #[test]
    fn describe_gives_a_model_s_limits_from_the_listing() {
        let listing = json!({"data": [
            {"id": "vendor/model-b", "context_length": 200000,
             "top_provider": {"max_completion_tokens": 8192}},
            {"id": "vendor/model-a", "context_length": 32768,
             "top_provider": {"max_completion_tokens": null}},
            {"id": "vendor/model-c"}
        ]});

        assert_eq!(
            described("vendor/model-b", listing.clone()).unwrap(),
            (json!({"id": "vendor/model-b", "context-window": 200000, "max-output-tokens": 8192, "max-input-tokens": null}))
        );
        assert_eq!(
            described("vendor/model-a", listing.clone()).unwrap(),
            (json!({"id": "vendor/model-a", "context-window": 32768, "max-output-tokens": null, "max-input-tokens": null}))
        );
        assert_eq!(described("vendor/nope", listing.clone()).unwrap_err().kind, DeclineKind::UnknownModel);
        assert_eq!(described("vendor/model-c", listing).unwrap_err().kind, DeclineKind::ProviderError);

        let fake = Fake::new();
        fake.reply(401, Script::whole("{\"error\":\"bad key\"}"));
        let refused = run(&fake, chat::describe(&fake, Some("vendor/model-b".into()))).unwrap_err();
        assert_eq!((refused.kind, refused.message.as_str()), (DeclineKind::Authentication, "bad key"));
    }

    #[test]
    fn a_streamed_answer_emits_its_events_and_assembles_the_same_response() {
        let whole = json!({
            "model": "vendor/model-x",
            "choices": [{
                "finish_reason": "tool_calls",
                "message": {
                    "role": "assistant",
                    "content": "Looking.",
                    "tool_calls": [
                        {"id": "call_9", "type": "function",
                         "function": {"name": "files.read", "arguments": "{\"path\":\"b\"}"}},
                        {"id": "call_10", "type": "function",
                         "function": {"name": "files.list", "arguments": "{}"}}
                    ]
                }
            }],
            "usage": {"prompt_tokens": 40, "completion_tokens": 6,
                      "prompt_tokens_details": {"cached_tokens": 30}}
        });

        let transcript = [
            ": OPENROUTER PROCESSING\n\n".to_string(),
            chunk(json!({"index": 0, "delta": {"role": "assistant", "content": "Look"}, "finish_reason": null})),
            chunk(json!({"index": 0, "delta": {"content": "ing."}, "finish_reason": null})),
            chunk(json!({"index": 0, "delta": {"tool_calls": [
                {"index": 0, "id": "call_9", "type": "function", "function": {"name": "files.read", "arguments": ""}}
            ]}, "finish_reason": null})),
            chunk(json!({"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": "{\"pa"}}]}, "finish_reason": null})),
            chunk(json!({"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": "th\":\"b\"}"}}]}, "finish_reason": null})),
            chunk(json!({"index": 0, "delta": {"tool_calls": [
                {"index": 1, "id": "call_10", "type": "function", "function": {"name": "files.list", "arguments": "{}"}}
            ]}, "finish_reason": null})),
            chunk(json!({"index": 0, "delta": {}, "finish_reason": "tool_calls"})),
            format!("data: {}\n\n", json!({"id": "gen-1", "model": "vendor/model-x", "choices": [],
                "usage": {"prompt_tokens": 40, "completion_tokens": 6, "prompt_tokens_details": {"cached_tokens": 30}}})),
            "data: [DONE]\n\n".to_string(),
        ]
        .concat();

        let (answer, events) = streamed(&transcript);
        assert_eq!(write_response(&answer.unwrap()), write_response(&normalize(&whole, "m")));

        let kinds: Vec<&str> = events.iter().map(|e| e["type"].as_str().unwrap()).collect();
        assert_eq!(
            kinds,
            vec![
                "text.delta", "tool_call.start", "tool_call.delta", "tool_call.start",
                "tool_call.delta", "tool_call.end", "tool_call.end", "usage", "stop"
            ]
        );
        assert_eq!(events[0]["text"], "Looking.");
        assert_eq!(events[1]["id"], "call_9");
        assert_eq!(events[2]["arguments"], "{\"path\":\"b\"}");
        assert_eq!(events[3], json!({"type": "tool_call.start", "index": 1, "id": "call_10", "name": "files.list"}));
        assert_eq!(events[5], json!({"type": "tool_call.end", "index": 0}));
        assert_eq!(events[6], json!({"type": "tool_call.end", "index": 1}));
        assert_eq!(events[7]["usage"]["cache_read_tokens"], 30);
        assert_eq!(events[8]["stop_reason"], "tool_call");
    }

    #[test]
    fn a_stream_without_its_finish_reason_or_done_is_declined_as_incomplete() {
        let text = chunk(json!({"index": 0, "delta": {"content": "Look"}, "finish_reason": null}));
        let finished = chunk(json!({"index": 0, "delta": {}, "finish_reason": "stop"}));
        let usage = format!("data: {}\n\n", json!({"id": "gen-1", "choices": [],
            "usage": {"prompt_tokens": 4, "completion_tokens": 1}}));
        let done = "data: [DONE]\n\n".to_string();

        let whole = [text.clone(), finished.clone(), usage.clone(), done.clone()].concat();
        let answer = write_response(&streamed(&whole).0.unwrap());
        assert_eq!(answer["content"][0]["text"], "Look");
        assert_eq!(answer["usage"]["output-tokens"], 1);

        // The last frame needs no blank line after it.
        let unterminated = [text.clone(), finished.clone(), usage.clone(), "data: [DONE]".to_string()].concat();
        assert!(streamed(&unterminated).0.is_ok());

        let cut_mid_text = text.clone();
        let cut_before_done = [text.clone(), finished, usage.clone()].concat();
        let done_without_finish = [text, usage, done].concat();

        for transcript in [cut_mid_text, cut_before_done, done_without_finish] {
            let (answer, events) = streamed(&transcript);
            assert_eq!(answer.unwrap_err().kind, DeclineKind::IncompleteStream);
            let last = events.last().unwrap();
            assert_eq!(last["type"], "declined");
            assert_eq!(last["declined"]["kind"], "incomplete-stream");
            assert!(events.iter().all(|e| e["type"] != "stop"));
        }
    }

    #[test]
    fn distinct_tool_calls_sharing_an_index_stay_distinct() {
        let fragment = |call: Value| {
            chunk(json!({"index": 0, "delta": {"tool_calls": [call]}, "finish_reason": null}))
        };
        let transcript = [
            fragment(json!({"index": 0, "id": "call_a", "type": "function",
                "function": {"name": "files.read", "arguments": "{\"pa"}})),
            fragment(json!({"index": 0, "function": {"arguments": "th\":\"a\"}"}})),
            fragment(json!({"index": 0, "id": "call_b", "type": "function",
                "function": {"name": "files.list", "arguments": ""}})),
            fragment(json!({"index": 0, "id": "call_b", "function": {"arguments": "{\"dir\":"}})),
            fragment(json!({"index": 0, "function": {"arguments": "\"b\"}"}})),
            chunk(json!({"index": 0, "delta": {}, "finish_reason": "tool_calls"})),
            "data: [DONE]\n\n".to_string(),
        ]
        .concat();

        let (answer, events) = streamed(&transcript);
        assert_eq!(
            write_response(&answer.unwrap())["content"],
            json!([
                {"tool-call": {"id": "call_a", "name": "files.read", "arguments": "{\"path\":\"a\"}", "provider-data": null}},
                {"tool-call": {"id": "call_b", "name": "files.list", "arguments": "{\"dir\":\"b\"}", "provider-data": null}}
            ])
        );

        let calls: Vec<&Value> = events.iter().filter(|e| e["type"] != "usage" && e["type"] != "stop").collect();
        assert_eq!(
            calls,
            vec![
                &json!({"type": "tool_call.start", "index": 0, "id": "call_a", "name": "files.read"}),
                &json!({"type": "tool_call.delta", "index": 0, "arguments": "{\"path\":\"a\"}"}),
                &json!({"type": "tool_call.end", "index": 0}),
                &json!({"type": "tool_call.start", "index": 1, "id": "call_b", "name": "files.list"}),
                &json!({"type": "tool_call.delta", "index": 1, "arguments": "{\"dir\":\"b\"}"}),
                &json!({"type": "tool_call.end", "index": 1}),
            ]
        );
    }

    #[test]
    fn a_refused_or_broken_stream_is_declined_and_says_so_on_the_stream() {
        let fake = Fake::new();
        fake.reply(429, Script::whole("{\"error\":{\"message\":\"slow down\"}}"));
        let limited = run(&fake, chat::chat(&fake, least("m"))).unwrap_err();
        assert_eq!((limited.kind, limited.message.as_str()), (DeclineKind::RateLimited, "slow down"));
        assert_eq!(fake.stream().last().unwrap()["declined"]["kind"], "rate-limited");

        let broken = [
            chunk(json!({"index": 0, "delta": {"content": "par"}, "finish_reason": null})),
            format!("data: {}\n\n", json!({"error": {"code": "server_error", "message": "upstream died"},
                "choices": [{"index": 0, "delta": {"content": ""}, "finish_reason": "error"}]})),
        ]
        .concat();
        let (died, events) = streamed(&broken);
        let died = died.unwrap_err();
        assert_eq!((died.kind, died.message.as_str()), (DeclineKind::ProviderError, "upstream died"));
        let kinds: Vec<&str> = events.iter().map(|e| e["type"].as_str().unwrap()).collect();
        assert_eq!(kinds, vec!["text.delta", "declined"]);

        let busy = format!("data: {}\n\n", json!({"error": {"code": 503, "message": "busy"}}));
        assert_eq!(streamed(&busy).0.unwrap_err().kind, DeclineKind::Overloaded);

        // An error with no message of its own is its JSON text whole.
        let bare = format!("data: {}\n\n", json!({"error": {"code": 502}}));
        let bare = streamed(&bare).0.unwrap_err();
        assert_eq!((bare.kind, bare.message.as_str()), (DeclineKind::ProviderError, "{\"code\":502}"));

        assert_eq!(streamed("").0.unwrap_err().kind, DeclineKind::IncompleteStream);
    }

    #[test]
    fn a_request_becomes_a_chat_completions_body() {
        let chat = chat::check(request(json!({
            "model": "model-x",
            "system": "Be brief.",
            "messages": [
                {"role": "user", "content": [{"text": "hi"}]},
                {"role": "assistant", "content": [
                    {"text": ""},
                    {"tool-call": {"id": "call_1", "name": "files.read", "arguments": "{\"path\":\"a.txt\"}"}}
                ]},
                {"role": "tool", "content": [
                    {"tool-result": {"tool-call-id": "call_1", "name": "files.read", "content": "contents"}}
                ]},
                {"role": "user", "content": [
                    {"text": "and this"},
                    {"image": {"media-type": "image/png", "data": "AAAA"}},
                    {"document": {"media-type": "application/pdf", "data": "BBBB", "filename": "notes.pdf"}}
                ]}
            ],
            "tools": [{"name": "files.read", "description": "read", "parameters": "{\"type\":\"object\"}"}],
            "provider-tools": ["web_search"],
            "max-tokens": 512,
            "temperature": 0.2
        })))
        .unwrap();
        let body = build_body(&chat);

        assert_eq!(body["model"], "model-x");
        assert_eq!(body["max_tokens"], 512);
        assert_eq!(body["temperature"], 0.2);
        assert_eq!(body["plugins"][0]["id"], "web");

        let messages = body["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 5);
        assert_eq!(messages[0]["role"], "system");
        assert_eq!(messages[1]["role"], "user");
        assert_eq!(messages[1]["content"][0]["text"], "hi");
        assert_eq!(messages[2]["role"], "assistant");
        assert_eq!(messages[2]["content"], "");
        assert_eq!(messages[2]["tool_calls"][0]["id"], "call_1");
        assert_eq!(messages[2]["tool_calls"][0]["function"]["arguments"], "{\"path\":\"a.txt\"}");
        assert_eq!(messages[3]["role"], "tool");
        assert_eq!(messages[3]["tool_call_id"], "call_1");
        assert_eq!(messages[3]["content"], "contents");
        assert_eq!(messages[4]["content"][1]["image_url"]["url"], "data:image/png;base64,AAAA");
        assert_eq!(messages[4]["content"][2]["file"]["filename"], "notes.pdf");

        let tools = body["tools"].as_array().unwrap();
        let function = json!({"name": "files.read", "description": "read", "parameters": {"type": "object"}, "strict": false});
        assert_eq!(tools[..], [json!({"type": "function", "function": function})]);

        let sent = chat_request("https://gw.example/router", &chat);
        assert_eq!(sent.url, "https://gw.example/router/chat/completions");
        let sent: Value = serde_json::from_slice(&sent.body).unwrap();
        assert_eq!(sent["stream"], true);
        assert_eq!(sent["stream_options"]["include_usage"], true);
    }

    #[test]
    fn the_defaults_leave_out_what_the_request_leaves_out_but_the_token_ceiling() {
        let body = build_body(&chat::check(least("m")).unwrap());
        assert_eq!(body["max_tokens"], chat::DEFAULT_MAX_TOKENS);
        assert!(body.get("tools").is_none());
        assert!(body.get("plugins").is_none());
        assert!(body.get("temperature").is_none());
        assert_eq!(body["messages"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn a_chat_completions_response_becomes_the_interface_s_response() {
        let data = json!({
            "model": "vendor/model-x",
            "choices": [{
                "finish_reason": "tool_calls",
                "message": {
                    "role": "assistant",
                    "content": "Looking.",
                    "tool_calls": [{
                        "id": "call_9", "type": "function",
                        "function": {"name": "files.read", "arguments": "{\"path\":\"b\"}"}
                    }]
                }
            }],
            "usage": {"prompt_tokens": 40, "completion_tokens": 6,
                      "prompt_tokens_details": {"cached_tokens": 30}}
        });

        assert_eq!(
            write_response(&normalize(&data, "model-x")),
            json!({
                "model": "vendor/model-x",
                "content": [
                    {"text": "Looking."},
                    {"tool-call": {"id": "call_9", "name": "files.read", "arguments": "{\"path\":\"b\"}", "provider-data": null}}
                ],
                "stop-reason": "tool-call",
                "usage": {"input-tokens": 40, "output-tokens": 6, "cache-read-tokens": 30, "cache-write-tokens": 0}
            })
        );

        let ended = normalize(&json!({"choices": [{"finish_reason": "stop",
            "message": {"content": "done"}}]}), "m");
        assert_eq!(ended.stop_reason, StopReason::EndTurn);
        assert_eq!(ended.model, "m");

        let cut = normalize(&json!({"choices": [{"finish_reason": "length",
            "message": {"content": null}}]}), "m");
        assert_eq!(cut.stop_reason, StopReason::MaxTokens);
        assert!(cut.content.is_empty());
    }

    #[test]
    fn the_model_listing_is_sorted_with_the_limits_it_reports() {
        let fake = Fake::new();
        fake.reply(200, Script::whole(json!({"data": [
            {"id": "vendor/model-b", "name": "Model B", "context_length": 200000,
             "top_provider": {"max_completion_tokens": 8192}},
            {"id": "vendor/model-a", "context_length": 0},
            {"name": "nameless"}
        ]}).to_string()));
        let models = run(&fake, chat::models(&fake)).unwrap();
        assert_eq!(
            form::write_models(&models),
            json!([
                {"id": "vendor/model-a", "name": "vendor/model-a", "context-window": null, "max-output-tokens": null},
                {"id": "vendor/model-b", "name": "Model B", "context-window": 200000, "max-output-tokens": 8192}
            ])
        );
        assert!(model_id("meta-llama/llama-3.3-70b-instruct:free"));
        assert!(!model_id("@preset/mine"));
    }
}
