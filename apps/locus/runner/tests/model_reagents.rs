// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The shipped model reagents, `r:local.openai` and `r:local.openrouter`
//! (one crate, two builds), on the real binary and a scripted service end
//! (`support`), under their manifests' limits: every call Aqua makes of a
//! brain (`tests/fixtures/model_chat.json`'s `calls`, a function of
//! `model:chat/chat@1.0.0` and its args) crosses the runner's JSON
//! boundary into the build's export, and the function's result crosses
//! back as the run's output. Each answer is compared whole, with every
//! request the build asked CYFR to make for it: each names the connection
//! `api_key` and carries no credential. A stand-in provider answers those
//! requests by the URL they name: a short streamed answer, "ok", to a
//! chat, and a model listing to anything else.

mod support;

use std::time::Duration;

use serde_json::{Value, json};

use support::{Call, Fetches, Job, Reply, Service, Upstream, standard};

const SOON: Duration = Duration::from_secs(60);

const CHAT: &str = "model:chat/chat@1.0.0#chat";
const DESCRIBE: &str = "model:chat/chat@1.0.0#describe";
const MODELS: &str = "model:chat/chat@1.0.0#models";

/// A shipped build's version folder.
const OPENAI: &str = "seed/entries/local/r/openai/2.0.2";
const OPENROUTER: &str = "seed/entries/local/r/openrouter/2.0.2";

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
    assert_eq!(
        close.len(),
        1,
        "{why}: {:?}; {:?}",
        service.ops(),
        service
            .calls_of("fail")
            .first()
            .map(|fail| fail.args.clone())
    );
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
    (close[0].args["outcome"]["output"].clone(), requests)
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

/// A provider that answers every request with `status` and `body`, sent as
/// `content_type`; an empty body is no chunk at all.
fn refusing(status: u16, content_type: &'static str, body: &'static [u8]) -> Fetches {
    Box::new(move |fetch, job| {
        let call_id = fetch["call_id"].as_str().expect("a call id");
        let head = json!({"status": status, "headers": [["content-type", content_type]]});
        let mut frames = vec![support::seal_frame(
            job,
            call_id,
            0,
            "head",
            head.to_string().as_bytes(),
        )];
        if !body.is_empty() {
            frames.push(support::seal_frame(job, call_id, 1, "chunk", body));
        }
        let end = frames.len() as u64;
        frames.push(support::seal_frame(job, call_id, end, "end", b""));
        let mut upstream: Vec<Upstream> = frames.into_iter().map(Upstream::Frame).collect();
        upstream.push(Upstream::End(None));
        upstream
    })
}

/// A chat the build is asked: the first chat call of the vector.
fn a_chat() -> (String, Value) {
    calls()
        .into_iter()
        .find(|(_, document)| document["function"] == CHAT)
        .expect("a chat call")
}

/// A provider's error reaches the caller as the provider gave it: a body in
/// the provider's error shape by its message, any other body whole after
/// its status, and no body as just that, with its status. The body rides
/// beside as the provider's account.
#[test]
fn each_model_reagent_passes_a_provider_s_error_on_as_the_provider_gave_it() {
    const STRUCTURED: &[u8] = br#"{"error":{"message":"Incorrect API key provided: sk-...abcd.","type":"invalid_request_error","code":"invalid_api_key"}}"#;
    const HTML: &[u8] =
        b"<html>\r\n<head><title>502 Bad Gateway</title></head>\r\n<body>\r\n<center><h1>502 Bad Gateway</h1></center>\r\n</body>\r\n</html>\r\n";
    let cases: [(u16, &str, &[u8], Value); 4] = [
        (
            500,
            "text/plain",
            b"Internal Server Error",
            json!({"err": {"kind": "provider-error",
                           "message": "the provider answered 500: Internal Server Error",
                           "provider": "\"Internal Server Error\""}}),
        ),
        (
            502,
            "text/html",
            HTML,
            json!({"err": {"kind": "provider-error",
                           "message": format!("the provider answered 502: {}",
                                              String::from_utf8_lossy(HTML)),
                           "provider": Value::String(String::from_utf8_lossy(HTML).into_owned())
                                           .to_string()}}),
        ),
        (
            503,
            "text/plain",
            b"",
            json!({"err": {"kind": "overloaded",
                           "message": "the provider answered 503 with no body",
                           "provider": null}}),
        ),
        (
            401,
            "application/json",
            STRUCTURED,
            json!({"err": {"kind": "authentication",
                           "message": "Incorrect API key provided: sk-...abcd.",
                           // The provider's JSON, read and written again.
                           "provider": serde_json::from_slice::<Value>(STRUCTURED)
                                           .expect("JSON").to_string()}}),
        ),
    ];
    let (why, document) = a_chat();
    let expected: Vec<(u16, Value)> = cases
        .iter()
        .map(|(status, _, _, answer)| (*status, answer.clone()))
        .collect();
    for folder in [OPENAI, OPENROUTER] {
        let answers: Vec<(u16, Value)> = cases
            .iter()
            .map(|(status, content_type, body, _)| {
                let (output, requests) = answered_by(
                    folder,
                    &why,
                    &document,
                    refusing(*status, content_type, body),
                );
                assert_eq!(requests.len(), 1, "{folder}: {status}");
                (*status, output)
            })
            .collect();
        assert_eq!(answers, expected, "{folder}");
    }
}

/// CYFR's own refusal of the request, the person's no among them, reaches
/// the caller in CYFR's own words.
#[test]
fn each_model_reagent_passes_cyfr_s_refusal_on_in_cyfr_s_own_words() {
    let (why, document) = a_chat();
    for folder in [OPENAI, OPENROUTER] {
        for (kind, message, declined) in [
            (
                "connection_not_granted",
                "Connect a key for api_key first.",
                "secret-denied",
            ),
            (
                "destination_mismatch",
                "Not this key's destination.",
                "provider-error",
            ),
        ] {
            let fetches: Fetches = Box::new(move |fetch, job| {
                let call_id = fetch["call_id"].as_str().expect("a call id");
                vec![
                    support::attached_refusal(job, call_id, kind, message),
                    Upstream::End(Some("refused")),
                ]
            });
            let (output, _) = answered_by(folder, &why, &document, fetches);
            assert_eq!(
                output,
                json!({"err": {"kind": declined, "message": message, "provider": null}}),
                "{folder}: {kind}"
            );
        }
    }
}
