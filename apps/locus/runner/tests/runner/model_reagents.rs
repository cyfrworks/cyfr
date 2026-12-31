// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The shipped model reagents, `r:local.openai` and `r:local.openrouter`
//! (one crate, two builds), on the real binary and a scripted service end
//! (`support`), under their manifests' limits: every call Aqua makes of a
//! brain (`contracts/vectors/model_chat.json`'s `calls`, a function of
//! `model:chat/chat@1.0.0` and its args) crosses the runner's JSON
//! boundary into the build's export, and the function's result crosses
//! back as the run's output. Each answer is compared whole, with every
//! request the build asked CYFR to make for it: each names the connection
//! `api_key` and carries no credential. A stand-in provider answers those
//! requests by the URL they name: a short streamed answer, "ok", to a
//! chat, and a model listing to anything else.

use std::time::Duration;

use serde_json::{Value, json};

use crate::support::{self, Call, Fetches, Job, Reply, Service, Upstream, standard};
use cyfr_runner::relay::INITIAL_CREDIT;

const SOON: Duration = Duration::from_secs(60);

const CHAT: &str = "model:chat/chat@1.0.0#chat";
const DESCRIBE: &str = "model:chat/chat@1.0.0#describe";
const MODELS: &str = "model:chat/chat@1.0.0#models";

/// A shipped build's version folder.
const OPENAI: &str = "seed/entries/local/r/openai/2.1.0";
const OPENROUTER: &str = "seed/entries/local/r/openrouter/2.1.0";

/// The model the stand-in listing names first, with its limits.
const LISTED: &str = "gpt-5.2";

/// Every call of the vector: its why and its call document.
fn calls() -> Vec<(String, Value)> {
    let calls: Vec<(String, Value)> = support::fixture("model_chat.json")["calls"]
        .as_array()
        .expect("the vector's calls")
        .iter()
        .map(|call| {
            let why = call["why"].as_str().expect("a why").to_owned();
            (
                why,
                json!({"function": call["function"], "args": call["args"]}),
            )
        })
        .collect();
    let mut functions: Vec<&str> = calls
        .iter()
        .map(|(_, call)| call["function"].as_str().expect("a function"))
        .collect();
    functions.sort_unstable();
    functions.dedup();
    assert_eq!(
        functions,
        [CHAT, DESCRIBE, MODELS],
        "the vector's calls name each function of model:chat"
    );
    calls
}

/// CYFR's answers: the run attaches, closes and is renewed as asked, and
/// every event the reagent pushes is taken.
fn cyfr(call: &Call, job: &Job) -> Reply {
    match call.op.as_str() {
        "push_deltas" => {
            let deltas = call.args["deltas"].as_array().map_or(0, Vec::len);
            Reply::Ok(json!(vec![r#"{"ok":true}"#; deltas]))
        }
        _ => standard(call, job),
    }
}

/// The stand-in provider's answer to the attached `fetch`, as CYFR seals
/// it for the fetch's call id: by the URL it names, a streamed answer to a
/// chat of either provider, the model listing, or `404` for anything else.
fn provider(fetch: &Value, job: &Job) -> Vec<Upstream> {
    let url = fetch["url"].as_str().expect("a URL");
    let (status, content_type, body) = if url.ends_with("/v1/responses") {
        (200, "text/event-stream", openai_stream())
    } else if url.ends_with("/chat/completions") {
        (200, "text/event-stream", openrouter_stream())
    } else if url.ends_with("/models") {
        (200, "application/json", listing())
    } else {
        (404, "application/json", b"{}".to_vec())
    };
    let call_id = fetch["call_id"].as_str().expect("a call id");
    let head = json!({"status": status, "headers": [["content-type", content_type]]}).to_string();
    vec![
        Upstream::Frame(support::seal_frame(
            job,
            call_id,
            0,
            "head",
            head.as_bytes(),
        )),
        Upstream::Frame(support::seal_frame(job, call_id, 1, "chunk", &body)),
        Upstream::Frame(support::seal_frame(job, call_id, 2, "end", b"")),
        Upstream::End(None),
    ]
}

/// OpenAI's Responses API streaming "ok", ended at its turn.
fn openai_stream() -> Vec<u8> {
    let delta = json!({"type": "response.output_text.delta", "delta": "ok"});
    let completed = json!({
        "type": "response.completed",
        "response": {"model": LISTED, "status": "completed", "output": [
            {"type": "message", "content": [{"type": "output_text", "text": "ok"}]}
        ], "usage": {"input_tokens": 3, "output_tokens": 1}}
    });
    format!(
        "event: response.output_text.delta\ndata: {delta}\n\n\
         event: response.completed\ndata: {completed}\n\n"
    )
    .into_bytes()
}

/// OpenRouter's Chat Completions streaming "ok", ended at its turn.
fn openrouter_stream() -> Vec<u8> {
    let chunk = json!({
        "model": LISTED,
        "choices": [{"delta": {"content": "ok"}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 3, "completion_tokens": 1}
    });
    format!("data: {chunk}\n\ndata: [DONE]\n\n").into_bytes()
}

/// The model listing, in the shape both providers answer: one model with
/// its window and output ceiling, one with neither.
fn listing() -> Vec<u8> {
    json!({"object": "list", "data": [
        {"id": LISTED, "name": LISTED, "context_length": 400_000,
         "top_provider": {"max_completion_tokens": 128_000}},
        {"id": "gpt-5.2-mini", "name": "gpt-5.2-mini"}
    ]})
    .to_string()
    .into_bytes()
}

/// What the build at `folder` answered `document` through the runner's
/// JSON boundary, and the requests it asked CYFR to make for it, each by
/// its connection, method, URL and headers.
fn answered(folder: &str, why: &str, document: &Value) -> (Value, Vec<Value>) {
    answered_by(folder, why, document, Box::new(provider))
}

/// What the build at `folder` answered `document` with `fetches` answering
/// its requests, as `answered` reads it.
fn answered_by(folder: &str, why: &str, document: &Value, fetches: Fetches) -> (Value, Vec<Value>) {
    let manifest: Value =
        serde_json::from_slice(&support::bytes(&format!("{folder}/cyfr-manifest.json")))
            .expect("a manifest");
    let mut document = document.clone();
    document["defaults"] = manifest["defaults"].clone();
    let job = Job::new(&format!("{folder}/reagent.wasm"), &document.to_string())
        .bound(manifest["caps"]["limits"].clone());
    let mut service = Service::start();
    service.assign_fetching(&job, Box::new(cyfr), fetches);
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true}),
        "{why}: {:?}; stderr: {}",
        service.ops(),
        service.errors()
    );
    let close = service.calls_of("complete");
    // A run that failed answers its failure in place of an output, so a
    // comparison names it.
    let output = match close.first() {
        Some(close) => close.args["outcome"]["output"].clone(),
        None => {
            json!({"run_failed": service.calls_of("fail").first().map(|fail| fail.args["outcome"]["error"].clone())})
        }
    };
    let requests = service
        .frames_of("fetch")
        .iter()
        .map(|fetch| {
            json!([
                fetch["connection"],
                fetch["method"],
                fetch["url"],
                fetch["headers"]
            ])
        })
        .collect();
    (output, requests)
}

/// A request the build asks CYFR to make: on the connection, as JSON, no
/// credential among its headers.
fn request(method: &str, url: &str) -> Value {
    json!([
        "api_key",
        method,
        url,
        [["content-type", "application/json"]]
    ])
}

/// The chat's answer, from either provider's stream.
fn chatted() -> Value {
    json!({"ok": {"model": LISTED, "content": [{"text": "ok"}], "stop-reason": "end-turn",
                  "usage": {"input-tokens": 3, "output-tokens": 1, "cache-read-tokens": 0,
                            "cache-write-tokens": 0}}})
}

/// What `provider`'s build says it can do, with `model`'s limits.
fn described(provider: &str, model: Value) -> Value {
    json!({"ok": {"provider": provider, "tools": true, "provider-tools": ["web_search"],
                  "media-types": ["image/jpeg", "image/png", "image/gif", "image/webp",
                                  "application/pdf"],
                  "streaming": true, "default-max-tokens": 16_384, "options": null,
                  "model": model}})
}

/// The listed model's limits.
fn listed_limits() -> Value {
    json!({"id": LISTED, "context-window": 400_000, "max-output-tokens": 128_000,
           "max-input-tokens": null})
}

/// The model a describe names, none when its argument is left out or null.
fn model_of(document: &Value) -> Option<&str> {
    document["args"].get("model").and_then(Value::as_str)
}

#[test]
fn the_openai_reagent_answers_every_call_aqua_makes_through_the_json_boundary() {
    let responses = request("POST", "https://api.openai.com/v1/responses");
    let models = request("GET", "https://api.openai.com/v1/models");
    for (why, document) in calls() {
        let expected = match (document["function"].as_str(), model_of(&document)) {
            (Some(CHAT), _) => (chatted(), vec![responses.clone()]),
            (Some(DESCRIBE), None) => (described("openai", Value::Null), vec![]),
            // A named model's limits are the build's own table's: no
            // request is made.
            (Some(DESCRIBE), Some(LISTED)) => (described("openai", listed_limits()), vec![]),
            // OpenAI's Models API reports neither limit.
            (Some(MODELS), _) => (
                json!({"ok": [
                    {"id": LISTED, "name": LISTED, "context-window": null,
                     "max-output-tokens": null},
                    {"id": "gpt-5.2-mini", "name": "gpt-5.2-mini", "context-window": null,
                     "max-output-tokens": null}
                ]}),
                vec![models.clone()],
            ),
            other => panic!("{why}: no answer is expected here of {other:?}"),
        };
        assert_eq!(answered(OPENAI, &why, &document), expected, "{why}");
    }
}

#[test]
fn the_openrouter_reagent_answers_every_call_aqua_makes_through_the_json_boundary() {
    let completions = request("POST", "https://openrouter.ai/api/v1/chat/completions");
    let models = request("GET", "https://openrouter.ai/api/v1/models");
    for (why, document) in calls() {
        let expected = match (document["function"].as_str(), model_of(&document)) {
            (Some(CHAT), _) => (chatted(), vec![completions.clone()]),
            (Some(DESCRIBE), None) => (described("openrouter", Value::Null), vec![]),
            // A named model's limits are the listing's, asked on the
            // connection.
            (Some(DESCRIBE), Some(LISTED)) => (
                described("openrouter", listed_limits()),
                vec![models.clone()],
            ),
            (Some(MODELS), _) => (
                json!({"ok": [
                    {"id": LISTED, "name": LISTED, "context-window": 400_000,
                     "max-output-tokens": 128_000},
                    {"id": "gpt-5.2-mini", "name": "gpt-5.2-mini", "context-window": null,
                     "max-output-tokens": null}
                ]}),
                vec![models.clone()],
            ),
            other => panic!("{why}: no answer is expected here of {other:?}"),
        };
        assert_eq!(answered(OPENROUTER, &why, &document), expected, "{why}");
    }
}

/// A provider that answers every request as scripted: its status (none:
/// no head at all), its body in chunks, then its end, or the transport's
/// error frame naming `failure`'s type and message in its place. Frames
/// past the runner's first credit wait for the credit it grants.
fn scripted(
    status: Option<u16>,
    content_type: &'static str,
    body: Vec<u8>,
    failure: Option<(&'static str, &'static str)>,
) -> Fetches {
    Box::new(move |fetch, job| {
        let call_id = fetch["call_id"].as_str().expect("a call id");
        let mut frames = Vec::new();
        if let Some(status) = status {
            let head = json!({"status": status, "headers": [["content-type", content_type]]});
            frames.push(support::seal_frame(
                job,
                call_id,
                0,
                "head",
                head.to_string().as_bytes(),
            ));
            for chunk in body.chunks(32_768) {
                frames.push(support::seal_frame(
                    job,
                    call_id,
                    frames.len() as u64,
                    "chunk",
                    chunk,
                ));
            }
        }
        let seq = frames.len() as u64;
        frames.push(match failure {
            Some((kind, message)) => support::seal_frame(
                job,
                call_id,
                seq,
                "error",
                json!({"type": kind, "message": message})
                    .to_string()
                    .as_bytes(),
            ),
            None => support::seal_frame(job, call_id, seq, "end", b""),
        });
        let mut sent = 0;
        let mut upstream = Vec::new();
        for frame in frames {
            sent += frame.len() as u64;
            if sent > INITIAL_CREDIT {
                upstream.push(Upstream::AfterCredit(sent - INITIAL_CREDIT));
            }
            upstream.push(Upstream::Frame(frame));
        }
        upstream.push(Upstream::End(None));
        upstream
    })
}

/// A provider that answers every request with `status` and `body`, sent as
/// `content_type`; an empty body is no chunk at all.
fn refusing(status: u16, content_type: &'static str, body: &[u8]) -> Fetches {
    scripted(Some(status), content_type, body.to_vec(), None)
}

/// The vector's first call of `function`.
fn a_call(function: &str) -> (String, Value) {
    calls()
        .into_iter()
        .find(|(_, document)| document["function"] == function)
        .expect("a call of the function")
}

/// What each build answers each of `calls` with `fetches()` answering its
/// one request, by build and call, beside what is expected of it.
fn each_build_answers(
    calls: &[&str],
    fetches: impl Fn(&str) -> Fetches,
    expected: impl Fn(&str, &str) -> Value,
) {
    let mut answers = Vec::new();
    let mut wanted = Vec::new();
    for folder in [OPENAI, OPENROUTER] {
        for function in calls {
            let (why, document) = a_call(function);
            let (output, requests) = answered_by(folder, &why, &document, fetches(folder));
            assert_eq!(requests.len(), 1, "{folder}: {function}");
            answers.push((folder, *function, output));
            wanted.push((folder, *function, expected(folder, function)));
        }
    }
    assert_eq!(answers, wanted);
}

/// A declined answer of `kind`: `message`, and the provider's account
/// beside it when there is one.
fn declined(kind: &str, message: impl Into<String>, provider: Option<String>) -> Value {
    json!({"err": {"kind": kind, "message": message.into(), "provider": provider}})
}

/// A provider's error reaches the caller once, as the provider gave it: a
/// body in the provider's error shape by its message, with the body beside
/// it as the provider's account; any other body whole after its status,
/// with no account repeating it; no body as just that, with its status.
/// Chat and the model listing alike.
#[test]
fn each_model_reagent_passes_a_provider_s_error_on_as_the_provider_gave_it() {
    const STRUCTURED: &[u8] = br#"{"error":{"message":"Incorrect API key provided: sk-...abcd.","type":"invalid_request_error","code":"invalid_api_key"}}"#;
    const HTML: &[u8] =
        b"<html>\r\n<head><title>502 Bad Gateway</title></head>\r\n<body>\r\n<center><h1>502 Bad Gateway</h1></center>\r\n</body>\r\n</html>\r\n";
    let html = String::from_utf8_lossy(HTML).into_owned();
    let cases: [(u16, &str, &[u8], Value); 4] = [
        (
            500,
            "text/plain",
            b"Internal Server Error",
            declined(
                "provider-error",
                "the provider answered 500: Internal Server Error",
                None,
            ),
        ),
        (
            502,
            "text/html",
            HTML,
            declined(
                "provider-error",
                format!("the provider answered 502: {html}"),
                None,
            ),
        ),
        (
            503,
            "text/plain",
            b"",
            declined("overloaded", "the provider answered 503 with no body", None),
        ),
        (
            401,
            "application/json",
            STRUCTURED,
            // The provider's JSON, read and written again.
            declined(
                "authentication",
                "Incorrect API key provided: sk-...abcd.",
                Some(
                    serde_json::from_slice::<Value>(STRUCTURED)
                        .expect("JSON")
                        .to_string(),
                ),
            ),
        ),
    ];
    for (status, content_type, body, expected) in cases {
        each_build_answers(
            &[CHAT, MODELS],
            |_| refusing(status, content_type, body),
            |_, _| expected.clone(),
        );
    }
}

/// A body too long for the reagent's answer is never a trap nor an output
/// past the runner's bound: the 400,000 bytes 2.0.2 recorded whole are
/// recorded whole, once, and a body of 5 MiB is cut where its JSON passes
/// 512 KiB, the message saying so and how long the body was.
#[test]
fn a_long_error_body_is_carried_once_and_one_past_the_answer_s_room_is_cut_and_said() {
    let long = "a".repeat(400_000 - 4) + "tail";
    each_build_answers(
        &[CHAT, MODELS],
        |_| refusing(500, "text/plain", long.as_bytes()),
        |_, _| {
            declined(
                "provider-error",
                format!("the provider answered 500: {long}"),
                None,
            )
        },
    );
    let past = "a".repeat(5_242_880 - 4) + "tail";
    each_build_answers(
        &[CHAT, MODELS],
        |_| refusing(500, "text/plain", past.as_bytes()),
        |_, _| {
            declined(
                "provider-error",
                format!(
                    "the provider answered 500 with a body of 5242880 bytes, cut here to its first 524288: {}",
                    "a".repeat(524_288)
                ),
                None,
            )
        },
    );
}

/// An error answer's status, the body that arrived, the transport's error
/// that ended it (its type and message), and the message the caller is
/// answered.
type Broken = (
    u16,
    &'static [u8],
    (&'static str, &'static str),
    &'static str,
);

/// An error answer that breaks off after its head says its status, what of
/// its body arrived and the transport's own reason it ended.
#[test]
fn an_error_answer_that_breaks_off_says_what_arrived_and_why() {
    let cases: [Broken; 3] = [
        (
            502,
            b"prefix",
            ("http_error", "HTTP request failed: closed"),
            "the provider answered 502, then its answer broke off (HTTP request failed: closed): prefix",
        ),
        (
            500,
            b"",
            ("timeout", "HTTP request timed out"),
            "the provider answered 500, then its answer broke off (HTTP request timed out) with no body",
        ),
        (
            500,
            b"prefix",
            (
                "response_too_large",
                "Response body exceeds limit (5242880 bytes)",
            ),
            "the provider answered 500, then its answer broke off (Response body exceeds limit (5242880 bytes)): prefix",
        ),
    ];
    for (status, body, failure, message) in cases {
        each_build_answers(
            &[CHAT, MODELS],
            |_| scripted(Some(status), "text/plain", body.to_vec(), Some(failure)),
            |_, _| declined("provider-error", message, None),
        );
    }
}

/// The provider's error object is its error whatever status carried it: a
/// success that carries one is declined with it, as given.
#[test]
fn a_provider_s_error_in_a_success_is_the_provider_s_error() {
    let body = br#"{"error":{"code":500,"message":"model service failed"}}"#;
    each_build_answers(
        &[CHAT, MODELS],
        |_| refusing(200, "application/json", body),
        |_, _| {
            declined(
                "provider-error",
                "model service failed",
                Some(String::from_utf8_lossy(body).into_owned()),
            )
        },
    );
}

/// A member named `error` that is null is no error: a success that carries
/// one beside its answer is that success, the listing listed and the chat
/// answered.
#[test]
fn a_success_whose_error_member_is_null_is_a_success() {
    let mut listing: Value = serde_json::from_slice(&listing()).expect("the listing");
    listing["error"] = Value::Null;
    let listing = listing.to_string().into_bytes();
    let openrouter_stream = || {
        let chunk = json!({
            "model": LISTED,
            "error": null,
            "choices": [{"delta": {"content": "ok"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 3, "completion_tokens": 1}
        });
        format!("data: {chunk}\n\ndata: [DONE]\n\n").into_bytes()
    };
    let openai_stream = || {
        let mut stream = String::from_utf8(openai_stream()).expect("text");
        stream = stream.replace(
            "\"type\":\"response.completed\"",
            "\"error\":null,\"type\":\"response.completed\"",
        );
        stream.into_bytes()
    };
    each_build_answers(
        &[CHAT, MODELS],
        |folder| {
            let listing = listing.clone();
            let chat = if folder == OPENAI {
                openai_stream()
            } else {
                openrouter_stream()
            };
            Box::new(move |fetch: &Value, job: &Job| {
                let url = fetch["url"].as_str().expect("a URL");
                let body = if url.ends_with("/models") {
                    listing.clone()
                } else {
                    chat.clone()
                };
                let mut answer = scripted(Some(200), "application/json", body, None);
                answer(fetch, job)
            })
        },
        |folder, function| match function {
            CHAT => chatted(),
            _ if folder == OPENAI => json!({"ok": [
                {"id": LISTED, "name": LISTED, "context-window": null, "max-output-tokens": null},
                {"id": "gpt-5.2-mini", "name": "gpt-5.2-mini", "context-window": null,
                 "max-output-tokens": null}
            ]}),
            _ => json!({"ok": [
                {"id": LISTED, "name": LISTED, "context-window": 400_000,
                 "max-output-tokens": 128_000},
                {"id": "gpt-5.2-mini", "name": "gpt-5.2-mini", "context-window": null,
                 "max-output-tokens": null}
            ]}),
        },
    );
}

/// The beginning of a streamed answer: some text.
fn streamed_text(folder: &str) -> &'static str {
    if folder == OPENAI {
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n"
    } else {
        "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n"
    }
}

/// A stream's named error event passes its data on as given, in both
/// builds: its message when it has one, else its text whole.
#[test]
fn a_stream_s_named_error_event_passes_its_data_on() {
    for (data, message, provider) in [
        (
            r#"{"message":"stand-in busy","code":502}"#,
            "stand-in busy",
            Some(r#"{"code":502,"message":"stand-in busy"}"#),
        ),
        (
            r#"{"code":"stand-in busy"}"#,
            r#"{"code":"stand-in busy"}"#,
            None,
        ),
        ("stand-in busy", "stand-in busy", None),
    ] {
        each_build_answers(
            &[CHAT],
            |folder| {
                let body = format!("{}event: error\ndata: {data}\n\n", streamed_text(folder));
                refusing(200, "text/event-stream", body.as_bytes())
            },
            |_, _| declined("provider-error", message, provider.map(str::to_owned)),
        );
    }
}

/// An error whose message says nothing is answered by the error's own
/// text, whole: a body by the body after its status, a stream's error by
/// its JSON text.
#[test]
fn an_error_whose_message_says_nothing_is_answered_by_its_own_text() {
    for body in [
        r#"{"error":""}"#,
        r#"{"error":{"message":"","code":"server_error"}}"#,
        r#"{"error":{"message":"  ","detail":"retry after 60"}}"#,
    ] {
        each_build_answers(
            &[CHAT, MODELS],
            |_| refusing(500, "application/json", body.as_bytes()),
            |_, _| {
                declined(
                    "provider-error",
                    format!("the provider answered 500: {body}"),
                    None,
                )
            },
        );
    }
    each_build_answers(
        &[CHAT],
        |folder| {
            let error = if folder == OPENAI {
                r#"{"type":"error","code":"server_error","message":""}"#
            } else {
                r#"{"error":{"code":500,"message":""}}"#
            };
            refusing(
                200,
                "text/event-stream",
                format!("data: {error}\n\n").as_bytes(),
            )
        },
        |folder, _| {
            let error = if folder == OPENAI {
                r#"{"code":"server_error","message":"","type":"error"}"#
            } else {
                r#"{"code":500,"message":""}"#
            };
            declined("provider-error", error, None)
        },
    );
}

/// CYFR's own refusal of the request, the person's no among them, reaches
/// the caller in CYFR's own words.
#[test]
fn each_model_reagent_passes_cyfr_s_refusal_on_in_cyfr_s_own_words() {
    for (kind, message, declined_kind) in [
        (
            "setup_required",
            "No credential here fits this request.",
            "secret-denied",
        ),
        (
            "destination_mismatch",
            "Not this key's destination.",
            "provider-error",
        ),
    ] {
        each_build_answers(
            &[CHAT, MODELS],
            |_| {
                Box::new(move |fetch: &Value, job: &Job| {
                    let call_id = fetch["call_id"].as_str().expect("a call id");
                    vec![
                        support::attached_refusal(job, call_id, kind, message),
                        Upstream::End(Some("refused")),
                    ]
                })
            },
            |_, _| declined(declined_kind, message, None),
        );
    }
}
