// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! OpenAI's Responses API: the request a chat becomes, the stream read
//! back into the answer, each model's limits from a table, and the model
//! listing.

use serde_json::{json, Value};

use crate::chat::{self, declined, Chat, Message, Part};
use crate::cyfr::host::http::{Method, Request as HttpRequest};
use crate::exports::model::chat::chat::{
    AnswerBlock, DeclineKind, Declined, Model, ModelLimits, Response, Role, StopReason, ToolCall,
    Usage,
};
use crate::host::Host;
use crate::ids;
use crate::stream::{self, Assemble, Deltas, Frame};

pub const NAME: &str = "openai";
const RESPONSES_PATH: &str = "/v1/responses";
const MODELS_PATH: &str = "/v1/models";

/// Which ids a model row names.
#[derive(Clone, Copy)]
enum Ids {
    /// Its id alone.
    Exact,
    /// Its id, and its dated snapshots: `<id>-YYYY-MM-DD`.
    Dated,
}

// Each model's window and output ceiling, as OpenAI's model pages state
// them, by the ids that name it. Any other id is not a model this reagent
// knows. The Models API reports neither limit.
const MODELS: &[(&str, Ids, u64, u64)] = &[
    ("gpt-6-astra", Ids::Exact, 1_050_000, 128_000),
    ("gpt-5.6", Ids::Exact, 1_050_000, 128_000),
    ("gpt-5.6-sol", Ids::Exact, 1_050_000, 128_000),
    ("gpt-5.6-terra", Ids::Exact, 1_050_000, 128_000),
    ("gpt-5.6-luna", Ids::Exact, 1_050_000, 128_000),
    ("gpt-daybreak-blue-latest", Ids::Exact, 1_050_000, 128_000),
    ("gpt-5.6-cyber", Ids::Exact, 400_000, 128_000),
    ("gpt-daybreak-red-latest", Ids::Exact, 400_000, 128_000),
    ("gpt-5.5", Ids::Dated, 1_050_000, 128_000),
    ("gpt-5.5-pro", Ids::Dated, 1_050_000, 128_000),
    ("gpt-5.4", Ids::Dated, 1_050_000, 128_000),
    ("gpt-5.4-pro", Ids::Dated, 1_050_000, 128_000),
    ("gpt-5.4-mini", Ids::Dated, 400_000, 128_000),
    ("gpt-5.4-nano", Ids::Dated, 400_000, 128_000),
    ("gpt-5.3-codex", Ids::Exact, 400_000, 128_000),
    ("gpt-5.2", Ids::Dated, 400_000, 128_000),
    ("gpt-5.2-pro", Ids::Dated, 400_000, 128_000),
    ("gpt-5.1", Ids::Dated, 400_000, 128_000),
    ("gpt-5", Ids::Dated, 400_000, 128_000),
    ("gpt-5-mini", Ids::Dated, 400_000, 128_000),
    ("gpt-5-nano", Ids::Dated, 400_000, 128_000),
    ("gpt-5-pro", Ids::Dated, 400_000, 272_000),
    ("chat-latest", Ids::Exact, 400_000, 128_000),
    ("gpt-4.1", Ids::Dated, 1_047_576, 32_768),
    ("gpt-4.1-mini", Ids::Dated, 1_047_576, 32_768),
    ("gpt-4.1-nano", Ids::Dated, 1_047_576, 32_768),
    // The gpt-4o snapshots do not share one output ceiling.
    ("gpt-4o", Ids::Exact, 128_000, 16_384),
    ("gpt-4o-2024-11-20", Ids::Exact, 128_000, 16_384),
    ("gpt-4o-2024-08-06", Ids::Exact, 128_000, 16_384),
    ("gpt-4o-2024-05-13", Ids::Exact, 128_000, 4_096),
    ("gpt-4o-mini", Ids::Dated, 128_000, 16_384),
    ("o4-mini", Ids::Dated, 200_000, 100_000),
    ("o3", Ids::Dated, 200_000, 100_000),
    ("o3-pro", Ids::Dated, 200_000, 100_000),
    ("o3-mini", Ids::Dated, 200_000, 100_000),
    ("o1", Ids::Dated, 200_000, 100_000),
    ("o1-pro", Ids::Dated, 200_000, 100_000),
];

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

/// Whether `model` keeps to the grammar of OpenAI's model ids
/// (`ids::valid`, with the `:` its fine-tuned ids use).
pub fn model_id(model: &str) -> bool {
    ids::valid(model, &[':'])
}

/// A model's limits, from the table: no request is made.
pub async fn limits<H: Host>(_host: &H, model: &str) -> Result<ModelLimits, Declined> {
    let (context_window, max_output_tokens) = window(model).ok_or_else(|| chat::unknown_model(model))?;
    Ok(ModelLimits {
        id: model.to_string(),
        context_window,
        max_output_tokens: Some(max_output_tokens),
        max_input_tokens: None,
    })
}

/// The window and output ceiling of the one row that names `model`.
fn window(model: &str) -> Option<(u64, u64)> {
    MODELS
        .iter()
        .find(|(id, ids, _, _)| names(id, *ids, model))
        .map(|(_, _, context, output)| (*context, *output))
}

/// Whether `model` is `id` whole or, for a dated row, one of its snapshots.
fn names(id: &str, ids: Ids, model: &str) -> bool {
    match ids {
        Ids::Exact => model == id,
        Ids::Dated => {
            model == id
                || model
                    .strip_prefix(id)
                    .and_then(|rest| rest.strip_prefix('-'))
                    .is_some_and(is_date)
        }
    }
}

/// `YYYY-MM-DD`, in digits.
fn is_date(text: &str) -> bool {
    text.len() == 10
        && text.bytes().enumerate().all(|(at, byte)| match at {
            4 | 7 => byte == b'-',
            _ => byte.is_ascii_digit(),
        })
}

pub fn models_url(base: &str) -> String {
    format!("{base}{MODELS_PATH}")
}

/// The Models API's listing as the interface's models: each by its id.
pub fn models(listing: &Value) -> Vec<Model> {
    listing
        .get("data")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|m| {
            let id = m.get("id").and_then(Value::as_str)?;
            Some(Model {
                id: id.to_string(),
                name: id.to_string(),
                context_window: None,
                max_output_tokens: None,
            })
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Chat
// ---------------------------------------------------------------------------

/// The streamed Responses API request a chat becomes.
pub fn chat_request(base: &str, chat: &Chat) -> HttpRequest {
    let mut body = build_body(chat);
    body["stream"] = json!(true);
    chat::request(Method::Post, format!("{base}{RESPONSES_PATH}"), body.to_string().into_bytes())
}

/// The Responses API body for a chat: one flat `input` list of messages,
/// function calls and their outputs.
pub fn build_body(chat: &Chat) -> Value {
    let mut input: Vec<Value> = Vec::new();
    if let Some(system) = &chat.system {
        input.push(json!({"role": "developer", "content": system}));
    }
    for message in &chat.messages {
        to_items(message, &mut input);
    }

    let mut body = json!({"model": chat.model, "input": input});
    // Nothing is retained on the provider's side between turns.
    body["store"] = json!(false);
    let mut tools: Vec<Value> = chat
        .tools
        .iter()
        .map(|t| {
            json!({
                "type": "function",
                "name": t.name,
                "description": t.description,
                "parameters": t.parameters,
                // Left out, OpenAI makes the tool strict where it can, and
                // then the model must give every member, the optional ones too.
                "strict": false
            })
        })
        .collect();
    for name in &chat.provider_tools {
        tools.push(json!({"type": name}));
    }
    if !tools.is_empty() {
        body["tools"] = json!(tools);
    }

    body["max_output_tokens"] = json!(chat.max_tokens);
    if let Some(temperature) = chat.temperature {
        body["temperature"] = json!(temperature);
    }

    body
}

fn to_items(message: &Message, input: &mut Vec<Value>) {
    match message.role {
        Role::User => {
            let parts: Vec<Value> = message
                .content
                .iter()
                .filter_map(|part| match part {
                    Part::Text(text) => Some(json!({"type": "input_text", "text": text})),
                    Part::Image { media_type, data } => Some(json!({
                        "type": "input_image",
                        "image_url": format!("data:{media_type};base64,{data}")
                    })),
                    Part::Document {
                        media_type,
                        data,
                        filename,
                    } => Some(json!({
                        "type": "input_file",
                        "filename": filename.as_deref().unwrap_or("attachment"),
                        "file_data": format!("data:{media_type};base64,{data}")
                    })),
                    _ => None,
                })
                .collect();
            input.push(json!({"role": "user", "content": parts}));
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
            if !text.is_empty() {
                input.push(json!({"role": "assistant", "content": text}));
            }
            for part in &message.content {
                if let Part::ToolCall {
                    id,
                    name,
                    arguments,
                    ..
                } = part
                {
                    input.push(json!({
                        "type": "function_call",
                        "call_id": id,
                        "name": name,
                        "arguments": arguments.to_string()
                    }));
                }
            }
        }
        Role::Tool => {
            for part in &message.content {
                if let Part::ToolResult {
                    tool_call_id,
                    content,
                    ..
                } = part
                {
                    input.push(json!({
                        "type": "function_call_output",
                        "call_id": tool_call_id,
                        "output": content
                    }));
                }
            }
        }
    }
}

/// A function call whose output item is still streaming.
struct OpenCall {
    index: u64,
    item: Option<String>,
    output: u64,
}

/// A Responses API stream, read for its deltas and its final response,
/// pushing the stream's events as it goes. Each function call output item
/// is a call of its own, numbered in the order they start. An event names
/// its call by output item id where both carry one, and by output index
/// otherwise; an item added at the output index of a call still open ends
/// that call. Every call still open ends with the final response, which is
/// the answer.
#[derive(Default)]
pub struct Assembly {
    open: Vec<OpenCall>,
    calls: u64,
    response: Option<Value>,
    error: Option<Value>,
}

impl Assemble for Assembly {
    async fn apply<H: Host>(&mut self, frame: &Frame, deltas: &mut Deltas<'_, H>) {
        if let Some(error) = stream::named_error(frame) {
            self.error = Some(error);
            return;
        }
        let Ok(data) = serde_json::from_str::<Value>(&frame.data) else {
            return;
        };
        let output = data.get("output_index").and_then(Value::as_u64).unwrap_or(0);

        match data.get("type").and_then(Value::as_str) {
            Some("response.output_item.added") if data["item"]["type"] == "function_call" => {
                if let Some(replaced) = self.open.iter().position(|c| c.output == output) {
                    self.end(replaced, deltas).await;
                }
                let index = self.calls;
                self.calls += 1;
                deltas
                    .event(stream::tool_call_start(
                        index,
                        data["item"]["call_id"].as_str().unwrap_or(""),
                        data["item"]["name"].as_str().unwrap_or(""),
                    ))
                    .await;
                self.open.push(OpenCall {
                    index,
                    item: item_id(&data).map(str::to_string),
                    output,
                });
            }
            Some("response.output_text.delta") | Some("response.refusal.delta") => {
                deltas.text(data["delta"].as_str().unwrap_or("")).await;
            }
            Some("response.function_call_arguments.delta") => {
                if let Some(call) = self.open_call(&data, output) {
                    deltas
                        .arguments(self.open[call].index, data["delta"].as_str().unwrap_or(""))
                        .await;
                }
            }
            Some("response.output_item.done") => {
                if let Some(call) = self.open_call(&data, output) {
                    self.end(call, deltas).await;
                }
            }
            Some("response.completed") | Some("response.incomplete") => {
                while !self.open.is_empty() {
                    self.end(0, deltas).await;
                }
                self.response = Some(data["response"].clone());
            }
            Some("response.failed") => {
                self.error = Some(data["response"]["error"].clone());
            }
            Some("error") => self.error = Some(data.clone()),
            _ => {}
        }
    }
}

impl Assembly {
    /// The open call an event names: by output item id where the event and
    /// the call both carry one, by output index otherwise.
    fn open_call(&self, data: &Value, output: u64) -> Option<usize> {
        let item = item_id(data);
        self.open
            .iter()
            .position(|call| match (item, call.item.as_deref()) {
                (Some(item), Some(open)) => item == open,
                _ => call.output == output,
            })
    }

    async fn end<H: Host>(&mut self, call: usize, deltas: &mut Deltas<'_, H>) {
        let call = self.open.remove(call);
        deltas.event(stream::tool_call_end(call.index)).await;
    }
}

/// The output item id an event carries: its own `item_id`, or its item's.
fn item_id(data: &Value) -> Option<&str> {
    data.get("item_id")
        .or_else(|| data.get("item").and_then(|item| item.get("id")))
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
}

/// The answer a stream read to its end came to: its final response, the
/// failure it reported, or `incomplete-stream` when it sent neither.
pub fn finish(assembly: Assembly, requested_model: &str) -> Result<Response, Declined> {
    match (assembly.error, assembly.response) {
        (Some(error), _) => Err(stream_refusal(&error)),
        (None, Some(data)) => Ok(normalize(&data, requested_model)),
        (None, None) => Err(declined(
            DeclineKind::IncompleteStream,
            "the stream ended before the provider sent its final response",
        )),
    }
}

/// A failure the stream reported, its kind read from its code.
fn stream_refusal(error: &Value) -> Declined {
    let code = error
        .get("code")
        .and_then(Value::as_str)
        .or_else(|| error.get("type").and_then(Value::as_str))
        .unwrap_or("");
    let kind = match code {
        "rate_limit_exceeded" | "rate_limit_error" => DeclineKind::RateLimited,
        "server_is_overloaded" | "overloaded" => DeclineKind::Overloaded,
        "invalid_api_key" | "authentication_error" => DeclineKind::Authentication,
        c if c.starts_with("invalid") || c == "context_length_exceeded" => DeclineKind::InvalidRequest,
        _ => DeclineKind::ProviderError,
    };
    chat::reported(kind, error)
}

/// A Responses API response as the interface's response.
pub fn normalize(data: &Value, requested_model: &str) -> Response {
    let mut content: Vec<AnswerBlock> = Vec::new();
    let mut tool_calls = 0;
    let mut refused = false;

    for item in data
        .get("output")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        match item.get("type").and_then(Value::as_str) {
            Some("message") => {
                for part in item
                    .get("content")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    match part.get("type").and_then(Value::as_str) {
                        Some("output_text") => {
                            if let Some(text) = part.get("text").and_then(Value::as_str) {
                                content.push(AnswerBlock::Text(text.to_string()));
                            }
                        }
                        Some("refusal") => {
                            refused = true;
                            if let Some(text) = part.get("refusal").and_then(Value::as_str) {
                                content.push(AnswerBlock::Text(text.to_string()));
                            }
                        }
                        _ => {}
                    }
                }
            }
            Some("function_call") => {
                tool_calls += 1;
                content.push(AnswerBlock::ToolCall(ToolCall {
                    id: item.get("call_id").and_then(Value::as_str).unwrap_or("").to_string(),
                    name: item.get("name").and_then(Value::as_str).unwrap_or("").to_string(),
                    arguments: chat::arguments(item.get("arguments")),
                    provider_data: None,
                }));
            }
            // Reasoning and server-side searches are the provider's own
            // working; the answer is the text and calls beside them.
            _ => {}
        }
    }

    let status = data.get("status").and_then(Value::as_str).unwrap_or("completed");
    let incomplete = data
        .get("incomplete_details")
        .and_then(|d| d.get("reason"))
        .and_then(Value::as_str);
    let stop_reason = match (status, incomplete) {
        ("incomplete", Some("max_output_tokens")) => StopReason::MaxTokens,
        ("incomplete", Some("content_filter")) => StopReason::ContentFilter,
        ("completed", _) if refused => StopReason::ContentFilter,
        ("completed", _) if tool_calls > 0 => StopReason::ToolCall,
        ("completed", _) => StopReason::EndTurn,
        _ => StopReason::Other,
    };

    let usage = data.get("usage").cloned().unwrap_or(json!({}));
    let count = |key: &str| usage.get(key).and_then(Value::as_u64).unwrap_or(0);
    let cache_read = usage
        .get("input_tokens_details")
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
            input_tokens: count("input_tokens"),
            output_tokens: count("output_tokens"),
            cache_read_tokens: cache_read,
            cache_write_tokens: 0,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::form::{self, write_response};
    use crate::stream::Sse;
    use crate::testing::{run, Fake, Script};
    use crate::exports::model::chat::chat::Request;

    fn request(document: Value) -> Request {
        form::request(&document, "request").unwrap()
    }

    fn least(model: &str) -> Request {
        request(json!({"model": model, "messages": [{"role": "user", "content": [{"text": "hi"}]}]}))
    }

    fn whole() -> Value {
        json!({
            "model": "m",
            "system": "Be brief.",
            "messages": [
                {"role": "user", "content": [{"text": "hi"}]},
                {"role": "assistant", "content": [
                    {"text": ""},
                    {"tool-call": {"id": "call_1", "name": "files.read", "arguments": "{\"path\":\"a.txt\"}"}}
                ]},
                {"role": "tool", "content": [
                    {"tool-result": {"tool-call-id": "call_1", "name": "files.read", "content": "contents", "is-error": false}}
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
        })
    }

    fn event(kind: &str, data: Value) -> String {
        let mut data = data;
        data["type"] = json!(kind);
        format!("event: {kind}\ndata: {data}\n\n")
    }

    /// The answer a transcript comes to, and the events on the stream.
    fn streamed(transcript: &str) -> (Result<Response, Declined>, Vec<Value>) {
        let fake = Fake::new();
        fake.reply(200, Script::whole(transcript));
        let answer = run(&fake, chat::chat(&fake, least("m")));
        (answer, fake.stream())
    }

    fn limits_of(model: &str) -> Result<(u64, Option<u64>), DeclineKind> {
        let fake = Fake::new();
        match run(&fake, chat::describe(&fake, Some(model.into()))) {
            Ok(described) => {
                assert!(fake.sent.borrow().is_empty(), "the table answers without a request");
                let limits = described.model.unwrap();
                assert_eq!(limits.id, model);
                Ok((limits.context_window, limits.max_output_tokens))
            }
            Err(declined) => Err(declined.kind),
        }
    }

    #[test]
    fn a_model_is_known_by_its_id_or_a_dated_snapshot_and_nothing_else() {
        for (model, context, output) in [
            ("gpt-5", 400_000, 128_000),
            ("gpt-5-2025-08-07", 400_000, 128_000),
            ("gpt-5-mini-2025-08-07", 400_000, 128_000),
            ("gpt-5-pro", 400_000, 272_000),
            ("gpt-5.4", 1_050_000, 128_000),
            ("gpt-5.4-mini-2026-03-17", 400_000, 128_000),
            ("gpt-5.6-sol", 1_050_000, 128_000),
            ("gpt-6-astra", 1_050_000, 128_000),
            ("gpt-4.1-2025-04-14", 1_047_576, 32_768),
            ("gpt-4o-2024-05-13", 128_000, 4_096),
            ("o4-mini-2025-04-16", 200_000, 100_000),
        ] {
            assert_eq!(limits_of(model), Ok((context, Some(output))), "{model}");
        }

        for invented in [
            "gpt-5-turbo-ultra",
            "gpt-5x",
            "gpt-5.60",
            "gpt-5.6-sol-2026-01-01",
            "gpt-5-2025-08",
            "gpt-5-2025-08-07-preview",
            "gpt-5-20250807",
            "gpt-6",
            "gpt-4o-2024-01-01",
            "o3x",
            "o4-mini-high",
            " gpt-5",
            "GPT-5",
            "claude-sonnet-4-6",
            "../files",
            "gpt-5?limit=1",
            "",
        ] {
            assert_eq!(limits_of(invented), Err(DeclineKind::UnknownModel), "{invented:?}");
        }
        assert!(model_id("ft:gpt-4o-mini-2024-07-18:org::abc"));
    }

    #[test]
    fn every_id_a_row_names_keeps_to_the_id_grammar_and_no_other_row_names_it() {
        for (id, forms_of, _, _) in MODELS {
            let mut forms = vec![id.to_string()];
            if let Ids::Dated = forms_of {
                forms.push(format!("{id}-2026-01-01"));
            }
            for form in forms {
                assert!(model_id(&form), "{form}");
                let rows = MODELS.iter().filter(|(other, ids, _, _)| names(other, *ids, &form)).count();
                assert_eq!(rows, 1, "{form}");
            }
        }
    }

    #[test]
    fn a_request_becomes_a_responses_api_body() {
        let chat = chat::check(request(whole())).unwrap();
        let body = build_body(&chat);

        assert_eq!(body["model"], "m");
        assert_eq!(body["max_output_tokens"], 512);
        assert_eq!(body["temperature"], 0.2);
        assert_eq!(body["store"], false);

        let input = body["input"].as_array().unwrap();
        assert_eq!(input[0]["role"], "developer");
        assert_eq!(input[0]["content"], "Be brief.");
        assert_eq!(input[1]["role"], "user");
        assert_eq!(input[1]["content"][0]["type"], "input_text");
        // An empty assistant text is nothing; the call is its own item.
        assert_eq!(input[2]["type"], "function_call");
        assert_eq!(input[2]["call_id"], "call_1");
        assert_eq!(input[2]["arguments"], "{\"path\":\"a.txt\"}");
        assert_eq!(input[3]["type"], "function_call_output");
        assert_eq!(input[3]["output"], "contents");
        assert_eq!(input[4]["content"][1]["type"], "input_image");
        assert_eq!(input[4]["content"][1]["image_url"], "data:image/png;base64,AAAA");
        assert_eq!(input[4]["content"][2]["type"], "input_file");
        assert_eq!(input[4]["content"][2]["filename"], "notes.pdf");
        assert_eq!(input.len(), 5);

        let tools = body["tools"].as_array().unwrap();
        let tool = json!({"type": "function", "name": "files.read", "description": "read", "parameters": {"type": "object"}, "strict": false});
        assert_eq!(tools[..], [tool, json!({"type": "web_search"})]);

        let sent = chat_request("https://gw.example/openai", &chat);
        assert_eq!(sent.url, "https://gw.example/openai/v1/responses");
        let sent: Value = serde_json::from_slice(&sent.body).unwrap();
        assert_eq!(sent["stream"], true);
    }

    #[test]
    fn the_defaults_leave_out_what_the_request_leaves_out_but_the_token_ceiling() {
        let body = build_body(&chat::check(least("m")).unwrap());
        assert_eq!(body["max_output_tokens"], chat::DEFAULT_MAX_TOKENS);
        assert!(body.get("tools").is_none());
        assert!(body.get("temperature").is_none());
        assert_eq!(body["input"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn a_streamed_answer_emits_its_events_and_assembles_the_same_response() {
        let whole = json!({
            "model": "model-x-2026",
            "status": "completed",
            "output": [
                {"type": "reasoning", "id": "rs_1", "summary": []},
                {"type": "message", "id": "msg_1", "role": "assistant", "content": [
                    {"type": "output_text", "text": "Let me look."}
                ]},
                {"type": "function_call", "id": "fc_1", "call_id": "call_2",
                 "name": "files.read", "arguments": "{\"path\": \"b\"}"}
            ],
            "usage": {"input_tokens": 130, "output_tokens": 5,
                      "input_tokens_details": {"cached_tokens": 100}}
        });

        let transcript = [
            event("response.created", json!({"response": {"status": "in_progress"}})),
            event("response.output_item.added", json!({"output_index": 0, "item": {"type": "reasoning"}})),
            event("response.output_item.added", json!({"output_index": 1, "item": {"type": "message"}})),
            event("response.output_text.delta", json!({"output_index": 1, "content_index": 0, "delta": "Let me "})),
            event("response.output_text.delta", json!({"output_index": 1, "content_index": 0, "delta": "look."})),
            event("response.output_item.done", json!({"output_index": 1, "item": {"type": "message"}})),
            event("response.output_item.added", json!({"output_index": 2, "item": {"type": "function_call", "call_id": "call_2", "name": "files.read", "arguments": ""}})),
            event("response.function_call_arguments.delta", json!({"output_index": 2, "delta": "{\"path\": "})),
            event("response.function_call_arguments.delta", json!({"output_index": 2, "delta": "\"b\"}"})),
            event("response.output_item.done", json!({"output_index": 2, "item": {"type": "function_call"}})),
            event("response.completed", json!({"response": whole.clone()})),
        ]
        .concat();

        let (answer, events) = streamed(&transcript);
        assert_eq!(write_response(&answer.unwrap()), write_response(&normalize(&whole, "m")));

        let kinds: Vec<&str> = events.iter().map(|e| e["type"].as_str().unwrap()).collect();
        assert_eq!(
            kinds,
            vec!["text.delta", "tool_call.start", "tool_call.delta", "tool_call.end", "usage", "stop"]
        );
        assert_eq!(events[0]["text"], "Let me look.");
        assert_eq!(events[1]["id"], "call_2");
        assert_eq!(events[2]["arguments"], "{\"path\": \"b\"}");
        assert_eq!(
            events[4]["usage"],
            json!({"input_tokens": 130, "output_tokens": 5, "cache_read_tokens": 100, "cache_write_tokens": 0})
        );
        assert_eq!(events[5]["stop_reason"], "tool_call");
    }

    #[test]
    fn a_refused_or_broken_stream_is_declined_and_says_so_on_the_stream() {
        let fake = Fake::new();
        fake.reply(429, Script::whole("{\"error\":{\"message\":\"slow down\",\"type\":\"rate_limit\"}}"));
        let limited = run(&fake, chat::chat(&fake, least("m"))).unwrap_err();
        assert_eq!(limited.kind, DeclineKind::RateLimited);
        assert_eq!(limited.message, "slow down");
        assert_eq!(
            fake.stream(),
            vec![json!({"type": "declined", "declined": {
                "kind": "rate-limited",
                "message": "slow down",
                "provider": "{\"error\":{\"message\":\"slow down\",\"type\":\"rate_limit\"}}"
            }})]
        );

        let failed = event(
            "response.failed",
            json!({"response": {"status": "failed", "error": {"code": "server_is_overloaded", "message": "busy"}}}),
        );
        let (overloaded, events) = streamed(&failed);
        assert_eq!(overloaded.unwrap_err().kind, DeclineKind::Overloaded);
        assert_eq!(events.last().unwrap()["declined"]["kind"], "overloaded");

        // An error with no message of its own is its JSON text whole.
        let bare = event("error", json!({"type": "error", "code": "server_error"}));
        let (bare, events) = streamed(&bare);
        let bare = bare.unwrap_err();
        assert_eq!((bare.kind, bare.message.as_str()), (DeclineKind::ProviderError, "{\"code\":\"server_error\",\"type\":\"error\"}"));
        assert_eq!(events.last().unwrap()["declined"]["message"], bare.message);

        let (cut, events) = streamed("");
        assert_eq!(cut.unwrap_err().kind, DeclineKind::IncompleteStream);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["type"], "declined");
    }

    #[test]
    fn a_stream_that_ends_before_its_final_response_is_declined_as_incomplete() {
        let transcript = [
            event("response.created", json!({"response": {"status": "in_progress"}})),
            event("response.output_item.added", json!({"output_index": 0, "item": {"type": "message"}})),
            event("response.output_text.delta", json!({"output_index": 0, "content_index": 0, "delta": "Let me "})),
            event("response.output_item.added", json!({"output_index": 1, "item": {"type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "files.read"}})),
            event("response.function_call_arguments.delta", json!({"output_index": 1, "item_id": "fc_1", "delta": "{\"pa"})),
        ]
        .concat();

        let (answer, events) = streamed(&transcript);
        assert_eq!(answer.unwrap_err().kind, DeclineKind::IncompleteStream);
        let last = events.last().unwrap();
        assert_eq!(last["type"], "declined");
        assert_eq!(last["declined"]["kind"], "incomplete-stream");
        assert!(events.iter().all(|e| e["type"] != "stop"));
    }

    #[test]
    fn two_function_calls_added_at_one_output_index_stay_two_calls() {
        let added = |item: &str, call: &str, name: &str| {
            event("response.output_item.added", json!({"output_index": 0,
                "item": {"type": "function_call", "id": item, "call_id": call, "name": name, "arguments": ""}}))
        };
        let arguments = |item: &str, delta: &str| {
            event("response.function_call_arguments.delta", json!({"output_index": 0, "item_id": item, "delta": delta}))
        };
        let whole = json!({
            "status": "completed",
            "output": [
                {"type": "function_call", "id": "fc_a", "call_id": "call_a", "name": "files.read", "arguments": "{\"path\":\"a\"}"},
                {"type": "function_call", "id": "fc_b", "call_id": "call_b", "name": "files.list", "arguments": "{\"dir\":\"b\"}"}
            ]
        });
        let transcript = [
            added("fc_a", "call_a", "files.read"),
            arguments("fc_a", "{\"path\":\"a\"}"),
            added("fc_b", "call_b", "files.list"),
            arguments("fc_b", "{\"dir\":"),
            arguments("fc_b", "\"b\"}"),
            event("response.output_item.done", json!({"output_index": 0, "item": {"type": "function_call", "id": "fc_b"}})),
            event("response.completed", json!({"response": whole.clone()})),
        ]
        .concat();

        let (answer, events) = streamed(&transcript);
        let answer = write_response(&answer.unwrap());
        assert_eq!(answer, write_response(&normalize(&whole, "m")));
        assert_eq!(answer["content"][0]["tool-call"]["id"], "call_a");
        assert_eq!(answer["content"][1]["tool-call"]["id"], "call_b");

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
    fn a_responses_api_response_becomes_the_interface_s_response() {
        let data = json!({
            "model": "model-x-2026",
            "status": "completed",
            "output": [
                {"type": "reasoning", "summary": []},
                {"type": "message", "role": "assistant", "content": [
                    {"type": "output_text", "text": "Looking."}
                ]},
                {"type": "function_call", "call_id": "call_9", "name": "files.read",
                 "arguments": "{\"path\":\"b\"}"}
            ],
            "usage": {"input_tokens": 40, "output_tokens": 6,
                      "input_tokens_details": {"cached_tokens": 30}}
        });

        assert_eq!(
            write_response(&normalize(&data, "model-x")),
            json!({
                "model": "model-x-2026",
                "content": [
                    {"text": "Looking."},
                    {"tool-call": {"id": "call_9", "name": "files.read", "arguments": "{\"path\":\"b\"}", "provider-data": null}}
                ],
                "stop-reason": "tool-call",
                "usage": {"input-tokens": 40, "output-tokens": 6, "cache-read-tokens": 30, "cache-write-tokens": 0}
            })
        );

        let ended = normalize(&json!({"status": "completed", "output": [
            {"type": "message", "content": [{"type": "output_text", "text": "done"}]}
        ]}), "m");
        assert_eq!(ended.stop_reason, StopReason::EndTurn);
        assert_eq!(ended.model, "m");

        let cut = normalize(&json!({"status": "incomplete",
            "incomplete_details": {"reason": "max_output_tokens"}, "output": []}), "m");
        assert_eq!(cut.stop_reason, StopReason::MaxTokens);

        let refused = write_response(&normalize(&json!({"status": "completed", "output": [
            {"type": "message", "content": [{"type": "refusal", "refusal": "no"}]}
        ]}), "m"));
        assert_eq!(refused["stop-reason"], "content-filter");
        assert_eq!(refused["content"][0]["text"], "no");

        let unreadable = normalize(&json!({"status": "completed", "output": [
            {"type": "function_call", "call_id": "c", "name": "n", "arguments": "not json"}
        ]}), "m");
        assert_eq!(write_response(&unreadable)["content"][0]["tool-call"]["arguments"], "{}");
    }

    #[test]
    fn the_model_listing_is_each_id_sorted() {
        let fake = Fake::new();
        fake.reply(200, Script::whole(json!({"object": "list", "data": [
            {"id": "model-b", "object": "model"},
            {"id": "model-a", "object": "model"},
            {"object": "model"}
        ]}).to_string()));
        let models = run(&fake, chat::models(&fake)).unwrap();
        assert_eq!(
            form::write_models(&models),
            json!([
                {"id": "model-a", "name": "model-a", "context-window": null, "max-output-tokens": null},
                {"id": "model-b", "name": "model-b", "context-window": null, "max-output-tokens": null}
            ])
        );
        assert_eq!(fake.sent.borrow()[0].url, "https://api.openai.com/v1/models");
    }

    // -----------------------------------------------------------------------
    // P12: a shipped model's trace
    // -----------------------------------------------------------------------

    /// 1.4.4's batching, as its `stream.rs` held deltas: a batch out when it
    /// fills, once held 50 ms at the end of a read, and before any other
    /// event, the hold kept from the first delta to the next flush.
    #[derive(Default)]
    struct Shipped {
        text: String,
        held_since: Option<u64>,
        out: Vec<Value>,
    }

    impl Shipped {
        fn text(&mut self, text: &str, now: u64) {
            self.held_since.get_or_insert(now);
            self.text.push_str(text);
            if self.text.len() >= crate::stream::BATCH_BYTES {
                self.out.push(json!({"type": "text.delta", "text": std::mem::take(&mut self.text)}));
            }
        }

        fn flush_due(&mut self, now: u64) {
            if self.held_since.is_some_and(|since| now - since >= crate::stream::FLUSH_AFTER_MS) {
                self.flush();
            }
        }

        fn flush(&mut self) {
            self.held_since = None;
            if !self.text.is_empty() {
                self.out.push(json!({"type": "text.delta", "text": std::mem::take(&mut self.text)}));
            }
        }

        /// The chunks read at their times: each read's frames, then the
        /// due batches; and the flush 1.4.4's empty read made once the
        /// stream went quiet. With the events, when the batch held into the
        /// quiet interval was first held.
        fn replay(chunks: &[(u64, Vec<u8>)], quiet_after: u64) -> (Vec<Value>, Option<u64>) {
            let mut shipped = Shipped::default();
            let mut sse = Sse::default();
            let mut held_into_quiet = None;
            for (at, chunk) in chunks {
                if *at > quiet_after && held_into_quiet.is_none() {
                    held_into_quiet = Some(shipped.held_since);
                    shipped.flush();
                }
                for frame in sse.feed(chunk) {
                    let data: Value = serde_json::from_str(&frame.data).unwrap();
                    if data["type"] == "response.output_text.delta" {
                        shipped.text(data["delta"].as_str().unwrap(), *at);
                    }
                }
                shipped.flush_due(*at);
            }
            assert!(sse.finish().iter().any(|f| f.data.contains("response.completed")));
            shipped.flush();
            (shipped.out, held_into_quiet.flatten())
        }
    }

    #[test]
    fn p12_a_burst_a_quiet_interval_a_refused_emit_and_a_last_frame_without_its_blank_line() {
        let delta = |text: &str| event("response.output_text.delta", json!({"output_index": 0, "content_index": 0, "delta": text}));
        // 500 deltas, each with a two-byte character in it.
        let burst_text: Vec<String> = (0..500).map(|i| format!("{i}\u{b7}")).collect();
        let after_text = ["after ", "the ", "quiet"];
        let text: String = burst_text.iter().map(String::as_str).chain(after_text).collect();

        let burst: Vec<u8> = [
            event("response.created", json!({"response": {"status": "in_progress"}})),
            event("response.output_item.added", json!({"output_index": 0, "item": {"type": "message"}})),
            burst_text.iter().map(|t| delta(t)).collect(),
        ]
        .concat()
        .into_bytes();
        // The burst cut into 50 pieces, one each millisecond, at byte
        // positions that fall inside frames and inside characters.
        let piece = burst.len() / 50;
        let mut cuts: Vec<usize> = (0..=50).map(|i| (i * piece).min(burst.len())).collect();
        cuts[50] = burst.len();
        // One cut moved inside a two-byte character.
        cuts[25] = cuts[25] + burst[cuts[25]..].iter().position(|b| *b == 0xC2).unwrap() + 1;
        let mut chunks: Vec<(u64, Vec<u8>)> = cuts
            .windows(2)
            .enumerate()
            .map(|(i, cut)| (i as u64 + 1, burst[cut[0]..cut[1]].to_vec()))
            .collect();
        assert_eq!(chunks.len(), 50);
        assert!(chunks.iter().any(|(_, bytes)| std::str::from_utf8(bytes).is_err()));
        let burst_ends = chunks.last().unwrap().0;

        // A quiet 2 s; then the rest, the last frame with no blank line.
        let completed = json!({"type": "response.completed", "response": {
            "model": "gpt-5.2", "status": "completed",
            "output": [{"type": "message", "content": [{"type": "output_text", "text": text}]}],
            "usage": {"input_tokens": 12, "output_tokens": 503}
        }});
        let rest = [
            after_text.iter().map(|t| delta(t)).collect::<String>(),
            event("response.output_item.done", json!({"output_index": 0, "item": {"type": "message"}})),
            format!("event: response.completed\ndata: {completed}"),
        ]
        .concat();
        let quiet_ends = burst_ends + 2_000;
        chunks.push((quiet_ends, rest.into_bytes()));

        let fake = Fake::new();
        fake.reply(200, Script { chunks: chunks.clone(), end: Ok(()) });
        // The third event is refused by the emit budget.
        fake.refuse.borrow_mut().insert(2);
        let answer = run(&fake, chat::chat(&fake, least("gpt-5.2"))).expect("the answer returns");

        let emitted = fake.emitted.borrow().clone();
        let attempts: Vec<Value> = emitted.iter().map(|e| e.event.clone()).collect();

        // The batches are 1.4.4's, then the closing events.
        let (mut expected, held_since) = Shipped::replay(&chunks, burst_ends);
        expected.push(json!({"type": "usage", "usage": {
            "input_tokens": 12, "output_tokens": 503, "cache_read_tokens": 0, "cache_write_tokens": 0
        }}));
        expected.push(json!({"type": "stop", "stop_reason": "end_turn"}));
        assert_eq!(attempts, expected);

        // Held text goes out within 50 ms of the quiet interval starting:
        // every byte of the burst is out by then, and nothing more comes
        // until the stream speaks again.
        let quiet: Vec<_> = emitted
            .iter()
            .filter(|e| e.at > burst_ends && e.at < quiet_ends)
            .collect();
        assert_eq!(quiet.len(), 1);
        assert_eq!(Some(quiet[0].at), held_since.map(|at| at + crate::stream::FLUSH_AFTER_MS));
        assert!(quiet[0].at <= burst_ends + crate::stream::FLUSH_AFTER_MS, "{}", quiet[0].at);
        let out_by_then: String = emitted
            .iter()
            .filter(|e| e.at <= quiet[0].at)
            .filter_map(|e| e.event["text"].as_str())
            .collect();
        assert_eq!(out_by_then, burst_text.concat());

        // The read kept across each flush loses no byte: every delta was
        // pushed, and the answer holds the whole text.
        let pushed: String = attempts.iter().filter_map(|e| e["text"].as_str()).collect();
        assert_eq!(pushed, text);
        assert_eq!(write_response(&answer)["content"], json!([{"text": text}]));

        // The refused emit is ignored: it is not on the stream, and every
        // later event is.
        assert!(emitted[2].refused);
        assert_eq!(fake.stream().len(), attempts.len() - 1);
        assert_eq!(fake.stream().last().unwrap()["type"], "stop");

        // The last frame, with no blank line after it, was read.
        assert_eq!(answer.usage.output_tokens, 503);
    }
}
