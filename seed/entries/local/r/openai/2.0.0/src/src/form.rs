// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The JSON form (`tests/fixtures/json_form.json`) of this interface's
//! types, as a JSON caller sends and reads them through CYFR's boundary,
//! and the shared vector `tests/fixtures/model_chat.json`, which Aqua's
//! tests read too: every call in it is a call this reagent accepts and
//! answers, every result decodes as its function's result and is written
//! back the same, and every normalized message is one this reagent reads.

use serde_json::{json, Map, Value};

use crate::chat::{self, decline_kind};
use crate::exports::model::chat::chat::{
    AnswerBlock, Block, DeclineKind, Declined, Description, Document, Image, Message, Model,
    ModelLimits, OptionDeclaration, OptionKind, OptionValue, Request, Response, Role, Setting,
    StopReason, Tool, ToolCall, ToolResult, Usage,
};
use crate::testing::{self, run, Fake, Script};

type Form<T> = Result<T, String>;

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

/// A record's members: every member it names must be known, an `option`
/// member may be left out or `null`.
struct Fields<'a> {
    map: &'a Map<String, Value>,
    at: String,
}

fn record<'a>(value: &'a Value, at: &str, known: &[&str]) -> Form<Fields<'a>> {
    let map = value.as_object().ok_or(format!("{at} must be an object"))?;
    if let Some(unknown) = map.keys().find(|k| !known.contains(&k.as_str())) {
        return Err(format!("{at}.{unknown} is not a member"));
    }
    Ok(Fields {
        map,
        at: at.to_string(),
    })
}

impl<'a> Fields<'a> {
    fn at(&self, key: &str) -> String {
        format!("{}.{key}", self.at)
    }

    fn get(&self, key: &str) -> Form<&'a Value> {
        self.map.get(key).ok_or(format!("{} is required", self.at(key)))
    }

    fn opt(&self, key: &str) -> Option<&'a Value> {
        self.map.get(key).filter(|v| !v.is_null())
    }

    fn string(&self, key: &str) -> Form<String> {
        string(self.get(key)?, &self.at(key))
    }

    fn opt_string(&self, key: &str) -> Form<Option<String>> {
        self.opt(key).map(|v| string(v, &self.at(key))).transpose()
    }

    fn u64(&self, key: &str) -> Form<u64> {
        unsigned(self.get(key)?, &self.at(key))
    }

    fn opt_u64(&self, key: &str) -> Form<Option<u64>> {
        self.opt(key).map(|v| unsigned(v, &self.at(key))).transpose()
    }

    fn bool(&self, key: &str) -> Form<bool> {
        self.get(key)?.as_bool().ok_or(format!("{} must be a boolean", self.at(key)))
    }

    fn list<T>(&self, key: &str, item: impl Fn(&Value, &str) -> Form<T>) -> Form<Vec<T>> {
        list(self.get(key)?, &self.at(key), item)
    }

    fn opt_list<T>(&self, key: &str, item: impl Fn(&Value, &str) -> Form<T>) -> Form<Option<Vec<T>>> {
        self.opt(key).map(|v| list(v, &self.at(key), item)).transpose()
    }
}

fn string(value: &Value, at: &str) -> Form<String> {
    value.as_str().map(str::to_string).ok_or(format!("{at} must be a string"))
}

fn strings(value: &Value, at: &str) -> Form<Vec<String>> {
    list(value, at, string)
}

fn unsigned(value: &Value, at: &str) -> Form<u64> {
    value.as_u64().ok_or(format!("{at} must be an integer in u64's range"))
}

fn list<T>(value: &Value, at: &str, item: impl Fn(&Value, &str) -> Form<T>) -> Form<Vec<T>> {
    value
        .as_array()
        .ok_or(format!("{at} must be an array"))?
        .iter()
        .enumerate()
        .map(|(i, v)| item(v, &format!("{at}[{i}]")))
        .collect()
}

/// A variant's or enum's case: `"case"`, or `{"case": payload}`.
fn case<'a>(value: &'a Value, at: &str) -> Form<(&'a str, Option<&'a Value>)> {
    match value {
        Value::String(case) => Ok((case, None)),
        Value::Object(map) if map.len() == 1 => {
            let (case, payload) = map.iter().next().expect("one member");
            Ok((case, Some(payload)))
        }
        _ => Err(format!("{at} must be a case")),
    }
}

fn unit<'a>(value: &'a Value, at: &str, cases: &[&'a str]) -> Form<&'a str> {
    match case(value, at)? {
        (case, None) if cases.contains(&case) => Ok(case),
        (case, _) => Err(format!("{at}: '{case}' is not a case")),
    }
}

fn payload<'a>(case: (&str, Option<&'a Value>), at: &str) -> Form<&'a Value> {
    case.1.ok_or(format!("{at}: '{}' carries a value", case.0))
}

pub fn request(value: &Value, at: &str) -> Form<Request> {
    let f = record(
        value,
        at,
        &["model", "system", "messages", "tools", "provider-tools", "max-tokens", "temperature", "options"],
    )?;
    Ok(Request {
        model: f.string("model")?,
        system: f.opt_string("system")?,
        messages: f.list("messages", message)?,
        tools: f.opt_list("tools", tool)?,
        provider_tools: f.opt_list("provider-tools", string)?,
        max_tokens: f.opt_u64("max-tokens")?,
        temperature: f
            .opt("temperature")
            .map(|v| v.as_f64().ok_or(format!("{} must be a number", f.at("temperature"))))
            .transpose()?,
        options: f.opt_list("options", setting)?,
    })
}

pub fn message(value: &Value, at: &str) -> Form<Message> {
    let f = record(value, at, &["role", "content"])?;
    let role = match unit(f.get("role")?, &f.at("role"), &["user", "assistant", "tool"])? {
        "user" => Role::User,
        "assistant" => Role::Assistant,
        _ => Role::Tool,
    };
    Ok(Message {
        role,
        content: f.list("content", block)?,
    })
}

fn block(value: &Value, at: &str) -> Form<Block> {
    let case = case(value, at)?;
    let inner = payload(case, at)?;
    let at = format!("{at}.{}", case.0);
    Ok(match case.0 {
        "text" => Block::Text(string(inner, &at)?),
        "image" => {
            let f = record(inner, &at, &["media-type", "data"])?;
            Block::Image(Image {
                media_type: f.string("media-type")?,
                data: f.string("data")?,
            })
        }
        "document" => {
            let f = record(inner, &at, &["media-type", "data", "filename"])?;
            Block::Document(Document {
                media_type: f.string("media-type")?,
                data: f.string("data")?,
                filename: f.opt_string("filename")?,
            })
        }
        "tool-call" => Block::ToolCall(tool_call(inner, &at)?),
        "tool-result" => {
            let f = record(inner, &at, &["tool-call-id", "name", "content", "is-error"])?;
            Block::ToolResult(ToolResult {
                tool_call_id: f.string("tool-call-id")?,
                name: f.string("name")?,
                content: f.string("content")?,
                is_error: f.opt("is-error").map(|_| f.bool("is-error")).transpose()?,
            })
        }
        other => return Err(format!("{at}: '{other}' is not a case")),
    })
}

fn tool_call(value: &Value, at: &str) -> Form<ToolCall> {
    let f = record(value, at, &["id", "name", "arguments", "provider-data"])?;
    Ok(ToolCall {
        id: f.string("id")?,
        name: f.string("name")?,
        arguments: f.string("arguments")?,
        provider_data: f.opt_string("provider-data")?,
    })
}

fn tool(value: &Value, at: &str) -> Form<Tool> {
    let f = record(value, at, &["name", "description", "parameters"])?;
    Ok(Tool {
        name: f.string("name")?,
        description: f.string("description")?,
        parameters: f.string("parameters")?,
    })
}

fn setting(value: &Value, at: &str) -> Form<Setting> {
    let f = record(value, at, &["name", "value"])?;
    Ok(Setting {
        name: f.string("name")?,
        value: option_value(f.get("value")?, &f.at("value"))?,
    })
}

fn option_value(value: &Value, at: &str) -> Form<OptionValue> {
    let case = case(value, at)?;
    let inner = payload(case, at)?;
    Ok(match case.0 {
        "string" => OptionValue::String(string(inner, at)?),
        "integer" => OptionValue::Integer(inner.as_i64().ok_or(format!("{at} must be an s64"))?),
        "boolean" => OptionValue::Boolean(inner.as_bool().ok_or(format!("{at} must be a boolean"))?),
        other => return Err(format!("{at}: '{other}' is not a case")),
    })
}

fn response(value: &Value, at: &str) -> Form<Response> {
    let f = record(value, at, &["model", "content", "stop-reason", "usage"])?;
    let stop = unit(
        f.get("stop-reason")?,
        &f.at("stop-reason"),
        &["end-turn", "tool-call", "max-tokens", "content-filter", "other"],
    )?;
    let usage = record(f.get("usage")?, &f.at("usage"), &[
        "input-tokens",
        "output-tokens",
        "cache-read-tokens",
        "cache-write-tokens",
    ])?;
    Ok(Response {
        model: f.string("model")?,
        content: f.list("content", |v, at| {
            let case = case(v, at)?;
            let inner = payload(case, at)?;
            match case.0 {
                "text" => Ok(AnswerBlock::Text(string(inner, at)?)),
                "tool-call" => Ok(AnswerBlock::ToolCall(tool_call(inner, at)?)),
                other => Err(format!("{at}: '{other}' is not a case")),
            }
        })?,
        stop_reason: match stop {
            "end-turn" => StopReason::EndTurn,
            "tool-call" => StopReason::ToolCall,
            "max-tokens" => StopReason::MaxTokens,
            "content-filter" => StopReason::ContentFilter,
            _ => StopReason::Other,
        },
        usage: Usage {
            input_tokens: usage.u64("input-tokens")?,
            output_tokens: usage.u64("output-tokens")?,
            cache_read_tokens: usage.u64("cache-read-tokens")?,
            cache_write_tokens: usage.u64("cache-write-tokens")?,
        },
    })
}

const DECLINE_KINDS: &[DeclineKind] = &[
    DeclineKind::InvalidRequest,
    DeclineKind::SecretDenied,
    DeclineKind::Authentication,
    DeclineKind::RateLimited,
    DeclineKind::Overloaded,
    DeclineKind::ProviderError,
    DeclineKind::IncompleteStream,
    DeclineKind::UnknownModel,
];

fn declined(value: &Value, at: &str) -> Form<Declined> {
    let f = record(value, at, &["kind", "message", "provider"])?;
    let names: Vec<&str> = DECLINE_KINDS.iter().map(|k| decline_kind(*k)).collect();
    let kind = unit(f.get("kind")?, &f.at("kind"), &names)?;
    Ok(Declined {
        kind: *DECLINE_KINDS
            .iter()
            .find(|k| decline_kind(**k) == kind)
            .expect("a listed kind"),
        message: f.string("message")?,
        provider: f.opt_string("provider")?,
    })
}

fn description(value: &Value, at: &str) -> Form<Description> {
    let f = record(value, at, &[
        "provider",
        "tools",
        "provider-tools",
        "media-types",
        "streaming",
        "default-max-tokens",
        "options",
        "model",
    ])?;
    Ok(Description {
        provider: f.string("provider")?,
        tools: f.bool("tools")?,
        provider_tools: strings(f.get("provider-tools")?, &f.at("provider-tools"))?,
        media_types: strings(f.get("media-types")?, &f.at("media-types"))?,
        streaming: f.bool("streaming")?,
        default_max_tokens: f.opt_u64("default-max-tokens")?,
        options: f.opt_list("options", |v, at| {
            let o = record(v, at, &["name", "kind", "default"])?;
            let kind_at = o.at("kind");
            let kind = case(o.get("kind")?, &kind_at)?;
            Ok(OptionDeclaration {
                name: o.string("name")?,
                kind: match kind {
                    ("enum", Some(values)) => OptionKind::Enum(strings(values, &kind_at)?),
                    ("string", None) => OptionKind::String,
                    ("integer", None) => OptionKind::Integer,
                    ("boolean", None) => OptionKind::Boolean,
                    (other, _) => return Err(format!("{kind_at}: '{other}' is not a case")),
                },
                default: o.opt("default").map(|v| option_value(v, &o.at("default"))).transpose()?,
            })
        })?,
        model: f
            .opt("model")
            .map(|v| {
                let m = record(v, &f.at("model"), &[
                    "id",
                    "context-window",
                    "max-output-tokens",
                    "max-input-tokens",
                ])?;
                Ok::<_, String>(ModelLimits {
                    id: m.string("id")?,
                    context_window: m.u64("context-window")?,
                    max_output_tokens: m.opt_u64("max-output-tokens")?,
                    max_input_tokens: m.opt_u64("max-input-tokens")?,
                })
            })
            .transpose()?,
    })
}

fn model(value: &Value, at: &str) -> Form<Model> {
    let f = record(value, at, &["id", "name", "context-window", "max-output-tokens"])?;
    Ok(Model {
        id: f.string("id")?,
        name: f.string("name")?,
        context_window: f.opt_u64("context-window")?,
        max_output_tokens: f.opt_u64("max-output-tokens")?,
    })
}

/// A `result`: `{"ok": …}` or `{"err": …}`.
fn result<T, E>(
    value: &Value,
    ok: impl Fn(&Value, &str) -> Form<T>,
    err: impl Fn(&Value, &str) -> Form<E>,
) -> Form<Result<T, E>> {
    match case(value, "result")? {
        ("ok", Some(v)) => ok(v, "result.ok").map(Ok),
        ("err", Some(v)) => err(v, "result.err").map(Err),
        (other, _) => Err(format!("result: '{other}' is not a case")),
    }
}

// ---------------------------------------------------------------------------
// Writing: every member written, a none as `null`
// ---------------------------------------------------------------------------

fn write_result<T, E>(result: &Result<T, E>, ok: impl Fn(&T) -> Value, err: impl Fn(&E) -> Value) -> Value {
    match result {
        Ok(v) => json!({"ok": ok(v)}),
        Err(e) => json!({"err": err(e)}),
    }
}

fn write_tool_call(call: &ToolCall) -> Value {
    json!({"id": call.id, "name": call.name, "arguments": call.arguments, "provider-data": call.provider_data})
}

pub fn write_response(response: &Response) -> Value {
    json!({
        "model": response.model,
        "content": response.content.iter().map(|block| match block {
            AnswerBlock::Text(text) => json!({"text": text}),
            AnswerBlock::ToolCall(call) => json!({"tool-call": write_tool_call(call)}),
        }).collect::<Vec<_>>(),
        "stop-reason": match response.stop_reason {
            StopReason::EndTurn => "end-turn",
            StopReason::ToolCall => "tool-call",
            StopReason::MaxTokens => "max-tokens",
            StopReason::ContentFilter => "content-filter",
            StopReason::Other => "other",
        },
        "usage": {
            "input-tokens": response.usage.input_tokens,
            "output-tokens": response.usage.output_tokens,
            "cache-read-tokens": response.usage.cache_read_tokens,
            "cache-write-tokens": response.usage.cache_write_tokens,
        },
    })
}

pub fn write_declined(declined: &Declined) -> Value {
    json!({"kind": decline_kind(declined.kind), "message": declined.message, "provider": declined.provider})
}

fn write_option_value(value: &OptionValue) -> Value {
    match value {
        OptionValue::String(s) => json!({"string": s}),
        OptionValue::Integer(i) => json!({"integer": i}),
        OptionValue::Boolean(b) => json!({"boolean": b}),
    }
}

pub fn write_description(d: &Description) -> Value {
    json!({
        "provider": d.provider,
        "tools": d.tools,
        "provider-tools": d.provider_tools,
        "media-types": d.media_types,
        "streaming": d.streaming,
        "default-max-tokens": d.default_max_tokens,
        "options": d.options.as_ref().map(|options| options.iter().map(|o| json!({
            "name": o.name,
            "kind": match &o.kind {
                OptionKind::Enum(values) => json!({"enum": values}),
                OptionKind::String => json!("string"),
                OptionKind::Integer => json!("integer"),
                OptionKind::Boolean => json!("boolean"),
            },
            "default": o.default.as_ref().map(write_option_value),
        })).collect::<Vec<_>>()),
        "model": d.model.as_ref().map(|m| json!({
            "id": m.id,
            "context-window": m.context_window,
            "max-output-tokens": m.max_output_tokens,
            "max-input-tokens": m.max_input_tokens,
        })),
    })
}

pub fn write_models(models: &[Model]) -> Value {
    models
        .iter()
        .map(|m| json!({"id": m.id, "name": m.name, "context-window": m.context_window, "max-output-tokens": m.max_output_tokens}))
        .collect()
}

// ---------------------------------------------------------------------------
// The shared vector
// ---------------------------------------------------------------------------

const CHAT: &str = "model:chat/chat@1.0.0#chat";
const DESCRIBE: &str = "model:chat/chat@1.0.0#describe";
const MODELS: &str = "model:chat/chat@1.0.0#models";

fn vector() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../../../../../tests/fixtures/model_chat.json");
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("{path}: {e}"));
    serde_json::from_str(&text).expect("the vector is JSON")
}

fn section(name: &str) -> Vec<Value> {
    let cases = vector()[name].as_array().cloned().unwrap_or_default();
    assert!(!cases.is_empty(), "the vector's {name} is empty, so nothing would be checked");
    cases
}

/// A function's result as its JSON form, read and written back.
fn round_trip(function: &str, value: &Value) -> Form<Value> {
    Ok(match function {
        CHAT => write_result(&result(value, response, declined)?, write_response, write_declined),
        DESCRIBE => write_result(&result(value, description, declined)?, write_description, write_declined),
        MODELS => write_result(&result(value, |v, at| list(v, at, model), declined)?, |m| write_models(m), write_declined),
        other => return Err(format!("{other} is not a function of model:chat")),
    })
}

/// A call's answer, as its JSON form, from a host that answers whatever it
/// is asked: a chat with a short answer, the model listing with the model
/// asked about.
fn answer(function: &str, args: &Value, why: &str) -> Value {
    let fake = Fake::new();
    match function {
        CHAT => {
            let f = record(args, "args", &["request"]).unwrap();
            let request = request(f.get("request").unwrap(), "args.request").unwrap_or_else(|e| panic!("{why}: {e}"));
            fake.reply(200, Script::whole(testing::answered()));
            let answer = run(&fake, chat::chat(&fake, request));
            write_result(&answer, write_response, write_declined)
        }
        DESCRIBE => {
            let f = record(args, "args", &["model"]).unwrap();
            let model = f.opt_string("model").unwrap();
            fake.reply(200, Script::whole(testing::listing(&[model.as_deref().unwrap_or("none")])));
            let answer = run(&fake, chat::describe(&fake, model));
            write_result(&answer, write_description, write_declined)
        }
        MODELS => {
            record(args, "args", &[]).unwrap();
            fake.reply(200, Script::whole(testing::listing(&["gpt-5.2", "gpt-5.2-mini"])));
            let answer = run(&fake, chat::models(&fake));
            write_result(&answer, |m| write_models(m), write_declined)
        }
        other => panic!("{why}: {other} is not a function of model:chat"),
    }
}

#[test]
fn every_call_aqua_makes_is_accepted_and_answered() {
    for call in section("calls") {
        let why = call["why"].as_str().unwrap();
        let function = call["function"].as_str().unwrap();
        let answered = answer(function, &call["args"], why);
        assert!(answered.get("ok").is_some(), "{why}: {answered}");
        // What the reagent answered reads back as its function's result.
        assert_eq!(round_trip(function, &answered), Ok(answered.clone()), "{why}");
    }
}

#[test]
fn every_result_aqua_reads_is_a_result_of_its_function() {
    for case in section("results") {
        let why = case["why"].as_str().unwrap();
        let function = case["function"].as_str().unwrap();
        assert_eq!(round_trip(function, &case["result"]), Ok(case["result"].clone()), "{why}");
    }
}

#[test]
fn every_normalized_message_is_one_the_reagent_reads() {
    for case in section("normalizations") {
        let why = case["why"].as_str().unwrap();
        let message = message(&case["json_form"], "json_form").unwrap_or_else(|e| panic!("{why}: {e}"));
        let request = Request {
            model: "gpt-5.2".into(),
            system: None,
            messages: vec![message],
            tools: None,
            provider_tools: None,
            max_tokens: None,
            temperature: None,
            options: None,
        };
        assert!(chat::check(request).is_ok(), "{why}");
    }
}

#[test]
fn a_document_off_the_form_is_refused_naming_its_member() {
    let request = |value: Value| request(&value, "request").err();
    let user = json!([{"role": "user", "content": [{"text": "hi"}]}]);
    assert_eq!(request(json!({"model": "m", "messages": user, "stream": true})), Some("request.stream is not a member".into()));
    assert_eq!(request(json!({"model": "m", "messages": [{"role": "user", "content": "hi"}]})), Some("request.messages[0].content must be an array".into()));
    assert_eq!(request(json!({"model": "m", "messages": user, "max-tokens": 1.5})), Some("request.max-tokens must be an integer in u64's range".into()));
    assert_eq!(request(json!({"messages": user})), Some("request.model is required".into()));
}
