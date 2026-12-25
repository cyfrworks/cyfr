// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `model:chat@1.0.0`: what Aqua asks a model reagent and is answered, as
//! the functions of its WIT are called from JSON (`model_chat.json`).
//!
//! Two forms meet here. A reagent's is typed and closed: these types, each
//! member spelt as WIT spells it. A stored message is `message`'s, whose
//! blocks name their own type, and the options a reagent declares and a
//! request sets are `declared`'s and `settings`'.

use std::fmt;

use serde::{Deserialize, Serialize};

use crate::json::{self, Float, Members, Value};
use crate::object_only;

/// Answers one request.
pub const CHAT: &str = "model:chat/chat@1.0.0#chat";
/// Says what the reagent, or one of its models, can do.
pub const DESCRIBE: &str = "model:chat/chat@1.0.0#describe";
/// Lists the models its key reaches.
pub const MODELS: &str = "model:chat/chat@1.0.0#models";

/// Records of what people and models said: each prints as its name alone.
macro_rules! records {
    ($($(#[$doc:meta])* $name:ident { $($(#[$field_doc:meta])* $field:ident: $ty:ty,)+ })+) => {$(
        $(#[$doc])*
        #[derive(Clone, PartialEq, Serialize, Deserialize)]
        #[serde(remote = "Self", rename_all = "kebab-case", deny_unknown_fields)]
        pub struct $name {
            $($(#[$field_doc])* pub $field: $ty,)+
        }

        object_only!($name);

        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(stringify!($name))
            }
        }
    )+};
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Role {
    User,
    Assistant,
    Tool,
}

/// One piece of a message.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Block {
    Text(String),
    Image(Image),
    Document(Document),
    ToolCall(ToolCall),
    ToolResult(ToolResult),
}

/// One piece of an answer.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AnswerBlock {
    Text(String),
    ToolCall(ToolCall),
}

macro_rules! kinds_alone {
    ($($name:ident { $($case:ident)+ })+) => {$(
        /// Which kind it is and never what it holds.
        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(match self {
                    $(Self::$case(_) => stringify!($case),)+
                })
            }
        }
    )+};
}

kinds_alone! {
    Block { Text Image Document ToolCall ToolResult }
    AnswerBlock { Text ToolCall }
}

/// What an option may be set to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum OptionValue {
    String(String),
    Integer(i64),
    Boolean(bool),
}

/// What an option is, and for an `enum` its values.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum OptionKind {
    Enum(Vec<String>),
    String,
    Integer,
    Boolean,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum StopReason {
    EndTurn,
    ToolCall,
    MaxTokens,
    ContentFilter,
    Other,
}

/// Why a reagent did not answer. That is its result, not a failed run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum DeclineKind {
    InvalidRequest,
    SecretDenied,
    Authentication,
    RateLimited,
    Overloaded,
    ProviderError,
    IncompleteStream,
    UnknownModel,
}

records! {
    Image {
        media_type: String,
        /// Base64.
        data: String,
    }

    Document {
        media_type: String,
        /// Base64.
        data: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        filename: Option<String>,
    }

    /// A call the model asks for.
    ToolCall {
        id: String,
        name: String,
        /// The arguments, as JSON text.
        arguments: String,
        /// The provider's own, given back to it with the call's result.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        provider_data: Option<String>,
    }

    ToolResult {
        tool_call_id: String,
        name: String,
        content: String,
        /// Left out, it is false.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        is_error: Option<bool>,
    }

    Message {
        role: Role,
        content: Vec<Block>,
    }

    /// A tool the model may call.
    Tool {
        name: String,
        description: String,
        /// Its arguments' JSON Schema, as JSON text.
        parameters: String,
    }

    /// One option a request sets.
    Setting {
        name: String,
        value: OptionValue,
    }

    /// What `CHAT` is asked.
    Request {
        model: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        system: Option<String>,
        messages: Vec<Message>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tools: Option<Vec<Tool>>,
        /// Tools the provider runs itself, by its names.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        provider_tools: Option<Vec<String>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_tokens: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        temperature: Option<Float>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        options: Option<Vec<Setting>>,
    }

    Usage {
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
    }

    /// What `CHAT` answers.
    Response {
        model: String,
        content: Vec<AnswerBlock>,
        stop_reason: StopReason,
        usage: Usage,
    }

    Declined {
        kind: DeclineKind,
        message: String,
        /// What the provider said, as JSON text.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        provider: Option<String>,
    }

    /// One option a reagent declares.
    OptionDeclaration {
        name: String,
        kind: OptionKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        default: Option<OptionValue>,
    }

    ModelLimits {
        id: String,
        context_window: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_output_tokens: Option<u64>,
        /// Where the provider bounds the input on its own.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_input_tokens: Option<u64>,
    }

    /// What `DESCRIBE` answers.
    Description {
        provider: String,
        tools: bool,
        provider_tools: Vec<String>,
        media_types: Vec<String>,
        streaming: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        default_max_tokens: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        options: Option<Vec<OptionDeclaration>>,
        /// Of the model it was asked about.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<ModelLimits>,
    }

    /// One of what `MODELS` answers.
    Model {
        id: String,
        name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        context_window: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_output_tokens: Option<u64>,
    }

    ChatArgs {
        request: Request,
    }

    DescribeArgs {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
    }
}

/// A `result` of a function: what it answers, or why the reagent declined.
#[derive(Deserialize)]
#[serde(rename_all = "kebab-case")]
enum Answered<T> {
    Ok(T),
    Err(Declined),
}

/// An answer that is none of the function's: the reagent is not the
/// interface it says it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unanswerable;

fn read<T: for<'de> Deserialize<'de>>(answer: &str) -> Result<Result<T, Declined>, Unanswerable> {
    match serde_json::from_str(answer) {
        Ok(Answered::Ok(answer)) => Ok(Ok(answer)),
        Ok(Answered::Err(declined)) => Ok(Err(declined)),
        Err(_) => Err(Unanswerable),
    }
}

/// What `CHAT` answered, as JSON text.
pub fn read_chat(answer: &str) -> Result<Result<Response, Declined>, Unanswerable> {
    read(answer)
}

/// What `DESCRIBE` answered, as JSON text.
pub fn read_description(answer: &str) -> Result<Result<Description, Declined>, Unanswerable> {
    read(answer)
}

/// What `MODELS` answered, as JSON text.
pub fn read_models(answer: &str) -> Result<Result<Vec<Model>, Declined>, Unanswerable> {
    read(answer)
}

/// The member of a document that is not what it may be: `options[1].kind`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InvalidMember(pub String);

fn invalid<T>(member: impl Into<String>) -> Result<T, InvalidMember> {
    Err(InvalidMember(member.into()))
}

/// The options a reagent's description declares under `options`, each an
/// object of `name`, `kind`, an enum's `values` and perhaps a `default`.
pub fn declared(description: &Value) -> Result<Vec<OptionDeclaration>, InvalidMember> {
    let Some(options) = description.get("options") else {
        return Ok(Vec::new());
    };
    let Some(options) = options.as_list() else {
        return invalid("options");
    };
    let mut declared: Vec<OptionDeclaration> = Vec::new();
    for (index, option) in options.iter().enumerate() {
        let at = format!("options[{index}]");
        let option = declaration(option).map_err(|member| match member {
            None => InvalidMember(at.clone()),
            Some(member) => InvalidMember(format!("{at}.{member}")),
        })?;
        if declared.iter().any(|before| before.name == option.name) {
            return invalid(format!("{at}.name"));
        }
        declared.push(option);
    }
    Ok(declared)
}

/// One declared option, or the member of it that is wrong: none when it is
/// no object at all.
fn declaration(option: &Value) -> Result<OptionDeclaration, Option<String>> {
    let wrong = |member: &str| Some(member.to_owned());
    let members = option.as_object().ok_or(None)?;
    let known = |name: &&str| matches!(*name, "name" | "kind" | "values" | "default");
    if let Some(name) = members.names().find(|name| !known(name)) {
        return Err(wrong(name));
    }
    let named = |member: &str| members.get(member).and_then(Value::as_text);
    let name = named("name")
        .filter(|name| !name.is_empty())
        .ok_or_else(|| wrong("name"))?;
    let values = members.get("values");
    let kind = match named("kind") {
        Some("enum") => {
            let values = values.and_then(distinct).ok_or_else(|| wrong("values"))?;
            OptionKind::Enum(values)
        }
        Some("string") => OptionKind::String,
        Some("integer") => OptionKind::Integer,
        Some("boolean") => OptionKind::Boolean,
        _ => return Err(wrong("kind")),
    };
    if values.is_some() && !matches!(kind, OptionKind::Enum(_)) {
        return Err(wrong("values"));
    }
    let default = members
        .get("default")
        .map(|value| kind.value(value).ok_or_else(|| wrong("default")))
        .transpose()?;
    Ok(OptionDeclaration {
        name: name.to_owned(),
        kind,
        default,
    })
}

/// A list of texts, none empty and none twice, of which there is one at
/// least.
fn distinct(value: &Value) -> Option<Vec<String>> {
    let mut texts: Vec<String> = Vec::new();
    for value in value.as_list()? {
        let text = value.as_text().filter(|text| !text.is_empty())?;
        if texts.iter().any(|before| before == text) {
            return None;
        }
        texts.push(text.to_owned());
    }
    (!texts.is_empty()).then_some(texts)
}

impl OptionKind {
    /// `value` as a value of this kind.
    fn value(&self, value: &Value) -> Option<OptionValue> {
        match (self, value) {
            (Self::Enum(values), Value::Text(text)) => values
                .contains(text)
                .then(|| OptionValue::String(text.clone())),
            (Self::String, Value::Text(text)) => Some(OptionValue::String(text.clone())),
            (Self::Integer, Value::Integer(integer)) => integer.as_i64().map(OptionValue::Integer),
            (Self::Boolean, Value::Bool(value)) => Some(OptionValue::Boolean(*value)),
            (Self::Enum(_) | Self::String | Self::Integer | Self::Boolean, _) => None,
        }
    }
}

/// The options `request` sets under `options`, an object by their names.
/// Each is one the reagent declares, set to a value of its kind.
pub fn settings(
    request: &Value,
    declared: &[OptionDeclaration],
) -> Result<Vec<Setting>, InvalidMember> {
    let Some(options) = request.get("options") else {
        return Ok(Vec::new());
    };
    let Some(options) = options.as_object() else {
        return invalid("options");
    };
    let setting = |(name, value): (&str, &Value)| {
        let option = declared.iter().find(|option| option.name == name);
        match option.and_then(|option| option.kind.value(value)) {
            Some(value) => Ok(Setting {
                name: name.to_owned(),
                value,
            }),
            None => invalid(format!("options.{name}")),
        }
    };
    options.iter().map(setting).collect()
}

/// The typed form of a stored message: `role`, and a `content` that is text
/// or a list of blocks, each naming its `type`.
pub fn message(value: &Value) -> Result<Message, InvalidMember> {
    let role = match value.get("role").and_then(Value::as_text) {
        Some("user") => Role::User,
        Some("assistant") => Role::Assistant,
        Some("tool") => Role::Tool,
        _ => return invalid("role"),
    };
    let extra = value.as_object().is_none_or(|members| members.len() != 2);
    let content = match value.get("content") {
        Some(Value::Text(text)) => vec![Block::Text(text.clone())],
        Some(Value::List(blocks)) => blocks
            .iter()
            .enumerate()
            .map(|(index, value)| block(value).ok_or(InvalidMember(format!("content[{index}]"))))
            .collect::<Result<_, _>>()?,
        _ => return invalid("content"),
    };
    if extra {
        return invalid("message");
    }
    Ok(Message { role, content })
}

fn block(value: &Value) -> Option<Block> {
    let mut members = value.as_object()?.clone();
    let kind = take_text(&mut members, "type")?;
    let block = match kind.as_str() {
        "text" => Block::Text(take_text(&mut members, "text")?),
        "image" => Block::Image(Image {
            media_type: take_text(&mut members, "media_type")?,
            data: take_text(&mut members, "data")?,
        }),
        "document" => Block::Document(Document {
            media_type: take_text(&mut members, "media_type")?,
            data: take_text(&mut members, "data")?,
            filename: match members.remove("filename") {
                None => None,
                Some(Value::Text(name)) => Some(name),
                Some(_) => return None,
            },
        }),
        "tool_call" => Block::ToolCall(ToolCall {
            id: take_text(&mut members, "id")?,
            name: take_text(&mut members, "name")?,
            arguments: take_document(&mut members, "arguments")?,
            provider_data: match members.contains_key("provider_data") {
                true => Some(take_document(&mut members, "provider_data")?),
                false => None,
            },
        }),
        "tool_result" => Block::ToolResult(ToolResult {
            tool_call_id: take_text(&mut members, "tool_call_id")?,
            name: take_text(&mut members, "name")?,
            content: take_text(&mut members, "content")?,
            is_error: match members.remove("is_error") {
                None => None,
                Some(value) => Some(value.as_bool()?),
            },
        }),
        _ => return None,
    };
    members.is_empty().then_some(block)
}

fn take_text(members: &mut Members, name: &str) -> Option<String> {
    match members.remove(name)? {
        Value::Text(text) => Some(text),
        Value::Null
        | Value::Bool(_)
        | Value::Integer(_)
        | Value::Float(_)
        | Value::List(_)
        | Value::Object(_) => None,
    }
}

/// An object, as the JSON text a reagent is handed.
fn take_document(members: &mut Members, name: &str) -> Option<String> {
    let value = members.remove(name)?;
    value.as_object()?;
    Some(json::write(&value))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{text, vectors};

    type Json = serde_json::Value;

    fn value(json: &Json) -> Value {
        json::read(json.to_string().as_bytes()).unwrap()
    }

    /// `json` without the members that are `null`, which is how an option
    /// that is left out is written.
    fn stated(json: &Json) -> Json {
        match json {
            Json::Object(members) => members
                .iter()
                .filter(|(_, value)| !value.is_null())
                .map(|(name, value)| (name.clone(), stated(value)))
                .collect::<serde_json::Map<_, _>>()
                .into(),
            Json::Array(items) => items.iter().map(stated).collect(),
            Json::Null | Json::Bool(_) | Json::Number(_) | Json::String(_) => json.clone(),
        }
    }

    fn written<T: Serialize>(value: &T) -> Json {
        serde_json::to_value(value).unwrap()
    }

    #[test]
    fn model_chat_calls() {
        for case in vectors("model_chat").cases("calls") {
            let args = case["args"].to_string();
            let read = match text(&case["function"]) {
                CHAT => written(&serde_json::from_str::<ChatArgs>(&args).unwrap()),
                DESCRIBE => written(&serde_json::from_str::<DescribeArgs>(&args).unwrap()),
                MODELS => {
                    assert_eq!(args, "{}");
                    continue;
                }
                other => panic!("{other}"),
            };
            assert_eq!(read, stated(&case["args"]), "{}", case["why"]);
        }
    }

    #[test]
    fn model_chat_results() {
        fn said<T: Serialize>(read: Result<Result<T, Declined>, Unanswerable>) -> Json {
            match read.unwrap() {
                Ok(answer) => serde_json::json!({ "ok": answer }),
                Err(declined) => serde_json::json!({ "err": declined }),
            }
        }
        for case in vectors("model_chat").cases("results") {
            let answer = case["result"].to_string();
            let read = match text(&case["function"]) {
                CHAT => said(read_chat(&answer)),
                DESCRIBE => said(read_description(&answer)),
                MODELS => said(read_models(&answer)),
                other => panic!("{other}"),
            };
            assert_eq!(read, stated(&case["result"]), "{}", case["why"]);
        }
    }

    #[test]
    fn an_answer_of_another_shape_is_none() {
        let whole = r#"{"ok":[{"id":"m","name":"M"}]}"#;
        assert!(read_models(whole).is_ok());
        for answer in [
            r#"{"ok":[["m","M"]]}"#,
            r#"{"ok":[{"id":"m","name":"M","price":1}]}"#,
            r#"{"ok":[{"id":"m"}]}"#,
            r#"{"ok":[],"err":{"kind":"overloaded","message":""}}"#,
            r#"{"err":{"kind":"tired","message":""}}"#,
            r#"[]"#,
            "null",
        ] {
            assert_eq!(read_models(answer), Err(Unanswerable), "{answer}");
        }
    }

    /// `option` as the typed form declares it.
    fn typed(option: &Json) -> Json {
        let of = |value: &Json| {
            let kind = if value.is_string() {
                "string"
            } else if value.is_boolean() {
                "boolean"
            } else {
                "integer"
            };
            serde_json::json!({ kind: value })
        };
        let kind = match option.get("values") {
            Some(values) => serde_json::json!({ "enum": values }),
            None => option["kind"].clone(),
        };
        let mut typed = serde_json::json!({ "name": option["name"], "kind": kind });
        if let Some(default) = option.get("default") {
            typed["default"] = of(default);
        }
        typed
    }

    #[test]
    fn model_chat_options() {
        let vectors = vectors("model_chat");
        vectors.assert_sections(
            &[
                "option_kinds",
                "valid_describes",
                "invalid_describes",
                "valid_chat_requests",
                "invalid_chat_requests",
                "calls",
                "results",
                "normalizations",
            ],
            &[],
        );
        let kinds = [
            OptionKind::Enum(vec![]),
            OptionKind::String,
            OptionKind::Integer,
            OptionKind::Boolean,
        ]
        .map(|kind| {
            let kind = written(&kind);
            let of_values = kind
                .as_object()
                .and_then(|kind| kind.keys().next().cloned());
            of_values.unwrap_or_else(|| text(&kind).to_owned())
        });
        assert_eq!(vectors.texts("option_kinds"), kinds);
        for case in vectors.cases("valid_describes") {
            let declared = declared(&value(&case["describe"])).unwrap();
            let expected: Vec<_> = case["options"]
                .as_array()
                .unwrap()
                .iter()
                .map(typed)
                .collect();
            assert_eq!(written(&declared), Json::Array(expected), "{}", case["why"]);
        }
        for case in vectors.cases("invalid_describes") {
            assert_eq!(
                declared(&value(&case["describe"])),
                invalid(text(&case["member"])),
                "{}",
                case["why"]
            );
        }
        let requests = |section: &str| {
            let cases = vectors.cases(section).iter();
            cases.map(|case| {
                let options = serde_json::json!({ "options": case["declared"] });
                let declared = declared(&value(&options)).unwrap();
                (case, settings(&value(&case["request"]), &declared))
            })
        };
        for (case, set) in requests("valid_chat_requests") {
            let set = set.unwrap();
            let given = case["request"].get("options").and_then(Json::as_object);
            assert_eq!(set.len(), given.map_or(0, |given| given.len()));
            for setting in set {
                let given = typed(&serde_json::json!({
                    "name": setting.name, "kind": "", "default": given.unwrap()[&setting.name],
                }));
                assert_eq!(written(&setting.value), given["default"], "{}", case["why"]);
            }
        }
        for (case, set) in requests("invalid_chat_requests") {
            assert_eq!(set, invalid(text(&case["member"])), "{}", case["why"]);
        }
    }

    #[test]
    fn model_chat_normalizations() {
        for case in vectors("model_chat").cases("normalizations") {
            let message = message(&value(&case["grammar"])).unwrap();
            assert_eq!(written(&message), case["json_form"], "{}", case["why"]);
        }
    }

    #[test]
    fn a_stored_message_is_closed() {
        for (stored, member) in [
            (
                serde_json::json!({ "role": "system", "content": "x" }),
                "role",
            ),
            (serde_json::json!({ "role": "user" }), "content"),
            (
                serde_json::json!({ "role": "user", "content": 1 }),
                "content",
            ),
            (
                serde_json::json!({ "role": "user", "content": "x", "at": 1 }),
                "message",
            ),
            (
                serde_json::json!({ "role": "user", "content": [
                    { "type": "text", "text": "x" }, { "type": "video", "data": "" }
                ] }),
                "content[1]",
            ),
            (
                serde_json::json!({ "role": "user", "content": [
                    { "type": "text", "text": "x", "bold": true }
                ] }),
                "content[0]",
            ),
            (
                serde_json::json!({ "role": "assistant", "content": [
                    { "type": "tool_call", "id": "1", "name": "n", "arguments": "{}" }
                ] }),
                "content[0]",
            ),
        ] {
            assert_eq!(message(&value(&stored)), invalid(member), "{stored}");
        }
    }

    #[test]
    fn nothing_that_was_said_is_printed() {
        let message = Message {
            role: Role::User,
            content: vec![Block::Text("between us".into())],
        };
        assert_eq!(
            format!("{message:?} {:?}", message.content),
            "Message [Text]"
        );
    }
}
