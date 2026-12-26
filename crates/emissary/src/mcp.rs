// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One MCP message by HTTP: JSON-RPC in, JSON-RPC out. A tool is called by
//! its name in the catalog, and goes through the Gate as every other call.

use hyper::Request;
use hyper::body::Incoming;
use prima::{Class, GateRejection, OpName, Refusal};
use sanctum::{Caller, RawCall};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use crate::Home;
use crate::kernel::NOT_OFFERED;
use crate::serve::{Answer, body, said, surface};

/// The most a message spans.
const MAX_MESSAGE_BYTES: usize = 1024 * 1024;

const PARSE_ERROR: i32 = -32700;
const INVALID_REQUEST: i32 = -32600;
const METHOD_NOT_FOUND: i32 = -32601;

const NOT_A_REQUEST: Refusal = surface(
    Class::InvalidArgument,
    "message_unreadable",
    "This is no message of the protocol.",
);
const NO_METHOD: Refusal = surface(
    Class::NotFound,
    "method_not_offered",
    "There is no such method here.",
);
const NO_ARGUMENTS: Refusal = surface(
    Class::InvalidArgument,
    "arguments_malformed",
    "The call's arguments do not read.",
);

#[derive(Deserialize)]
struct Message {
    jsonrpc: String,
    /// None for one that waits for no answer.
    id: Option<Box<RawValue>>,
    method: String,
    params: Option<Box<RawValue>>,
}

/// The parameters of `tools/call`.
#[derive(Deserialize)]
struct Tool {
    name: String,
    arguments: Option<Box<RawValue>>,
}

#[derive(Serialize)]
struct Reply<'a> {
    jsonrpc: &'static str,
    id: Option<&'a RawValue>,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Came>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<Error>,
}

#[derive(Serialize)]
#[serde(untagged)]
enum Came {
    Nothing {},
    /// What a tool answered, as it is and as text.
    #[serde(rename_all = "camelCase")]
    Tool {
        content: [Text; 1],
        structured_content: Box<RawValue>,
        is_error: bool,
    },
}

#[derive(Serialize)]
struct Text {
    r#type: &'static str,
    text: String,
}

#[derive(Serialize)]
struct Error {
    code: i32,
    message: String,
    data: GateRejection,
}

impl Error {
    fn of(code: i32, why: GateRejection) -> Self {
        Self {
            code,
            message: why.refusal().message.to_string(),
            data: why,
        }
    }
}

impl From<GateRejection> for Error {
    fn from(why: GateRejection) -> Self {
        Self::of(why.class().mcp_code(), why)
    }
}

/// Answers the one message of `request`, from `caller`.
pub(crate) async fn answer(
    home: &Home,
    caller: &Caller,
    request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    let body = body(request, MAX_MESSAGE_BYTES).await?;
    let id = None;
    let refused = |code, why: Refusal| {
        let error = Some(Error::of(code, why.into()));
        said(&Reply {
            jsonrpc: "2.0",
            id,
            result: None,
            error,
        })
    };
    if serde_json::from_slice::<&RawValue>(&body).is_err() {
        return Ok(refused(PARSE_ERROR, NOT_A_REQUEST));
    }
    let message = serde_json::from_slice::<Message>(&body).ok();
    let Some(message) = message.filter(|message| message.jsonrpc == "2.0") else {
        return Ok(refused(INVALID_REQUEST, NOT_A_REQUEST));
    };
    let came = match message.method.as_str() {
        "ping" => Ok(Came::Nothing {}),
        "tools/call" => tool(home, caller, message.params.as_deref())
            .await
            .map_err(Error::from),
        _ => Err(Error::of(METHOD_NOT_FOUND, NO_METHOD.into())),
    };
    let (result, error) = match came {
        Ok(result) => (Some(result), None),
        Err(error) => (None, Some(error)),
    };
    Ok(said(&Reply {
        jsonrpc: "2.0",
        id: message.id.as_deref(),
        result,
        error,
    }))
}

/// Calls one tool: an operation that the catalog offers here.
async fn tool(
    home: &Home,
    caller: &Caller,
    params: Option<&RawValue>,
) -> Result<Came, GateRejection> {
    let read = params.and_then(|params| serde_json::from_str::<Tool>(params.get()).ok());
    let Tool { name, arguments } = read.ok_or(NO_ARGUMENTS)?;
    let gate = home.sanctum.gate();
    let name = OpName::parse(&name).filter(|name| {
        // One that is not offered here is named by nobody here.
        gate.catalog().operation(name).is_none_or(|decl| decl.mcp)
    });
    let name = name.ok_or(NOT_OFFERED)?;
    let empty = || RawValue::from_string("{}".to_owned()).ok();
    let args = arguments.or_else(empty).ok_or(NO_ARGUMENTS)?;
    let answered = gate
        .dispatch(caller, name, RawCall::new(args.into()))
        .await?;
    let answer = answered.answer;
    Ok(Came::Tool {
        content: [Text {
            r#type: "text",
            text: answer.get().to_owned(),
        }],
        structured_content: answer,
        is_error: false,
    })
}
