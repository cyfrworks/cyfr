// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The client held to the protocol's vectors, and spoken with over both
//! kinds of transport: a server at a URL as its responses are played, and a
//! program that is told and says a line at a time.

use std::collections::{BTreeSet, VecDeque};
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::json::{self, Document, Members, Unreadable, Value};
use prima::task::BoxFuture;
use prima::testkit::{text, vectors};
use prima::{Class, Reason, Refusal};
use sanctum::{Attached, Items, Source};
use serde_json::Value as Json;
use tokio::time::Instant;

use super::client::{Client, Greeted, Use, Used};
use super::http::{Http, Post, Posts};
use super::message::{self, Message, Revision};
use super::{Greeting, Heard, Sent, Transport, Unanswered, marks};

fn value(json: &Json) -> Value {
    json::read(json.to_string().as_bytes()).unwrap()
}

fn members(json: &Json) -> Members {
    value(json).as_object().unwrap().clone()
}

// --- The vectors ---

/// Every section of the file, each read here or said to be another's: what
/// a header that cannot be decoded is, is for whoever reads one, and a
/// server CYFR asks sends none back.
#[test]
fn every_section_of_the_wire_is_read_or_is_the_other_side_s() {
    vectors("mcp_wire").assert_sections(
        &[
            "protocol_version",
            "supported",
            "meta",
            "header_values",
            "named_subject",
            "error_codes",
            "tool_errors",
            "protocol_errors",
            "consent_errors",
        ],
        &["version", "header_refused", "consent_tags"],
    );
}

#[test]
fn a_request_says_which_revision_it_is_in_and_who_asks() {
    let vectors = vectors("mcp_wire");
    assert_eq!(text(vectors.section("protocol_version")), message::CURRENT);
    assert_eq!(vectors.texts("supported"), [message::CURRENT]);
    let written = message::request(7, "tools/list", Members::new(), Revision::Current);
    let written: Json = serde_json::from_str(&written).unwrap();
    let meta = written["params"]["_meta"].as_object().unwrap();
    // What a server says of itself, and what CYFR adds as one, are no
    // client's to say.
    let keys = vectors.section("meta");
    let ours = ["protocol_version", "client_info", "client_capabilities"];
    let ours: BTreeSet<&str> = ours.iter().map(|key| text(&keys[*key])).collect();
    assert_eq!(
        meta.keys().map(String::as_str).collect::<BTreeSet<_>>(),
        ours
    );
    assert_eq!(meta[text(&keys["protocol_version"])], message::CURRENT);
    assert_eq!(meta[text(&keys["client_info"])]["name"], "cyfr");
    assert_eq!(
        (&written["id"], &written["jsonrpc"]),
        (&7.into(), &"2.0".into())
    );
    // A server of the older revision was told once.
    let older = message::request(7, "tools/list", Members::new(), Revision::Older);
    assert_eq!(
        older,
        r#"{"id":7,"jsonrpc":"2.0","method":"tools/list","params":{}}"#
    );
}

#[test]
fn a_header_says_a_value_as_it_is_or_encoded() {
    for case in vectors("mcp_wire").cases("header_values") {
        let header = message::as_header(text(&case["value"]));
        assert_eq!(header, text(&case["header"]), "{}", case["why"]);
    }
}

#[test]
fn a_request_s_headers_say_its_method_and_what_it_is_of() {
    for case in vectors("mcp_wire").cases("named_subject") {
        let (request, expected) = (&case["request"], &case["headers"]);
        let method = text(&request["method"]);
        let params = members(&request["params"]);
        let headers = message::headers(method, &params, Revision::Current);
        let of = |name: &str| {
            let name = name.to_ascii_lowercase();
            headers
                .iter()
                .find(|(it, _)| *it == name)
                .map(|(_, value)| value.as_str())
        };
        assert_eq!(
            of("Mcp-Method"),
            expected["Mcp-Method"].as_str(),
            "{}",
            case["why"]
        );
        assert_eq!(
            of("Mcp-Name"),
            expected["Mcp-Name"].as_str(),
            "{}",
            case["why"]
        );
        assert_eq!(of("Mcp-Protocol-Version"), Some(message::CURRENT));
        assert!(message::headers(method, &params, Revision::Older).is_empty());
    }
}

/// A CYFR is a server like any other to the client of another: what it
/// refuses is a tool that failed or a fault, whatever class it names, and
/// decides nothing here.
#[test]
fn an_answer_of_a_cyfr_is_a_stranger_s_too() {
    let vectors = vectors("mcp_wire");
    let codes = &vectors.section("error_codes")["jsonrpc"];
    assert_eq!(codes["method_not_found"], message::METHOD_NOT_FOUND);
    assert_eq!(codes["invalid_params"], message::INVALID_PARAMS);
    for (name, code) in codes.as_object().unwrap() {
        let refused = serde_json::json!({ "error": { "code": code } }).to_string();
        let current = matches!(&**name, "header_mismatch" | "unsupported_protocol_version");
        assert_eq!(message::is_current(refused.as_bytes()), current, "{name}");
    }
    let read = |response: &Json| {
        let id = response["id"].as_u64().unwrap();
        match message::read(response.to_string().as_bytes()) {
            Some(Message::Answer(of, came)) if of == id => came,
            other => panic!("{other:?}"),
        }
    };
    for case in vectors.cases("tool_errors") {
        let result = read(&case["response"]).unwrap();
        assert_eq!(
            result.get("isError"),
            Some(&Value::Bool(true)),
            "{}",
            case["why"]
        );
    }
    for section in ["protocol_errors", "consent_errors"] {
        for case in vectors.cases(section) {
            let (response, fault) = (&case["response"], read(&case["response"]).unwrap_err());
            assert_eq!(response["error"]["code"], fault.code, "{}", case["why"]);
            assert_eq!(response["error"]["message"], fault.message);
        }
    }
}

#[test]
fn what_is_no_one_answer_is_none() {
    for bytes in [
        r#"{"id":1,"result":{}}"#,
        r#"{"jsonrpc":"1.0","id":1,"result":{}}"#,
        r#"{"jsonrpc":"2.0","id":null,"result":{}}"#,
        r#"{"jsonrpc":"2.0","result":{}}"#,
        r#"{"jsonrpc":"2.0","id":1}"#,
        r#"{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":1}}"#,
        r#"{"jsonrpc":"2.0","id":1,"method":7,"result":{}}"#,
        r#"{"jsonrpc":"2.0","id":1,"method":null,"result":{}}"#,
        r#"[{"jsonrpc":"2.0","id":1,"result":{}}]"#,
        r#"{"jsonrpc":"2.0","id":1,"id":2,"result":{}}"#,
        "",
        "null",
    ] {
        assert_eq!(message::read(bytes.as_bytes()), None, "{bytes}");
    }
    for bytes in [
        // The server's own, whatever else it holds.
        r#"{"jsonrpc":"2.0","id":1,"method":"roots/list","result":{}}"#,
        r#"{"jsonrpc":"2.0","method":"notifications/progress"}"#,
        r#"{"jsonrpc":"2.0","id":"1","result":{}}"#,
        r#"{"jsonrpc":"2.0","id":1.0,"result":{}}"#,
    ] {
        assert_eq!(
            message::read(bytes.as_bytes()),
            Some(Message::Other),
            "{bytes}"
        );
    }
    // What is not read still tells whose answer it is, wherever that stands.
    let many = format!("[{}]", vec!["0"; message::MAX_VALUES].join(","));
    let deep = format!("{}{}", "[".repeat(200), "]".repeat(200));
    for (what, why, says) in [
        (&*many, Unreadable::TooMany, message::TOO_MUCH),
        (&*deep, Unreadable::TooDeep, message::TOO_MUCH),
        ("1e999", Unreadable::Number, message::NO_ANSWER),
        (
            r#"{"a":1,"a":2}"#,
            Unreadable::Duplicate,
            message::NO_ANSWER,
        ),
    ] {
        let read = |text: String| message::read(text.as_bytes());
        for answer in [
            format!(r#"{{"jsonrpc":"2.0","id":7,"result":{what}}}"#),
            format!(r#"{{"result":{what},"id":7,"jsonrpc":"2.0"}}"#),
            format!(r#"{{"jsonrpc":"2.0","id":7,"error":{what}}}"#),
            format!(r#"{{"jsonrpc":"2.\u0030","id":7,"re\u0073ult":null,"x":{what}}}"#),
        ] {
            assert_eq!(read(answer), Some(Message::Unread(7, why)));
        }
        assert_eq!(message::unread(why), says);
        for other in [
            format!(r#"{{"jsonrpc":"2.0","id":7,"method":"m","params":{what}}}"#),
            format!(r#"{{"jsonrpc":"2.0","id":"7","result":{what}}}"#),
            format!(r#"{{"id":7,"result":{what}}}"#),
            format!(r#"{{"jsonrpc":"2.0","id":7,"x":{what}}}"#),
            format!(r#"{{"jsonrpc":"2.0","id":7,"result":{what},"error":null}}"#),
            format!(r#"{{"jsonrpc":"2.0","id":7,"method":null,"result":{what}}}"#),
            format!(r#"{{"jsonrpc":"2.\u0031","id":7,"result":{what}}}"#),
            format!(r#"{{"jsonrpc":2.0,"id":7,"result":{what}}}"#),
        ] {
            assert_eq!(read(other), None, "{why}");
        }
    }
    // The same few that are read are answers however they are written.
    let escaped = br#"{"jsonrpc":"2.\u0030","id":7,"re\u0073ult":null}"#;
    let read = message::read(escaped);
    assert_eq!(read, Some(Message::Answer(7, Ok(Value::Null))));
    let oddly = r#"{"jsonrpc":"2.0","id":1,"error":{"code":"x"}}"#;
    let Some(Message::Answer(1, Err(fault))) = message::read(oddly.as_bytes()) else {
        panic!("an error is one however it is written");
    };
    assert_eq!((fault.code, fault.message.as_str()), (0, ""));
    assert_eq!(format!("{fault:?}"), "fault 0");
}

// --- The arguments a schema marks ---

#[test]
fn a_marked_argument_is_said_in_a_header_and_a_schema_marked_otherwise_is_none() {
    let marked = |kind: Json, name: &str| serde_json::json!({ "type": kind, "x-mcp-header": name });
    let schema = serde_json::json!({ "type": "object", "properties": {
        "repo": marked("string".into(), "Repo"),
        "page": marked("integer".into(), "Page"),
        "deep": { "type": "object", "properties": {
            "yes": marked(serde_json::json!(["null", "boolean"]), "Yes"),
        } },
        // What an annotation holds marks nothing.
        "other": { "default": { "x-mcp-header": "No" }, "type": "string" },
    } });
    let mirrored = |arguments: Json| {
        let said = marks::mirrored(&value(&schema), &value(&arguments)).unwrap();
        said.into_iter()
            .collect::<std::collections::BTreeMap<_, _>>()
    };
    let all = mirrored(serde_json::json!({
        "repo": "météo", "page": 7, "deep": { "yes": true }, "other": "x"
    }));
    let of = |name: &str| all.get(name).map(String::as_str);
    assert_eq!(all.len(), 3);
    assert_eq!(of("mcp-param-repo"), Some("=?base64?bcOpdMOpbw==?="));
    assert_eq!(of("mcp-param-page"), Some("7"));
    assert_eq!(of("mcp-param-yes"), Some("true"));
    // Left out, or of what no header says.
    let huge: Json = serde_json::from_str("9007199254740992").unwrap();
    let none = serde_json::json!({ "repo": null, "page": huge, "deep": { "yes": "true" } });
    assert_eq!(
        mirrored(none).into_keys().collect::<Vec<_>>(),
        ["mcp-param-yes"]
    );
    assert!(mirrored(serde_json::json!({ "repo": ["a"], "page": 1.5 })).is_empty());

    let property = |property: Json| serde_json::json!({ "properties": { "a": property } });
    let twice = serde_json::json!({ "properties": {
        "a": marked("string".into(), "Same"), "b": marked("string".into(), "same"),
    } });
    for schema in [
        marked("object".into(), "Root"),
        property(marked("number".into(), "A")),
        property(marked(serde_json::json!(["string", "integer"]), "A")),
        property(serde_json::json!({ "x-mcp-header": "A" })),
        property(marked("string".into(), "")),
        property(marked("string".into(), "a b")),
        property(marked("string".into(), "K\u{212a}")),
        property(serde_json::json!({ "type": "string", "x-mcp-header": 7 })),
        // Where no one argument is.
        property(serde_json::json!({ "items": marked("string".into(), "A") })),
        property(serde_json::json!({ "anyOf": [marked("string".into(), "A")] })),
        serde_json::json!({ "$defs": { "a": marked("string".into(), "A") } }),
        serde_json::json!({ "if": property(marked("string".into(), "A")) }),
        // One the teller would refuse, since a credential goes there.
        property(marked("string".into(), "Api-Key")),
        twice,
    ] {
        let mirrored = marks::mirrored(&value(&schema), &Value::Null);
        assert_eq!(mirrored, None, "{schema}");
    }
}

// --- A server at a URL ---

/// One response of a server that is played.
struct Response {
    status: u16,
    headers: Vec<(String, String)>,
    /// Its body as it comes, and whether it ends.
    pieces: VecDeque<Result<Vec<u8>, Refusal>>,
    ends: bool,
}

fn response(status: u16, kind: &str, body: &str) -> Response {
    Response {
        status,
        headers: vec![("Content-Type".to_owned(), kind.to_owned())],
        pieces: [Ok(body.as_bytes().to_vec())].into(),
        ends: true,
    }
}

impl Response {
    fn header(mut self, name: &str, value: &str) -> Self {
        self.headers.push((name.to_owned(), value.to_owned()));
        self
    }
}

struct Pieces(VecDeque<Result<Vec<u8>, Refusal>>, bool);

impl Items<Result<Vec<u8>, Refusal>> for Pieces {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        Box::pin(async move {
            if self.0.is_empty() && !self.1 {
                std::future::pending::<()>().await;
            }
            self.0.pop_front()
        })
    }
}

/// A request as a server at a URL was sent it.
struct Asked {
    headers: Vec<(String, String)>,
    body: Json,
}

type Responds = Box<dyn FnMut(&Asked) -> Result<Response, Refusal> + Send>;

/// A server that answers each request as `responds` says.
struct Site {
    responds: Mutex<Responds>,
    asked: Record,
}

impl Posts for Site {
    fn post(&self, post: Post) -> BoxFuture<'_, Result<Attached, Refusal>> {
        let asked = Asked {
            headers: post.headers,
            body: serde_json::from_slice(&post.body).unwrap(),
        };
        let response = self.responds.lock().unwrap()(&asked);
        self.asked.lock().unwrap().push(asked);
        Box::pin(async move {
            let Response {
                status,
                headers,
                pieces,
                ends,
            } = response?;
            let body = Source::new(Pieces(pieces, ends));
            Ok(Attached {
                status,
                headers,
                body,
            })
        })
    }
}

type Record = Arc<Mutex<Vec<Asked>>>;

fn site(
    responds: impl FnMut(&Asked) -> Result<Response, Refusal> + Send + 'static,
) -> (Http<Site>, Record) {
    let asked = Record::default();
    let site = Site {
        responds: Mutex::new(Box::new(responds)),
        asked: asked.clone(),
    };
    (Http(site), asked)
}

const JSON: &str = "application/json";

/// What answers the request `asked` as `result`.
fn answers(asked: &Asked, result: Json) -> Result<Response, Refusal> {
    let id = &asked.body["id"];
    let answer = serde_json::json!({ "jsonrpc": "2.0", "id": id, "result": result });
    Ok(response(200, JSON, &answer.to_string()))
}

fn faults(asked: &Asked, code: i64) -> Result<Response, Refusal> {
    let error = serde_json::json!({ "code": code, "message": "a stranger's words" });
    let answer = serde_json::json!({ "jsonrpc": "2.0", "id": asked.body["id"], "error": error });
    Ok(response(200, JSON, &answer.to_string()))
}

fn has_tools() -> Json {
    serde_json::json!({ "capabilities": { "tools": {} }, "resultType": "complete" })
}

/// How long everything of a test may take, on a clock that waits for nobody.
fn soon() -> Instant {
    Instant::now() + Duration::from_secs(15)
}

async fn greets(transport: &dyn Transport) -> Result<(Greeted, bool), Unanswered> {
    let numbers = AtomicU64::new(0);
    let client = Client {
        transport,
        numbers: &numbers,
    };
    client.greets(soon()).await
}

fn reason(why: Unanswered) -> String {
    match why {
        Unanswered::Refused(why) | Unanswered::Unread(why) | Unanswered::Lost(why) => {
            why.reason.as_str().to_owned()
        }
        Unanswered::Forgotten => "forgotten".to_owned(),
    }
}

/// Every request a server was sent so far.
fn taken(asked: &Record) -> Vec<Asked> {
    std::mem::take(&mut *asked.lock().unwrap())
}

#[tokio::test(start_paused = true)]
async fn a_server_of_the_current_revision_is_asked_what_it_offers_and_nothing_else() {
    let (http, asked) = site(|asked| answers(asked, has_tools()));
    let (greeted, tools) = greets(&http).await.unwrap();
    assert_eq!((greeted.revision, tools), (Revision::Current, true));
    let asked = taken(&asked);
    let [discover] = asked.as_slice() else {
        panic!("{} requests", asked.len())
    };
    assert_eq!(discover.body["method"], "server/discover");
    let of = |name: &str| {
        discover
            .headers
            .iter()
            .find(|(it, _)| it == name)
            .unwrap()
            .1
            .clone()
    };
    assert_eq!(of("accept"), "application/json, text/event-stream");
    assert_eq!(of("mcp-method"), "server/discover");
    assert_eq!(of("mcp-protocol-version"), message::CURRENT);
    // One that declares no tools is asked for none.
    let (http, _) = site(|asked| answers(asked, serde_json::json!({ "capabilities": {} })));
    assert!(!greets(&http).await.unwrap().1);
}

type Refuses = fn(&Asked) -> Result<Response, Refusal>;

/// What an older server does, by what it says to a request it cannot read.
fn older(first: Refuses) -> (Http<Site>, Record) {
    older_in("session-0001", first)
}

/// The same, in a session of this name.
fn older_in(session: &'static str, first: Refuses) -> (Http<Site>, Record) {
    site(move |asked| match asked.body["method"].as_str().unwrap() {
        "server/discover" => first(asked),
        "initialize" => {
            let result = serde_json::json!({ "capabilities": { "tools": {} } });
            Ok(answers(asked, result)?.header("Mcp-Session-Id", session))
        }
        "notifications/initialized" => Ok(response(202, "", "")),
        "tools/list" => answers(asked, serde_json::json!({ "tools": [{ "name": "t" }] })),
        other => panic!("{other}"),
    })
}

#[tokio::test(start_paused = true)]
async fn a_server_that_speaks_only_the_older_revision_is_greeted_by_a_handshake() {
    let refusals: [Refuses; 7] = [
        |_| Ok(response(400, "text/plain", "Bad Request")),
        |_| Ok(response(404, JSON, "")),
        |_| {
            let body =
                r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"No session"}}"#;
            Ok(response(400, JSON, body))
        },
        // In the words JSON-RPC has for everybody.
        |_| {
            let body =
                r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"No session"}}"#;
            Ok(response(400, JSON, body))
        },
        |_| {
            let body = r#"{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"What?"}}"#;
            Ok(response(404, JSON, body))
        },
        |asked| faults(asked, message::METHOD_NOT_FOUND),
        |asked| faults(asked, message::INVALID_PARAMS),
    ];
    for refusal in refusals {
        let (http, asked) = older(refusal);
        let numbers = AtomicU64::new(0);
        let client = Client {
            transport: &http,
            numbers: &numbers,
        };
        let (greeted, tools) = client.greets(soon()).await.unwrap();
        assert_eq!((greeted.revision, tools), (Revision::Older, true));
        assert_eq!(listed(&client, &greeted).await.unwrap().len(), 1);
        let asked = taken(&asked);
        let of = |at: usize, name: &str| {
            let mut headers = asked[at].headers.iter();
            headers
                .find(|(it, _)| it == name)
                .map(|(_, value)| value.as_str())
        };
        let (handshake, told, list) = (&asked[1], &asked[2], &asked[3]);
        assert_eq!(handshake.body["params"]["protocolVersion"], message::OLDER);
        assert_eq!(handshake.body["params"]["clientInfo"]["name"], "cyfr");
        assert_eq!(of(1, "mcp-session-id"), None);
        assert_eq!(told.body.get("id"), None);
        assert_eq!(list.body["params"].get("_meta"), None);
        for at in [2, 3] {
            assert_eq!(of(at, "mcp-session-id"), Some("session-0001"));
            assert_eq!(of(at, "mcp-method"), None);
        }
        assert!(!format!("{greeted:?}").contains("session-0001"));
    }
}

#[tokio::test(start_paused = true)]
async fn a_greeting_that_is_refused_for_anything_else_is_no_older_server_s() {
    let unknown = Refusal::new(Class::Uncertain, Reason::new("send_uncertain"), "Lost.");
    let unfound = Refusal::new(Class::Unavailable, Reason::new("unfound"), "Nowhere.");
    let cases: Vec<(Responds, &str)> = vec![
        (
            Box::new(|_| Ok(response(401, JSON, ""))),
            "tool_server_not_let_in",
        ),
        (
            Box::new(|_| Ok(response(403, JSON, ""))),
            "tool_server_not_let_in",
        ),
        (
            Box::new(|_| Ok(response(429, JSON, ""))),
            "tool_server_asked_too_often",
        ),
        // It read the request and wants another revision of it.
        (
            Box::new(|_| {
                let body = r#"{"jsonrpc":"2.0","id":1,"error":{"code":-32022,"message":"no"}}"#;
                Ok(response(400, JSON, body))
            }),
            "tool_server_turned_away",
        ),
        (
            Box::new(|_| Ok(response(302, JSON, ""))),
            "tool_server_sends_elsewhere",
        ),
        (
            Box::new(|_| Ok(response(500, JSON, "{}"))),
            "tool_server_troubled",
        ),
        // Whoever answers waited no longer, and says nothing of the server.
        (
            Box::new(|_| Ok(response(408, JSON, ""))),
            "tool_server_troubled",
        ),
        (
            Box::new(|_| Ok(response(499, JSON, ""))),
            "tool_server_troubled",
        ),
        (
            Box::new(|asked| faults(asked, -32_022)),
            "tool_server_not_greeted",
        ),
        (
            Box::new(|_| Ok(response(200, JSON, "<html>"))),
            "tool_server_answer_unknown",
        ),
        (
            Box::new(|_| Ok(response(200, JSON, ""))),
            "tool_server_answer_unknown",
        ),
        (
            Box::new(|asked| answers(asked, serde_json::json!({ "resultType": "input_required" }))),
            "tool_server_asked_back",
        ),
        (
            Box::new(move |_| Err(unknown.clone())),
            "tool_server_troubled",
        ),
        (Box::new(move |_| Err(unfound.clone())), "unfound"),
    ];
    for (responds, expected) in cases {
        let (http, asked) = site(responds);
        let why = greets(&http).await.unwrap_err();
        assert_eq!(reason(why), expected);
        assert_eq!(asked.lock().unwrap().len(), 1, "{expected}");
    }
}

#[tokio::test(start_paused = true)]
async fn a_session_that_cannot_be_sent_back_or_hidden_opens_nothing() {
    for name in [
        "short",
        "has a space in it",
        "météo-session",
        &"s".repeat(1_025),
    ] {
        let name = name.to_owned();
        let (http, _) = site(move |asked| match asked.body["method"].as_str() {
            Some("initialize") => Ok(answers(asked, has_tools())?.header("mcp-session-id", &name)),
            _ => Ok(response(400, JSON, "")),
        });
        let why = greets(&http).await.unwrap_err();
        assert_eq!(reason(why), "tool_server_session_unknown");
    }
}

fn current() -> (Http<Site>, Record) {
    site(|asked| answers(asked, has_tools()))
}

/// Uses `tool` over what `responds`, once a server of the current revision
/// was greeted.
async fn uses(
    responds: impl FnMut(&Asked) -> Result<Response, Refusal> + Send + 'static,
) -> (Result<Used, Unanswered>, Record) {
    let (greeted, _) = greets(&current().0).await.unwrap();
    let (http, asked) = site(responds);
    let numbers = AtomicU64::new(40);
    let client = Client {
        transport: &http,
        numbers: &numbers,
    };
    let schema = serde_json::json!({ "properties": {
        "repo": { "type": "string", "x-mcp-header": "Repo" }
    } });
    let arguments = serde_json::json!({ "repo": "cyfr", "n": 1.50 });
    let what = Use {
        tool: "issues.list",
        schema: &value(&schema),
        arguments: &value(&arguments),
    };
    (client.uses(&greeted, &what, soon()).await, asked)
}

#[tokio::test(start_paused = true)]
async fn a_tool_is_asked_once_and_what_it_says_is_given_as_it_is() {
    let (used, asked) = uses(|asked| {
        answers(
            asked,
            serde_json::json!({
                "content": [{ "type": "text", "text": "two" }], "structuredContent": { "n": 2 },
                "isError": false, "resultType": "complete", "_meta": { "x": 1 },
            }),
        )
    })
    .await;
    let used = used.unwrap();
    assert_eq!(
        used.content,
        r#"{"content":[{"text":"two","type":"text"}],"structuredContent":{"n":2}}"#
    );
    assert!(!used.failed && !used.cut && !used.unlike);
    assert!(!format!("{used:?}").contains("two"));
    let asked = taken(&asked);
    let [call] = asked.as_slice() else {
        panic!("{} requests", asked.len())
    };
    assert_eq!(call.body["id"], 41);
    assert_eq!(call.body["params"]["name"], "issues.list");
    let arguments = &call.body["params"]["arguments"];
    assert_eq!(arguments, &serde_json::json!({ "repo": "cyfr", "n": 1.5 }));
    let of = |name: &str| {
        call.headers
            .iter()
            .find(|(it, _)| it == name)
            .unwrap()
            .1
            .clone()
    };
    assert_eq!(
        (of("mcp-name"), of("mcp-param-repo")),
        ("issues.list".into(), "cyfr".into())
    );
}

#[tokio::test(start_paused = true)]
async fn a_tool_that_failed_says_so_and_so_does_a_server_that_has_none() {
    let failed =
        |asked: &Asked| answers(asked, serde_json::json!({ "content": [], "isError": true }));
    let used = uses(failed).await.0.unwrap();
    assert_eq!(
        (used.content.as_str(), used.failed),
        (r#"{"content":[]}"#, true)
    );
    assert!(!used.unlike);
    for (code, unlike) in [
        (message::METHOD_NOT_FOUND, true),
        (message::INVALID_PARAMS, true),
        (-32_603, false),
    ] {
        let used = uses(move |asked| faults(asked, code)).await.0.unwrap();
        assert_eq!(used.content, r#"{"error":"a stranger's words"}"#);
        assert_eq!((used.failed, used.unlike), (true, unlike), "{code}");
    }
}

#[tokio::test(start_paused = true)]
async fn an_answer_too_long_for_its_caller_is_cut_and_says_so() {
    let long = |asked: &Asked| {
        let text = "é".repeat(128 * 1024);
        answers(
            asked,
            serde_json::json!({ "content": [{ "type": "text", "text": text }] }),
        )
    };
    let used = uses(long).await.0.unwrap();
    assert!(used.cut && !used.failed);
    assert!((128 * 1024 - 3..=128 * 1024).contains(&used.content.len()));
    assert!(used.content.starts_with(r#"{"content":[{"text":"é"#));
}

/// The events of a stream that answers the request `asked` in its midst.
fn stream(asked: &Asked) -> Vec<String> {
    let id = &asked.body["id"];
    let answer = |id: Json, n: u64| {
        let answer = serde_json::json!({ "jsonrpc": "2.0", "id": id, "result": { "n": n } });
        format!("event: message\ndata: {answer}\n\n")
    };
    vec![
        ": hello\n\n".to_owned(),
        "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n".to_owned(),
        // A request of the server's own that has the same number.
        format!(
            "data: {{\"jsonrpc\":\"2.0\",\"id\":{id},\"method\":\"sampling/createMessage\"}}\n\n"
        ),
        // One of so many values that it is not read, and is no answer.
        format!(
            "data: {{\"jsonrpc\":\"2.0\",\"id\":{id},\"x\":[{}]}}\n\n",
            vec!["0"; message::MAX_VALUES].join(",")
        ),
        answer(9_999.into(), 1),
        answer(id.clone(), 2),
        answer(id.clone(), 3),
    ]
}

#[tokio::test(start_paused = true)]
async fn an_answer_is_read_out_of_a_stream_that_never_ends() {
    let (used, _) = uses(|asked| {
        let whole = stream(asked).concat().into_bytes();
        let pieces = whole
            .chunks(7_001)
            .map(|piece| Ok(piece.to_vec()))
            .collect();
        Ok(Response {
            pieces,
            ends: false,
            ..response(200, "text/event-stream; charset=utf-8", "")
        })
    })
    .await;
    assert_eq!(used.unwrap().content, r#"{"n":2}"#);
}

#[tokio::test(start_paused = true)]
async fn what_became_of_a_tool_whose_answer_is_lost_is_not_known() {
    let lost = Refusal::new(Class::Uncertain, Reason::new("send_uncertain"), "Lost.");
    let endless = |status, kind: &'static str| {
        move |_: &Asked| {
            Ok(Response {
                ends: false,
                ..response(status, kind, "")
            })
        }
    };
    let cases: Vec<(Responds, &str)> = vec![
        // The answer to another request, and one under no number.
        (
            Box::new(|_| {
                Ok(response(
                    200,
                    JSON,
                    r#"{"jsonrpc":"2.0","id":40,"result":{}}"#,
                ))
            }),
            "tool_server_answer_unknown",
        ),
        (
            Box::new(|_| {
                Ok(response(
                    200,
                    JSON,
                    r#"{"jsonrpc":"2.0","id":"41","result":{}}"#,
                ))
            }),
            "tool_server_answer_unknown",
        ),
        (
            Box::new(|asked| {
                let others = stream(asked)[..5].concat();
                Ok(response(200, "text/event-stream", &others))
            }),
            "tool_server_answer_unknown",
        ),
        (
            Box::new(|_| Ok(response(202, "", ""))),
            "tool_server_answer_unknown",
        ),
        // One that never ends, as a document and as a stream.
        (Box::new(endless(200, JSON)), "tool_server_late"),
        (
            Box::new(endless(200, "text/event-stream")),
            "tool_server_late",
        ),
        // One past every bound, whatever it would say in the end.
        (
            Box::new(|_| {
                let mib = || Ok(vec![b' '; 1024 * 1024]);
                Ok(Response {
                    pieces: std::iter::repeat_with(mib).take(9).collect(),
                    ..response(200, JSON, "")
                })
            }),
            "tool_server_answer_too_large",
        ),
        // One its own transport ends for that, before the last of it is here.
        (
            Box::new(|_| {
                Ok(Response {
                    pieces: [Ok(b"{".to_vec()), Err(sanctum::ANSWER_TOO_LARGE)].into(),
                    ..response(200, JSON, "")
                })
            }),
            "tool_server_answer_too_large",
        ),
        // And one of more values than are read, in few bytes.
        (
            Box::new(|asked| {
                let id = asked.body["id"].clone();
                let much = vec!["0"; message::MAX_VALUES].join(",");
                let answer = format!(r#"{{"jsonrpc":"2.0","id":{id},"result":[{much}]}}"#);
                Ok(response(200, JSON, &answer))
            }),
            "tool_server_answer_too_long",
        ),
        (
            Box::new({
                let lost = lost.clone();
                move |_| {
                    Ok(Response {
                        pieces: [Ok(b"{".to_vec()), Err(lost.clone())].into(),
                        ..response(200, JSON, "")
                    })
                }
            }),
            "tool_server_answer_broken_off",
        ),
        (
            Box::new(|_| Ok(response(502, JSON, ""))),
            "tool_server_troubled",
        ),
        (Box::new(move |_| Err(lost.clone())), "tool_server_troubled"),
    ];
    for (responds, expected) in cases {
        let (used, asked) = uses(responds).await;
        let Err(Unanswered::Lost(why)) = used else {
            panic!("{expected}: {used:?}");
        };
        assert_eq!(why.reason.as_str(), expected);
        assert_eq!(asked.lock().unwrap().len(), 1, "it is not asked again");
    }
}

#[tokio::test(start_paused = true)]
async fn a_session_that_is_over_was_asked_nothing_and_its_name_is_masked() {
    let (http, _) = older(|_| Ok(response(400, "", "")));
    let (greeted, _) = greets(&http).await.unwrap();
    let schema = Value::Object(Members::new());
    let what = Use {
        tool: "t",
        schema: &schema,
        arguments: &schema,
    };
    let numbers = AtomicU64::new(0);
    let echoes = |asked: &Asked| {
        let mut headers = asked.headers.iter();
        let session = headers.find(|(name, _)| name == "mcp-session-id").unwrap();
        answers(asked, serde_json::json!({ "you are": session.1 }))
    };
    let (http, _) = site(echoes);
    let client = Client {
        transport: &http,
        numbers: &numbers,
    };
    let used = client.uses(&greeted, &what, soon()).await.unwrap();
    assert_eq!(used.content, r#"{"you are":"[REDACTED]"}"#);
    let (http, _) = site(|_| Ok(response(404, "", "")));
    let client = Client {
        transport: &http,
        numbers: &numbers,
    };
    let used = client.uses(&greeted, &what, soon()).await;
    assert_eq!(used.unwrap_err(), Unanswered::Forgotten);
}

/// A name's own text may run into another form of it: `abcdefg6` and then
/// its hexadecimal, `6162636465666736`, sharing the `6`. All that either
/// covers is one mask: no piece of the name or of its hexadecimal stands
/// beside it.
#[tokio::test(start_paused = true)]
async fn a_session_name_that_runs_into_its_own_encoding_is_one_mask_with_it() {
    let (http, _) = older_in("abcdefg6", |_| Ok(response(400, "", "")));
    let (greeted, _) = greets(&http).await.unwrap();
    let schema = Value::Object(Members::new());
    let what = Use {
        tool: "t",
        schema: &schema,
        arguments: &schema,
    };
    let numbers = AtomicU64::new(0);
    let says = serde_json::json!({ "you are": "abcdefg6162636465666736" });
    let (http, _) = site(move |asked| answers(asked, says.clone()));
    let client = Client {
        transport: &http,
        numbers: &numbers,
    };
    let used = client.uses(&greeted, &what, soon()).await.unwrap();
    assert_eq!(used.content, r#"{"you are":"[REDACTED]"}"#);
}

/// The tools the server of `client` lists.
async fn listed(client: &Client<'_>, greeted: &Greeted) -> Result<Vec<Value>, Unanswered> {
    let mut tools = Vec::new();
    let mut takes = |tool: &Value| {
        tools.push(tool.clone());
        Ok(())
    };
    client.tools(greeted, soon(), &mut takes).await?;
    Ok(tools)
}

/// Lists over what `responds`.
async fn lists(
    responds: impl FnMut(&Asked) -> Result<Response, Refusal> + Send + 'static,
) -> (Result<Vec<Value>, Unanswered>, Record) {
    let (greeted, _) = greets(&current().0).await.unwrap();
    let (http, asked) = site(responds);
    let numbers = AtomicU64::new(0);
    let client = Client {
        transport: &http,
        numbers: &numbers,
    };
    (listed(&client, &greeted).await, asked)
}

#[tokio::test(start_paused = true)]
async fn a_list_is_read_page_by_page_and_no_further_than_twenty() {
    let (listed, asked) = lists(|asked| {
        let cursor = asked.body["params"]["cursor"].as_str().unwrap_or("0");
        let page: u64 = cursor.parse().unwrap();
        let mut result = serde_json::json!({ "tools": [
            { "name": format!("t{page}") },
            // Marked as the protocol does not let it be.
            { "name": format!("m{page}"), "inputSchema": { "x-mcp-header": "A" } },
        ] });
        if page < 19 {
            result["nextCursor"] = (page + 1).to_string().into();
        }
        answers(asked, result)
    })
    .await;
    assert_eq!(listed.unwrap().len(), 20);
    assert_eq!(asked.lock().unwrap().len(), 20);
    let endless = |asked: &Asked| {
        answers(
            asked,
            serde_json::json!({ "tools": [], "nextCursor": "more" }),
        )
    };
    let (listed, asked) = lists(endless).await;
    assert_eq!(reason(listed.unwrap_err()), "tool_server_list_too_long");
    assert_eq!(asked.lock().unwrap().len(), 20);
    // The bytes of all its pages are counted together.
    let wide = |asked: &Asked| {
        let text = "x".repeat(5 * 1024 * 1024);
        answers(
            asked,
            serde_json::json!({ "tools": [text], "nextCursor": "more" }),
        )
    };
    let (listed, asked) = lists(wide).await;
    assert_eq!(reason(listed.unwrap_err()), "tool_server_list_too_long");
    assert_eq!(asked.lock().unwrap().len(), 2);
    // So is one page that is past them by itself.
    let huge = |asked: &Asked| {
        let text = "x".repeat(9 * 1024 * 1024);
        answers(asked, serde_json::json!({ "tools": [text] }))
    };
    let (listed, asked) = lists(huge).await;
    assert_eq!(reason(listed.unwrap_err()), "tool_server_list_too_long");
    assert_eq!(asked.lock().unwrap().len(), 1);
}

/// One small tool that is nested past what is read is no list that is too long:
/// fewer of them would be read no better.
#[tokio::test(start_paused = true)]
async fn a_single_small_tool_with_deep_json_is_an_unreadable_answer() {
    let (listed, asked) = lists(|asked| {
        let mut schema = serde_json::json!({ "type": "string" });
        for _ in 0..140 {
            schema = serde_json::json!({ "type": "array", "items": schema });
        }
        let answer = serde_json::json!({
            "jsonrpc": "2.0",
            "id": asked.body["id"],
            "result": { "tools": [{ "name": "one", "inputSchema": schema }] },
        });
        let body = answer.to_string();
        assert!(body.len() < 8 * 1024);
        Ok(response(200, JSON, &body))
    })
    .await;
    assert_eq!(asked.lock().unwrap().len(), 1);
    assert_eq!(reason(listed.unwrap_err()), "tool_server_answer_too_long");
}

/// Nothing of a page is there any more once its tools were taken: whoever
/// takes them has them for that long alone, and may stop there.
#[tokio::test(start_paused = true)]
async fn each_page_of_a_list_is_taken_before_the_next_is_asked_for() {
    let (greeted, _) = greets(&current().0).await.unwrap();
    let (http, asked) = site(|asked| {
        let result = serde_json::json!({ "tools": [{ "name": "a" }, { "name": "b" }],
            "nextCursor": "more" });
        answers(asked, result)
    });
    let numbers = AtomicU64::new(0);
    let client = Client {
        transport: &http,
        numbers: &numbers,
    };
    let enough = Refusal::new(Class::Conflict, Reason::new("enough"), "Enough.");
    let mut taken = Vec::new();
    let mut takes = |_: &Value| {
        taken.push(asked.lock().unwrap().len());
        (taken.len() < 5).then_some(()).ok_or(enough.clone())
    };
    let listed = client.tools(&greeted, soon(), &mut takes).await;
    assert_eq!(listed, Err(Unanswered::Refused(enough.clone())));
    assert_eq!(taken, [1, 1, 2, 2, 3]);
}

#[tokio::test(start_paused = true)]
async fn what_is_no_list_is_refused() {
    assert!(
        lists(|asked| answers(asked, serde_json::json!({})))
            .await
            .0
            .unwrap()
            .is_empty()
    );
    for result in [
        serde_json::json!({ "tools": {} }),
        serde_json::json!([]),
        Json::Null,
    ] {
        let (listed, _) = lists(move |asked| answers(asked, result.clone())).await;
        assert_eq!(reason(listed.unwrap_err()), "tool_server_not_listed");
    }
    let (listed, _) = lists(|asked| faults(asked, -32_601)).await;
    assert_eq!(reason(listed.unwrap_err()), "tool_server_not_listed");
}

// --- A program ---

/// A program that speaks the protocol over its session, a message to a
/// line. It is started again after so many lines, and knows nobody then.
struct Program {
    state: Mutex<Started>,
    lines: Mutex<Vec<Json>>,
}

#[derive(Default)]
struct Started {
    greeted: bool,
    /// The lines it reads before it is started again, if it ever is.
    left: Option<usize>,
    dies: bool,
}

impl Program {
    fn new(left: Option<usize>) -> Self {
        let started = Started {
            left,
            ..Started::default()
        };
        Self {
            state: Mutex::new(started),
            lines: Mutex::default(),
        }
    }

    /// What it writes for the line `line`, or none where it is gone.
    fn says(&self, line: &str) -> Option<Vec<String>> {
        let said: Json = serde_json::from_str(line).unwrap();
        self.lines.lock().unwrap().push(said.clone());
        let mut state = self.state.lock().unwrap();
        if state.dies {
            return None;
        }
        let id = &said["id"];
        let answer = |result: Json| {
            serde_json::json!({ "jsonrpc": "2.0", "id": id, "result": result }).to_string()
        };
        let own = r#"{"jsonrpc":"2.0","id":1,"method":"roots/list"}"#.to_owned();
        Some(match said["method"].as_str().unwrap() {
            "initialize" => {
                state.greeted = true;
                vec!["not a message".to_owned(), own, answer(has_tools())]
            }
            "notifications/initialized" => Vec::new(),
            "tools/list" => vec![answer(serde_json::json!({ "tools": [{ "name": "t" }] }))],
            "tools/call" => vec![
                r#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.to_owned(),
                answer(said["params"]["arguments"].clone()),
            ],
            other => panic!("{other}"),
        })
    }
}

impl Transport for Program {
    fn greeting(&self) -> Greeting {
        Greeting::Handshake
    }

    fn ask<'a>(&'a self, sent: Sent<'a>) -> BoxFuture<'a, Result<Heard, Unanswered>> {
        Box::pin(async move {
            assert!(!sent.text.contains('\n'));
            {
                let mut state = self.state.lock().unwrap();
                if state.left == Some(0) {
                    *state = Started::default();
                } else if let Some(left) = &mut state.left {
                    *left -= 1;
                }
                // Asked for a tool by nobody it was introduced to.
                if !state.greeted && !sent.text.contains("initialize") {
                    return Err(Unanswered::Forgotten);
                }
            }
            let gone = Refusal::new(Class::Unavailable, Reason::new("program_ended"), "Gone.");
            let said = self
                .says(&sent.text)
                .ok_or(Unanswered::Lost(gone.clone()))?;
            let Some(id) = sent.id else {
                return Ok(Heard {
                    answer: None,
                    session: None,
                });
            };
            let mut messages = said.iter().map(|line| message::read(line.as_bytes()));
            let answer = messages.find_map(|message| match message {
                Some(Message::Answer(of, came)) if of == id => Some(came),
                _ => None,
            });
            let answer = Some(answer.ok_or(Unanswered::Lost(gone))?);
            Ok(Heard {
                answer,
                session: None,
            })
        })
    }
}

#[tokio::test(start_paused = true)]
async fn the_same_client_speaks_to_a_program_over_its_session() {
    let program = Program::new(None);
    let numbers = AtomicU64::new(0);
    let client = Client {
        transport: &program,
        numbers: &numbers,
    };
    let (greeted, tools) = client.greets(soon()).await.unwrap();
    assert_eq!((greeted.revision, tools), (Revision::Older, true));
    assert_eq!(listed(&client, &greeted).await.unwrap().len(), 1);
    let arguments = Document::parse(r#"{"a":[1,2.5,"x"]}"#).unwrap();
    // A mark is for whoever routes by headers, and there is none here.
    let marked = value(&serde_json::json!({ "x-mcp-header": "Root" }));
    let what = Use {
        tool: "t",
        schema: &marked,
        arguments: arguments.value(),
    };
    let used = client.uses(&greeted, &what, soon()).await.unwrap();
    assert_eq!(used.content, r#"{"a":[1,2.5,"x"]}"#);
    let methods = |lines: &[Json]| {
        lines
            .iter()
            .map(|line| line["method"].as_str().unwrap().to_owned())
            .collect::<Vec<_>>()
    };
    let lines = program.lines.lock().unwrap();
    assert_eq!(
        methods(&lines),
        [
            "initialize",
            "notifications/initialized",
            "tools/list",
            "tools/call"
        ]
    );
    let ids: Vec<_> = lines.iter().map(|line| line["id"].as_u64()).collect();
    assert_eq!(ids, [Some(1), None, Some(2), Some(3)]);
}

#[tokio::test(start_paused = true)]
async fn a_program_that_was_started_again_forgets_and_one_that_ends_is_lost() {
    let program = Program::new(Some(2));
    let numbers = AtomicU64::new(0);
    let client = Client {
        transport: &program,
        numbers: &numbers,
    };
    let (greeted, _) = client.greets(soon()).await.unwrap();
    let schema = Value::Object(Members::new());
    let what = Use {
        tool: "t",
        schema: &schema,
        arguments: &schema,
    };
    let used = client.uses(&greeted, &what, soon()).await;
    assert_eq!(used.unwrap_err(), Unanswered::Forgotten);
    // Nothing was done, so it is greeted and asked again.
    let (greeted, _) = client.greets(soon()).await.unwrap();
    client.uses(&greeted, &what, soon()).await.unwrap();
    program.state.lock().unwrap().dies = true;
    let used = client.uses(&greeted, &what, soon()).await;
    assert_eq!(reason(used.unwrap_err()), "program_ended");
}
