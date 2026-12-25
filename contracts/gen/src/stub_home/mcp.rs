// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One MCP message and its answer, as `mcp_wire.json` pins them: a tool that
//! ran and failed is a result that says so, and what was refused before any
//! tool ran is an error. Either names the class of the refusal under CYFR's
//! own key, and no other member of one.

use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{Value, json};

use super::{Caller, Made, Rejection, StubHome, not_offered};

/// The key of `_meta`, and of an error's `data`, that a refusal's class is
/// under.
pub const REFUSAL_CLASS: &str = "cyfr/refusalClass";
/// The key of `_meta` that says whose server answers.
pub const SERVER_INFO: &str = "io.modelcontextprotocol/serverInfo";
/// The code of a call that needs a credential and carried none. One that
/// carried one nobody knows is the class's own.
const AUTH_REQUIRED: i32 = -33001;

#[derive(Deserialize)]
struct Message {
    jsonrpc: String,
    id: Option<Box<RawValue>>,
    method: String,
    params: Option<Box<RawValue>>,
}

#[derive(Deserialize)]
struct Tool {
    name: String,
    arguments: Option<Box<RawValue>>,
}

/// Answers the message `body` is. `presented` is whether its request carries
/// a credential at all.
pub(super) fn answer(home: &StubHome, caller: Caller, presented: bool, body: &str) -> Value {
    if serde_json::from_str::<&RawValue>(body).is_err() {
        return unread(-32700);
    }
    let message = serde_json::from_str::<Message>(body).ok();
    let Some(message) = message.filter(|message| message.jsonrpc == "2.0") else {
        return unread(-32600);
    };
    let id = message.id.as_deref();
    let result = match message.method.as_str() {
        "ping" => json!({}),
        "tools/list" => json!({ "tools": home.tools }),
        "tools/call" => match tool(home, caller, message.params.as_deref()) {
            Ok(answer) => {
                let structured: Value = serde_json::from_str(&answer).unwrap_or_default();
                json!({
                    "content": [{ "type": "text", "text": answer }],
                    "structuredContent": structured,
                    "isError": false,
                })
            }
            Err(why) if why.stage == "handler" => json!({
                "content": [{ "type": "text", "text": why.message }],
                "isError": true,
                "_meta": { REFUSAL_CLASS: why.class },
            }),
            Err(why) => {
                let code = if why.class == "unauthenticated" && !presented {
                    AUTH_REQUIRED
                } else {
                    why.mcp_code()
                };
                let error = json!({
                    "code": code, "message": why.message, "data": { REFUSAL_CLASS: why.class }
                });
                return json!({ "jsonrpc": "2.0", "id": id, "error": error });
            }
        },
        _ => return failed(id, -32601, "There is no such method here."),
    };
    json!({ "jsonrpc": "2.0", "id": id, "result": completed(result) })
}

/// `result` as every one is said: that it is whole, and whose server says it.
fn completed(mut result: Value) -> Value {
    result["resultType"] = json!("complete");
    result["_meta"][SERVER_INFO] = json!({ "name": "CYFR", "version": env!("CARGO_PKG_VERSION") });
    result
}

/// An error of the protocol's own: nothing was refused, so no class is named.
fn failed(id: Option<&RawValue>, code: i32, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

fn unread(code: i32) -> Value {
    failed(None, code, "This is no message of the protocol.")
}

fn tool(home: &StubHome, caller: Caller, params: Option<&RawValue>) -> Result<String, Rejection> {
    let read = params.and_then(|params| serde_json::from_str::<Tool>(params.get()).ok());
    let Tool { name, arguments } = read.ok_or_else(|| {
        let message = "The call's arguments do not read.";
        Rejection::new(
            "invalid_argument",
            "surface",
            "arguments_malformed",
            message,
        )
    })?;
    // One that is not offered here is named by nobody here.
    if home.operation(&name).is_some_and(|(_, op)| !op.mcp) {
        return Err(not_offered());
    }
    let made = Made {
        name: &name,
        args: arguments.as_ref().map_or("{}", |arguments| arguments.get()),
        idem: None,
        confirmation: None,
    };
    home.call(caller, &made)
}
