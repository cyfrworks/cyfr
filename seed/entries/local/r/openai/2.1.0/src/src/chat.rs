// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The interface's three functions, as both providers answer them: a chat
//! request checked before any request is made, then streamed to the
//! provider and assembled into the answer; what the reagent can do; and
//! the models the key reaches. The provider's own shapes are built and
//! read in its module (`crate::provider`) and never leave it.

use serde_json::Value;

use crate::cyfr::host::http::{Method, Request as HttpRequest};
use crate::cyfr::host::types::Error;
use crate::exports::model::chat::chat::{
    Block, DeclineKind, Declined, Description, Model, Request, Response, Role, StopReason,
};
use crate::host::{Body, Host};
use crate::provider;
use crate::stream::{self, Deltas, Outcome};

/// The need every request names as its connection. CYFR attaches the key
/// bound to it, so the reagent never holds the key and no request it
/// builds carries one.
pub const CONNECTION: &str = "api_key";

/// The `max-tokens` a request that sets none is sent with.
pub const DEFAULT_MAX_TOKENS: u64 = 16_384;

pub const PROVIDER_TOOLS: &[&str] = &["web_search"];

pub const MEDIA_TYPES: &[&str] = &[
    "image/jpeg",
    "image/png",
    "image/gif",
    "image/webp",
    "application/pdf",
];

// ---------------------------------------------------------------------------
// A checked request
// ---------------------------------------------------------------------------

/// A chat request the reagent accepted, its JSON texts read.
pub struct Chat {
    pub model: String,
    pub system: Option<String>,
    pub messages: Vec<Message>,
    pub tools: Vec<Tool>,
    pub provider_tools: Vec<String>,
    pub max_tokens: u64,
    pub temperature: Option<f64>,
}

pub struct Message {
    pub role: Role,
    pub content: Vec<Part>,
}

// A provider maps the members its API carries; the rest ride along.
#[allow(dead_code)]
pub enum Part {
    Text(String),
    Image {
        media_type: String,
        data: String,
    },
    Document {
        media_type: String,
        data: String,
        filename: Option<String>,
    },
    ToolCall {
        id: String,
        name: String,
        arguments: Value,
        provider_data: Option<Value>,
    },
    ToolResult {
        tool_call_id: String,
        name: String,
        content: String,
        is_error: bool,
    },
}

pub struct Tool {
    pub name: String,
    pub description: String,
    pub parameters: Value,
}

/// Check a chat request before any request is made. A request off the
/// interface's rules is declined `invalid-request`, naming what is wrong;
/// a model id off the provider's grammar is declined `unknown-model`.
/// `options` are ignored: this reagent declares none.
pub fn check(request: Request) -> Result<Chat, Declined> {
    let invalid = |message: String| declined(DeclineKind::InvalidRequest, message);

    if request.model.is_empty() {
        return Err(invalid("'model' must not be empty".into()));
    }
    if request.system.as_deref() == Some("") {
        return Err(invalid("'system' must not be empty".into()));
    }
    if request.messages.is_empty() {
        return Err(invalid("'messages' must be a non-empty list".into()));
    }
    let messages = request
        .messages
        .into_iter()
        .enumerate()
        .map(|(i, message)| {
            if message.content.is_empty() {
                return Err(invalid(format!("messages[{i}].content must not be empty")));
            }
            let role = message.role;
            let content = message
                .content
                .into_iter()
                .enumerate()
                .map(|(j, block)| part(role, block, &format!("messages[{i}].content[{j}]")))
                .collect::<Result<Vec<_>, _>>()
                .map_err(invalid)?;
            Ok(Message { role, content })
        })
        .collect::<Result<Vec<_>, _>>()?;

    let tools = request
        .tools
        .unwrap_or_default()
        .into_iter()
        .enumerate()
        .map(|(i, tool)| {
            if tool.name.is_empty() {
                return Err(invalid(format!("tools[{i}].name must not be empty")));
            }
            Ok(Tool {
                name: tool.name,
                description: tool.description,
                parameters: object(&tool.parameters, &format!("tools[{i}].parameters"))
                    .map_err(invalid)?,
            })
        })
        .collect::<Result<Vec<_>, _>>()?;

    let provider_tools = request.provider_tools.unwrap_or_default();
    if let Some(name) = provider_tools.iter().find(|name| !PROVIDER_TOOLS.contains(&name.as_str())) {
        return Err(invalid(format!(
            "provider tool '{name}' is not one this reagent offers ({})",
            PROVIDER_TOOLS.join(", ")
        )));
    }

    let max_tokens = match request.max_tokens {
        None => DEFAULT_MAX_TOKENS,
        Some(0) => return Err(invalid("'max-tokens' must be at least 1".into())),
        Some(n) => n,
    };
    if request.temperature.is_some_and(|t| !t.is_finite()) {
        return Err(invalid("'temperature' must be a finite number".into()));
    }

    if !provider::model_id(&request.model) {
        return Err(unknown_model(&request.model));
    }

    Ok(Chat {
        model: request.model,
        system: request.system,
        messages,
        tools,
        provider_tools,
        max_tokens,
        temperature: request.temperature,
    })
}

/// A block as the part it is, where its role allows it: images and
/// documents in `user` messages, tool calls in `assistant` messages, tool
/// results in `tool` messages, text in any.
fn part(role: Role, block: Block, at: &str) -> Result<Part, String> {
    match (block, role) {
        (Block::Text(text), _) => Ok(Part::Text(text)),
        (Block::Image(image), Role::User) => Ok(Part::Image {
            media_type: image.media_type,
            data: image.data,
        }),
        (Block::Document(document), Role::User) => Ok(Part::Document {
            media_type: document.media_type,
            data: document.data,
            filename: document.filename,
        }),
        (Block::ToolCall(call), Role::Assistant) => Ok(Part::ToolCall {
            arguments: object(&call.arguments, &format!("{at}.arguments"))?,
            provider_data: match &call.provider_data {
                None => None,
                Some(data) => Some(object(data, &format!("{at}.provider-data"))?),
            },
            id: call.id,
            name: call.name,
        }),
        (Block::ToolResult(result), Role::Tool) => Ok(Part::ToolResult {
            tool_call_id: result.tool_call_id,
            name: result.name,
            content: result.content,
            is_error: result.is_error.unwrap_or(false),
        }),
        (block, _) => Err(format!("{at}: a '{}' block is not allowed in this role", block_case(&block))),
    }
}

fn block_case(block: &Block) -> &'static str {
    match block {
        Block::Text(_) => "text",
        Block::Image(_) => "image",
        Block::Document(_) => "document",
        Block::ToolCall(_) => "tool-call",
        Block::ToolResult(_) => "tool-result",
    }
}

/// A JSON text that must hold an object.
fn object(text: &str, at: &str) -> Result<Value, String> {
    match serde_json::from_str::<Value>(text) {
        Ok(value @ Value::Object(_)) => Ok(value),
        _ => Err(format!("{at} must be a JSON object")),
    }
}

// ---------------------------------------------------------------------------
// The three functions
// ---------------------------------------------------------------------------

/// Answer a chat request whole, streaming it on the run's events as it
/// arrives. A request the reagent declines before any request is made
/// pushes no event; once the provider is asked, the answer ends the stream
/// with its usage and stop, or with `declined`.
pub async fn chat<H: Host>(host: &H, request: Request) -> Result<Response, Declined> {
    let chat = check(request)?;
    let base = base_url(host)?;
    let mut deltas = Deltas::new(host);
    let mut assembly = provider::Assembly::default();
    let outcome = stream::read(host, provider::chat_request(&base, &chat), &mut deltas, &mut assembly).await;
    let answer = match outcome {
        Outcome::Completed => provider::finish(assembly, &chat.model),
        Outcome::Refused { status, body, broke } => Err(refusal(status, &body, broke)),
        Outcome::Failed(error) => Err(host_declined(error)),
    };
    match &answer {
        Ok(response) => stream::close(&mut deltas, response).await,
        Err(declined) => stream::declined(&mut deltas, declined).await,
    }
    answer
}

/// What the reagent can do; asked of a model, with that model's limits.
/// Asked of no model it makes no request.
pub async fn describe<H: Host>(host: &H, model: Option<String>) -> Result<Description, Declined> {
    let model = match model {
        None => None,
        Some(model) if !provider::model_id(&model) => return Err(unknown_model(&model)),
        Some(model) => Some(provider::limits(host, &model).await?),
    };
    Ok(Description {
        provider: provider::NAME.into(),
        tools: true,
        provider_tools: PROVIDER_TOOLS.iter().map(|t| t.to_string()).collect(),
        media_types: MEDIA_TYPES.iter().map(|t| t.to_string()).collect(),
        streaming: true,
        default_max_tokens: Some(DEFAULT_MAX_TOKENS),
        options: None,
        model,
    })
}

/// The models the bound key reaches, sorted by id.
pub async fn models<H: Host>(host: &H) -> Result<Vec<Model>, Declined> {
    let listing = get_json(host, provider::models_url(&base_url(host)?)).await?;
    let mut models = provider::models(&listing);
    models.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(models)
}

// ---------------------------------------------------------------------------
// Requests and declines
// ---------------------------------------------------------------------------

/// Where the provider is asked: the default `base_url`, as the person has
/// it. The manifest names its host as the one host requests and the key go
/// to.
pub fn base_url<H: Host>(host: &H) -> Result<String, Declined> {
    let defaults = host.defaults().and_then(|text| serde_json::from_str::<Value>(&text).ok());
    let base = defaults.as_ref().and_then(|it| it.get("base_url")).and_then(Value::as_str);
    base.map(str::to_string).ok_or_else(|| {
        declined(DeclineKind::InvalidRequest, "the reagent was given no base_url to ask at".to_string())
    })
}

/// A request to the provider, named on the connection: CYFR attaches the
/// key, and the request carries none.
pub fn request(method: Method, url: String, body: Vec<u8>) -> HttpRequest {
    HttpRequest {
        method,
        url,
        headers: vec![("content-type".into(), "application/json".into())],
        body,
        connection: Some(CONNECTION.into()),
    }
}

/// GET `url` and read its JSON answer whole.
pub async fn get_json<H: Host>(host: &H, url: String) -> Result<Value, Declined> {
    let (status, body) = host
        .send(request(Method::Get, url, Vec::new()))
        .await
        .map_err(host_declined)?;
    let (body, bytes) = read_whole(body).await;
    let ended = body.end().await;
    if !(200..300).contains(&status) {
        return Err(refusal(status, &bytes, ended.err()));
    }
    ended.map_err(host_declined)?;
    let value: Value = serde_json::from_slice(&bytes).map_err(|e| {
        declined(DeclineKind::ProviderError, format!("unreadable provider body: {e}"))
    })?;
    // The provider's error object is its error whatever status carried it.
    if error_of(&value).is_some() {
        return Err(refusal(status, &bytes, None));
    }
    Ok(value)
}

/// A body's bytes, read to its end.
pub async fn read_whole<B: Body>(mut body: B) -> (B, Vec<u8>) {
    let mut bytes = Vec::new();
    loop {
        let (rest, chunk) = body.read().await;
        body = rest;
        match chunk {
            Some(chunk) => bytes.extend_from_slice(&chunk),
            None => return (body, bytes),
        }
    }
}

pub fn declined(kind: DeclineKind, message: impl Into<String>) -> Declined {
    Declined {
        kind,
        message: message.into(),
        provider: None,
    }
}

pub fn unknown_model(model: &str) -> Declined {
    declined(
        DeclineKind::UnknownModel,
        format!("'{model}' is not a model this reagent knows"),
    )
}

/// The most of a provider's error the reagent's answer carries, as JSON
/// writes it. The runner records an answer of about 768 KiB of JSON
/// (`output_too_large` in its words); this leaves room for the answer's
/// other members and keeps whole every body up to 512 KiB of plain text.
/// A longer error is cut here, and its message says so.
pub const ANSWER_ROOM: usize = 512 * 1024;

/// The provider's refusal, its kind read from its status, carrying what
/// the provider answered once. A body in the provider's error shape
/// (`{"error": "…"}` or `{"error": {"message": "…"}}`) whose message says
/// something gives that message, with the body beside it as the
/// provider's account, when the two fit the answer. Any other body is the
/// message, whole after its status, or cut at `ANSWER_ROOM` saying so; no
/// body says just that. An answer the transport broke off (`broke`) says
/// so with the transport's own reason, before what of the body arrived.
pub fn refusal(status: u16, body: &[u8], broke: Option<Error>) -> Declined {
    let kind = status_kind(status);
    let text = String::from_utf8_lossy(body);
    if broke.is_none() {
        let shaped = serde_json::from_str::<Value>(&text).ok().and_then(|provider| {
            let error = error_of(&provider)?;
            with_message(kind, error, provider.to_string())
        });
        if let Some(declined) = shaped {
            return declined;
        }
    }
    let mut head = format!("the provider answered {status}");
    if let Some(error) = broke {
        head = format!("{head}, then its answer broke off ({})", host_declined(error).message);
    }
    let message = if text.is_empty() {
        format!("{head} with no body")
    } else {
        match cut(&text) {
            None => format!("{head}: {text}"),
            Some(kept) => format!(
                "{head} with a body of {} bytes, cut here to its first {}: {kept}",
                body.len(),
                kept.len()
            ),
        }
    };
    declined(kind, message)
}

/// The provider's error object a JSON answer carries: its member named
/// `error`, when it has one that is not null. A null error is no error:
/// some services send it beside every success.
pub fn error_of(value: &Value) -> Option<&Value> {
    value.get("error").filter(|error| !error.is_null())
}

/// An error a provider's stream reported, carried once: its message, with
/// its JSON text beside it as the provider's account, when it has a
/// message that says something and the two fit the answer; otherwise its
/// text alone (a string's own words when they say something, else its
/// JSON), whole or cut at `ANSWER_ROOM` saying so.
pub fn reported(kind: DeclineKind, error: &Value) -> Declined {
    let text = match error {
        Value::String(message) if !message.trim().is_empty() => message.clone(),
        Value::String(_) => error.to_string(),
        error => match with_message(kind, error, error.to_string()) {
            Some(declined) => return declined,
            None => error.to_string(),
        },
    };
    let message = match cut(&text) {
        None => text,
        Some(kept) => format!(
            "an error of {} bytes, cut here to its first {}: {kept}",
            text.len(),
            kept.len()
        ),
    };
    declined(kind, message)
}

/// An error's own message beside `account`, when its message says
/// something and the two fit the answer.
fn with_message(kind: DeclineKind, error: &Value, account: String) -> Option<Declined> {
    let message = match error {
        Value::String(message) => message,
        error => error.get("message")?.as_str()?,
    };
    if message.trim().is_empty() || json_len(message) + json_len(&account) > ANSWER_ROOM {
        return None;
    }
    Some(Declined {
        kind,
        message: message.to_string(),
        provider: Some(account),
    })
}

/// `text` cut where its JSON would pass `ANSWER_ROOM`, or none when it fits
/// whole.
fn cut(text: &str) -> Option<&str> {
    let mut written = 0;
    for (at, c) in text.char_indices() {
        written += json_char_len(c);
        if written > ANSWER_ROOM {
            return Some(&text[..at]);
        }
    }
    None
}

/// `text`'s length as a JSON string writes it, its quotes apart.
fn json_len(text: &str) -> usize {
    text.chars().map(json_char_len).sum()
}

fn json_char_len(c: char) -> usize {
    match c {
        '"' | '\\' | '\n' | '\r' | '\t' | '\u{8}' | '\u{c}' => 2,
        c if (c as u32) < 0x20 => 6,
        c => c.len_utf8(),
    }
}

pub fn status_kind(status: u16) -> DeclineKind {
    match status {
        400 | 404 | 413 | 422 => DeclineKind::InvalidRequest,
        401 | 403 => DeclineKind::Authentication,
        429 => DeclineKind::RateLimited,
        503 | 529 => DeclineKind::Overloaded,
        _ => DeclineKind::ProviderError,
    }
}

/// CYFR's error on the provider's request, as the reagent's answer: a
/// person with no key that fits it, or an account to connect again, is
/// `secret-denied`, anything else the request met is `provider-error`, each
/// with CYFR's sentence.
pub fn host_declined(error: Error) -> Declined {
    match error {
        Error::Refused(refusal) if refusal.kind == "setup_required" => {
            declined(DeclineKind::SecretDenied, refusal.message)
        }
        Error::Refused(refusal) | Error::Failed(refusal) => {
            declined(DeclineKind::ProviderError, refusal.message)
        }
        Error::Uncertain(operation) => declined(
            DeclineKind::ProviderError,
            format!("the provider's answer was lost ({operation})"),
        ),
    }
}

/// A tool call's arguments as the answer carries them: the provider's
/// JSON text as it gave it when it holds an object, an empty object
/// otherwise.
pub fn arguments(raw: Option<&Value>) -> String {
    match raw {
        Some(Value::String(text)) if serde_json::from_str::<Value>(text).is_ok_and(|v| v.is_object()) => {
            text.clone()
        }
        Some(object @ Value::Object(_)) => object.to_string(),
        _ => "{}".to_string(),
    }
}

// ---------------------------------------------------------------------------
// Names in Prima.Model's grammar, for the stream's events
// ---------------------------------------------------------------------------

pub fn stop_reason(reason: StopReason) -> &'static str {
    match reason {
        StopReason::EndTurn => "end_turn",
        StopReason::ToolCall => "tool_call",
        StopReason::MaxTokens => "max_tokens",
        StopReason::ContentFilter => "content_filter",
        StopReason::Other => "other",
    }
}

/// A decline's kind as its JSON form spells it.
pub fn decline_kind(kind: DeclineKind) -> &'static str {
    match kind {
        DeclineKind::InvalidRequest => "invalid-request",
        DeclineKind::SecretDenied => "secret-denied",
        DeclineKind::Authentication => "authentication",
        DeclineKind::RateLimited => "rate-limited",
        DeclineKind::Overloaded => "overloaded",
        DeclineKind::ProviderError => "provider-error",
        DeclineKind::IncompleteStream => "incomplete-stream",
        DeclineKind::UnknownModel => "unknown-model",
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::form;
    use crate::testing::{answered, credential_header, listing, refusal as cyfr_refusal, run, Fake, Script};

    fn request(document: Value) -> Request {
        form::request(&document, "request").unwrap()
    }

    fn user(text: &str) -> Value {
        json!({"role": "user", "content": [{"text": text}]})
    }

    /// What a request comes to with a host that answers nothing: declined
    /// before any request, with nothing on the stream.
    fn refused_before_any_request(document: Value) -> Declined {
        let fake = Fake::new();
        let declined = run(&fake, chat(&fake, request(document))).unwrap_err();
        assert!(fake.sent.borrow().is_empty());
        assert!(fake.emitted.borrow().is_empty());
        declined
    }

    #[test]
    fn a_request_off_the_interface_is_declined_before_any_request_is_made() {
        let cases = [
            (json!({"model": "", "messages": [user("x")]}), "'model' must not be empty"),
            (json!({"model": "m", "system": "", "messages": [user("x")]}), "'system' must not be empty"),
            (json!({"model": "m", "messages": []}), "'messages' must be a non-empty list"),
            (json!({"model": "m", "messages": [{"role": "user", "content": []}]}), "messages[0].content must not be empty"),
            (
                json!({"model": "m", "messages": [{"role": "user", "content": [{"tool-call": {"id": "1", "name": "n", "arguments": "{}"}}]}]}),
                "messages[0].content[0]: a 'tool-call' block is not allowed in this role",
            ),
            (
                json!({"model": "m", "messages": [{"role": "assistant", "content": [{"image": {"media-type": "image/png", "data": "AA=="}}]}]}),
                "messages[0].content[0]: a 'image' block is not allowed in this role",
            ),
            (
                json!({"model": "m", "messages": [{"role": "assistant", "content": [{"tool-call": {"id": "1", "name": "n", "arguments": "[1]"}}]}]}),
                "messages[0].content[0].arguments must be a JSON object",
            ),
            (
                json!({"model": "m", "messages": [{"role": "assistant", "content": [{"tool-call": {"id": "1", "name": "n", "arguments": "{}", "provider-data": "x"}}]}]}),
                "messages[0].content[0].provider-data must be a JSON object",
            ),
            (
                json!({"model": "m", "messages": [user("x")], "tools": [{"name": "", "description": "", "parameters": "{}"}]}),
                "tools[0].name must not be empty",
            ),
            (
                json!({"model": "m", "messages": [user("x")], "tools": [{"name": "t", "description": "", "parameters": "{"}]}),
                "tools[0].parameters must be a JSON object",
            ),
            (
                json!({"model": "m", "messages": [user("x")], "provider-tools": ["nope"]}),
                "provider tool 'nope' is not one this reagent offers (web_search)",
            ),
            (json!({"model": "m", "messages": [user("x")], "max-tokens": 0}), "'max-tokens' must be at least 1"),
        ];
        for (document, message) in cases {
            let declined = refused_before_any_request(document);
            assert_eq!((declined.kind, declined.message.as_str()), (DeclineKind::InvalidRequest, message));
        }

        let mut nan = request(json!({"model": "m", "messages": [user("x")]}));
        nan.temperature = Some(f64::NAN);
        let fake = Fake::new();
        let declined = run(&fake, chat(&fake, nan)).unwrap_err();
        assert_eq!(declined.message, "'temperature' must be a finite number");

        for model in ["../files", "m?x=1", "m#f", "m n", " m", "m\n", "%2e%2e"] {
            let declined = refused_before_any_request(json!({"model": model, "messages": [user("x")]}));
            assert_eq!(declined.kind, DeclineKind::UnknownModel, "{model:?}");
            assert_eq!(declined.message, format!("'{model}' is not a model this reagent knows"));
        }
    }

    #[test]
    fn options_are_ignored_by_a_reagent_that_declares_none() {
        let fake = Fake::new();
        let described = run(&fake, describe(&fake, None)).unwrap();
        assert!(described.options.is_none());
        assert!(check(request(json!({"model": "m", "messages": [user("x")],
            "options": [{"name": "effort", "value": {"string": "high"}}]}))).is_ok());
    }

    #[test]
    fn every_request_names_the_connection_and_carries_no_credential() {
        let fake = Fake::new();
        fake.reply(200, Script::whole(crate::testing::answered()));
        fake.reply(200, Script::whole(crate::testing::listing(&["m"])));
        run(&fake, chat(&fake, request(json!({"model": "m", "messages": [user("x")]})))).unwrap();
        run(&fake, models(&fake)).unwrap();

        let sent = fake.sent.borrow();
        assert_eq!(sent.len(), 2);
        for request in sent.iter() {
            assert_eq!(request.connection.as_deref(), Some(CONNECTION));
            assert!(request.url.starts_with("https://"), "{}", request.url);
            for (name, _) in &request.headers {
                assert!(!credential_header(name), "{name}");
            }
        }
        assert_eq!(sent[0].method, Method::Post);
        assert_eq!(sent[1].method, Method::Get);
    }

    #[test]
    fn describe_asked_of_no_model_makes_no_request() {
        let fake = Fake::new();
        let described = run(&fake, describe(&fake, None)).unwrap();
        assert!(fake.sent.borrow().is_empty());
        assert_eq!(
            form::write_description(&described),
            json!({
                "provider": provider::NAME,
                "tools": true,
                "provider-tools": ["web_search"],
                "media-types": MEDIA_TYPES,
                "streaming": true,
                "default-max-tokens": DEFAULT_MAX_TOKENS,
                "options": null,
                "model": null
            })
        );
    }

    #[test]
    fn a_provider_refusal_is_declined_by_its_status_with_the_provider_s_account() {
        let limited = refusal(429, b"{\"error\":{\"message\":\"slow down\",\"type\":\"rate_limit\"}}", None);
        assert_eq!(limited.kind, DeclineKind::RateLimited);
        assert_eq!(limited.message, "slow down");
        assert_eq!(limited.provider.as_deref(), Some("{\"error\":{\"message\":\"slow down\",\"type\":\"rate_limit\"}}"));

        let denied = refusal(401, b"{\"error\":\"bad key\"}", None);
        assert_eq!((denied.kind, denied.message.as_str()), (DeclineKind::Authentication, "bad key"));

        let rejected = refusal(400, b"not json", None);
        assert_eq!(rejected.kind, DeclineKind::InvalidRequest);
        assert_eq!(rejected.message, "the provider answered 400: not json");
        assert_eq!(rejected.provider, None);

        assert_eq!(refusal(529, b"", None).kind, DeclineKind::Overloaded);
        assert_eq!(refusal(529, b"", None).message, "the provider answered 529 with no body");
        assert_eq!(refusal(529, b"", None).provider, None);
        assert_eq!(refusal(500, b"{}", None).kind, DeclineKind::ProviderError);
        assert_eq!(refusal(500, b"{}", None).message, "the provider answered 500: {}");
    }

    #[test]
    fn a_provider_body_outside_its_error_shape_is_the_message_whole_after_its_status() {
        let gateway = "<html><body><h1>502 Bad Gateway</h1></body></html>\n";
        for (status, body) in [
            (500, "Internal Server Error"),
            (502, gateway),
            (500, "{\"detail\":\"upstream timed out\"}"),
            (500, "{\"error\":{\"code\":\"server_error\"}}"),
            (500, "{\"error\":7}"),
            (500, "{\"error\":\"\"}"),
            (500, "{\"error\":{\"message\":\" \",\"code\":\"server_failure\"}}"),
            (500, "[1,2]"),
            (503, " "),
        ] {
            let refused = refusal(status, body.as_bytes(), None);
            assert_eq!((refused.message, refused.provider), (format!("the provider answered {status}: {body}"), None));
        }
        assert_eq!(refusal(503, b"", None).message, "the provider answered 503 with no body");
    }

    #[test]
    fn an_answer_the_transport_broke_off_says_so_with_what_arrived() {
        let reset = || Some(Error::Failed(cyfr_refusal("http_error", "HTTP request failed: closed")));
        assert_eq!(
            refusal(502, b"prefix", reset()).message,
            "the provider answered 502, then its answer broke off (HTTP request failed: closed): prefix"
        );
        assert_eq!(
            refusal(500, b"", reset()).message,
            "the provider answered 500, then its answer broke off (HTTP request failed: closed) with no body"
        );
        // A prefix in the error shape is not read as the whole error.
        let cut_short = refusal(500, b"{\"error\":{\"message\":\"x\"}}", reset());
        assert_eq!(cut_short.provider, None);
    }

    #[test]
    fn a_body_past_the_answer_s_room_is_cut_where_its_json_would_pass_it() {
        let long = "a".repeat(ANSWER_ROOM);
        assert_eq!(refusal(500, long.as_bytes(), None).message, format!("the provider answered 500: {long}"));

        let past = "a".repeat(ANSWER_ROOM + 1);
        assert_eq!(
            refusal(500, past.as_bytes(), None).message,
            format!("the provider answered 500 with a body of {} bytes, cut here to its first {ANSWER_ROOM}: {long}", ANSWER_ROOM + 1)
        );

        // A control byte is written as six: the cut is the JSON's.
        let controls = "\u{1}".repeat(ANSWER_ROOM);
        let refused = refusal(500, controls.as_bytes(), None);
        assert!(refused.message.ends_with(&"\u{1}".repeat(ANSWER_ROOM / 6)));
        assert!(json_len(&refused.message) <= ANSWER_ROOM + 128);

        // An error in its shape too long to carry with its account is its
        // body, cut.
        let shaped = format!("{{\"error\":{{\"message\":\"{}\"}}}}", "m".repeat(ANSWER_ROOM));
        let refused = refusal(500, shaped.as_bytes(), None);
        assert_eq!(refused.provider, None);
        assert!(refused.message.starts_with(&format!("the provider answered 500 with a body of {} bytes", shaped.len())));
    }

    #[test]
    fn a_reported_error_is_its_own_message_or_its_json_text_whole() {
        let said = |error: Value| {
            let declined = reported(DeclineKind::ProviderError, &error);
            (declined.message, declined.provider)
        };
        assert_eq!(said(json!({"message": "busy", "code": 503})), ("busy".into(), Some("{\"code\":503,\"message\":\"busy\"}".into())));
        assert_eq!(said(json!("upstream died")), ("upstream died".into(), None));
        assert_eq!(said(json!({"code": "server_error"})), ("{\"code\":\"server_error\"}".into(), None));
        assert_eq!(said(json!({"message": 7})), ("{\"message\":7}".into(), None));
        assert_eq!(said(json!({"message": " ", "code": 1})), ("{\"code\":1,\"message\":\" \"}".into(), None));
        assert_eq!(said(json!("")), ("\"\"".into(), None));
    }

    #[test]
    fn cyfr_s_error_on_the_request_is_the_reagent_s_answer() {
        let unbound = cyfr_refusal("setup_required", "No credential here fits this request.");
        let fake = Fake::new();
        fake.refuse_send(Error::Refused(unbound));
        let declined = run(&fake, models(&fake)).unwrap_err();
        assert_eq!(
            (declined.kind, declined.message.as_str()),
            (DeclineKind::SecretDenied, "No credential here fits this request.")
        );

        let fake = Fake::new();
        fake.refuse_send(Error::Refused(cyfr_refusal("destination_mismatch", "Not this key's destination.")));
        let declined = run(&fake, chat(&fake, request(json!({"model": "m", "messages": [user("x")]})))).unwrap_err();
        assert_eq!((declined.kind, declined.message.as_str()), (DeclineKind::ProviderError, "Not this key's destination."));
        // The chat had begun, so the stream says how it ended.
        assert_eq!(fake.stream().last().unwrap()["declined"]["kind"], "provider-error");

        let fake = Fake::new();
        fake.reply(200, Script { chunks: vec![(0, b"data: {".to_vec())], end: Err(Error::Failed(cyfr_refusal("upstream_reset", "The provider closed the connection."))) });
        let declined = run(&fake, chat(&fake, request(json!({"model": "m", "messages": [user("x")]})))).unwrap_err();
        assert_eq!((declined.kind, declined.message.as_str()), (DeclineKind::ProviderError, "The provider closed the connection."));

        assert_eq!(host_declined(Error::Uncertain("http.send".into())).kind, DeclineKind::ProviderError);
    }

    #[test]
    fn every_request_goes_to_where_the_default_says() {
        let asks = |defaults: Option<&str>| {
            let fake = Fake::new();
            *fake.defaults.borrow_mut() = Some(defaults.map(str::to_string));
            fake.reply(200, Script::whole(listing(&["m"])));
            fake.reply(200, Script::whole(answered()));
            let listed = run(&fake, models(&fake)).map(drop);
            let said = run(&fake, chat(&fake, request(json!({"model": "m", "messages": [user("x")]})))).map(drop);
            let sent: Vec<String> = fake.sent.borrow().iter().map(|it| it.url.clone()).collect();
            (listed, said, sent)
        };
        let (listed, said, sent) = asks(Some(r#"{"base_url":"https://gw.example/llm"}"#));
        assert!(listed.is_ok() && said.is_ok());
        assert_eq!(sent.len(), 2);
        assert!(sent.iter().all(|url| url.starts_with("https://gw.example/llm/")), "{sent:?}");
        // Without one nothing is asked anywhere.
        for none in [None, Some("{}"), Some("no"), Some(r#"{"base_url":3}"#)] {
            let (listed, said, sent) = asks(none);
            assert_eq!(listed.unwrap_err().kind, DeclineKind::InvalidRequest, "{none:?}");
            assert_eq!(said.unwrap_err().kind, DeclineKind::InvalidRequest, "{none:?}");
            assert!(sent.is_empty(), "{none:?}");
        }
    }

    #[test]
    fn a_request_that_sets_no_token_ceiling_is_sent_the_default() {
        let chat = check(request(json!({"model": "m", "messages": [user("x")]}))).unwrap();
        assert_eq!(chat.max_tokens, DEFAULT_MAX_TOKENS);
        let chat = check(request(json!({"model": "m", "messages": [user("x")], "max-tokens": 4_294_967_296u64}))).unwrap();
        assert_eq!(chat.max_tokens, 4_294_967_296);
    }

    #[test]
    fn a_tool_call_s_arguments_are_the_provider_s_object_or_an_empty_one() {
        assert_eq!(arguments(Some(&json!("{\"a\": 1}"))), "{\"a\": 1}");
        assert_eq!(arguments(Some(&json!({"a": 1}))), "{\"a\":1}");
        for other in [json!("[1]"), json!("not json"), json!(3), Value::Null] {
            assert_eq!(arguments(Some(&other)), "{}", "{other}");
        }
        assert_eq!(arguments(None), "{}");
    }
}
