// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A reagent's requests, `cyfr:host/http`'s `send`, on the real binary and
//! a scripted service end (`support`): the test reagent
//! (`tests/wasm/probe`) sends them, pinned by CYFR or attached by CYFR, and
//! reads their answers as each test says. Each refusal is decided once, at
//! the hop that owns it (D5 (a)), and recorded once. Beside them, in this
//! process: the relay's places, a host call's signing, and the pure parts
//! of a URL a redirect is known by.
//!
//! Posts and permits, rooms, the head at the relay's bounds and two sends
//! awaited together are `tests/posts.rs`'s.

use std::time::Duration;

use prima::b64;
use prima::locus::host_api::Callback;
use serde_json::{Value, json};

use crate::support::{
    self, Job, PROBE, Reply, Service, Upstream, assign_next, call, pin, standard, warmed,
};
use cyfr_runner::imports::http::{RELAY_GRACE, Url, remove_dot_segments};
use cyfr_runner::relay::{self, INITIAL_CREDIT};
use cyfr_runner::time::Over;
use cyfr_runner::words;

const SOON: Duration = Duration::from_secs(60);

/// The host the tests' requests name.
const HOST: &str = "api.example.test";

// ============================================================================
// The probe's requests
// ============================================================================

/// The probe's function `function` with `args`, on a node of its own whose
/// limits are the zero limits with `limits` in their place.
fn probe(function: &str, args: Value, limits: Value) -> Job {
    Job::new(
        PROBE,
        &call(&format!("test:probe/api@0.1.0#{function}"), args),
    )
    .bound(limits)
}

/// The probe sending `ops` one after another, on a node of its own.
fn in_turn(ops: Vec<Value>) -> Job {
    probe("in-turn", json!({"ops": ops}), json!({}))
}

/// A GET of `url`, its body read whole and its end waited for.
fn get(url: &str) -> Value {
    json!({"fetch": {"method": "get", "url": url, "headers": [], "body": "", "fill": 0,
                     "end": true}})
}

/// `op`'s request with `members` in place of its own.
fn with(mut op: Value, members: Value) -> Value {
    for (name, value) in members.as_object().expect("members") {
        op["fetch"][name] = value.clone();
    }
    op
}

/// `get` of `url` naming the connection `api_key`: CYFR makes it.
fn attached(url: &str) -> Value {
    with(get(url), json!({"connection": "api_key"}))
}

/// The URL of `path` on `HOST`.
fn at(path: &str) -> String {
    format!("https://{HOST}{path}")
}

/// What a run came to once the runner reports its subtree complete.
struct Ran {
    output: Value,
    /// The runner's `complete` line.
    complete: Value,
    /// Every event it sent before.
    events: Vec<Value>,
}

impl Ran {
    /// The result of the run's `at`th op.
    fn result(&self, at: usize) -> &Value {
        &self.output["results"][at]
    }

    /// What the run's `at`th request's answer came to.
    fn fetched(&self, at: usize) -> &Value {
        &self.output["results"][at]["ok"]["fetched"]
    }

    /// Whether the runner may be reused.
    fn clean(&self) -> bool {
        self.complete["clean"] == json!(true)
    }

    /// The run's `http.request` events, in order.
    fn http_events(&self) -> Vec<&Value> {
        self.events
            .iter()
            .filter(|event| event["name"] == "http.request")
            .collect()
    }

    /// The `http.request` event of the run's request by `method`: the
    /// runner promises each request its event, not its place among the
    /// events of the run's other requests.
    fn http_event(&self, method: &str) -> &Value {
        self.http_events()
            .into_iter()
            .find(|event| event["metadata"]["method"] == method)
            .unwrap_or_else(|| panic!("no {method} event: {:?}", self.events))
    }

    /// The statuses those events name, sorted.
    fn http_statuses(&self) -> Vec<Value> {
        let mut statuses: Vec<Value> = self
            .http_events()
            .iter()
            .map(|event| event["metadata"]["status"].clone())
            .collect();
        statuses.sort_by_key(Value::to_string);
        statuses
    }
}

/// The run once the runner reports its subtree complete; each line is
/// awaited a minute, or the attempt's budget when that is longer.
fn completed(service: &Service, job: &Job) -> Ran {
    let wait = SOON.max(Duration::from_millis(job.timeout_ms));
    let mut events = Vec::new();
    let complete = loop {
        let line = service.line(wait);
        if line["type"] == "event" {
            events.push(line);
        } else {
            break line;
        }
    };
    assert_eq!(complete["type"], "complete", "{complete}");
    let close = service.calls_of("complete");
    assert_eq!(
        close.len(),
        1,
        "{:?}; {:?}; stderr: {}",
        service.ops(),
        service
            .calls_of("fail")
            .first()
            .map(|fail| fail.args.clone()),
        service.errors()
    );
    let outcome = close[0].args["outcome"].clone();
    assert_eq!(outcome["execution_id"], json!(job.execution_id));
    Ran {
        output: outcome["output"].clone(),
        complete,
        events,
    }
}

/// An op's result: CYFR's refusal of `kind`, before anything was done.
fn refused(kind: &str, message: &str) -> Value {
    json!({"err": {"refused": {"kind": kind, "message": message, "remediation": null}}})
}

/// An op's result, or a body's end: the failure of `kind` of a request done
/// or begun.
fn failed(kind: &str, message: &str) -> Value {
    json!({"err": {"failed": {"kind": kind, "message": message, "remediation": null}}})
}

/// A refusal as the runner reports it to CYFR's record.
fn denial(kind: &str, message: &str) -> Value {
    json!({"type": kind, "message": message})
}

/// The refusals the runner reported, in order.
fn denials(service: &Service) -> Vec<Value> {
    service
        .calls_of("record_denial")
        .into_iter()
        .map(|call| call.args)
        .collect()
}

/// The pins the runner asked for, in order.
fn pins(service: &Service) -> Vec<Value> {
    service
        .calls_of("egress_pin")
        .into_iter()
        .map(|call| call.args)
        .collect()
}

/// The bytes of an answer's body the probe kept.
fn body(fetched: &Value) -> Vec<u8> {
    b64::decode_carried(fetched["body"].as_str().expect("a body")).expect("base64")
}

/// The bytes the runner granted back, every fetch's.
fn credit(service: &Service) -> u64 {
    service
        .frames_of("credit")
        .iter()
        .map(|frame| frame["bytes"].as_u64().expect("bytes"))
        .sum()
}

/// The bytes the runner granted back for the run's `at`th fetch.
fn granted(service: &Service, at: usize) -> u64 {
    let re = service.frames_of("fetch")[at]["seq"]
        .as_u64()
        .expect("a seq");
    support::granted(&service.frames, re)
}

// ============================================================================
// CYFR's answers and the upstream's
// ============================================================================

/// A pin CYFR answers, `id`, of `scheme`, `host` and `port`: an IPv6 host
/// in brackets beside its address.
fn pin_of(id: &str, scheme: &str, host: &str, port: u16) -> Reply {
    let (ip, family) = match host.strip_prefix('[').and_then(|h| h.strip_suffix(']')) {
        Some(address) => (address.to_owned(), 6),
        None => ("203.0.113.10".to_owned(), 4),
    };
    Reply::Ok(
        json!({"id": id, "ip": ip, "family": family, "scheme": scheme, "port": port,
                     "host": host, "expires_at": support::now_ms() + 30_000, "ask_no": 1}),
    )
}

/// The host `url` names.
fn host_of(url: &str) -> String {
    Url::parse(url).and_then(|url| url.host).expect("a host")
}

/// CYFR's answers, each `egress_pin` a pin of the host its URL names on
/// its scheme's default port, `pin_1`, `pin_2` and on.
fn pinning() -> support::Script {
    let mut pins = 0;
    Box::new(move |call, job| match call.op.as_str() {
        "egress_pin" => {
            pins += 1;
            let url = call.args["url"].as_str().expect("a url");
            let scheme = Url::parse(url)
                .and_then(|url| url.scheme)
                .expect("a scheme");
            pin(&format!("pin_{pins}"), &scheme, &host_of(url))
        }
        _ => standard(call, job),
    })
}

/// CYFR's answers, each `egress_pin` the reply `pinned` gives for its URL.
fn pinned_by(pinned: impl Fn(&str) -> Reply + Send + 'static) -> support::Script {
    Box::new(move |call, job| match call.op.as_str() {
        "egress_pin" => pinned(call.args["url"].as_str().expect("a url")),
        _ => standard(call, job),
    })
}

/// The upstream's answers to the fetches in the order they come, and
/// nothing for any after.
fn answers(answers: Vec<Vec<Upstream>>) -> support::Fetches {
    let mut answers = answers.into_iter();
    Box::new(move |_fetch, _job| answers.next().unwrap_or_default())
}

/// The path and query a fetch names: a pinned fetch's `path`, an attached
/// one's URL's.
fn path_of(fetch: &Value) -> String {
    match fetch["path"].as_str() {
        Some(path) => path.to_owned(),
        None => {
            let url = fetch["url"].as_str().expect("a path or a URL");
            (*Url::parse(url).expect("a URL").path_and_query()).clone()
        }
    }
}

/// The upstream's answer to each fetch, by the path it names.
fn by_path(
    answer: impl Fn(&str, &Value, &Job) -> Vec<Upstream> + Send + 'static,
) -> support::Fetches {
    Box::new(move |fetch, job| answer(&path_of(fetch), fetch, job))
}

/// An upstream's whole answer: `ok` with status 200.
fn ok() -> Vec<Upstream> {
    vec![
        Upstream::Head(200, Vec::new(), b"ok".to_vec()),
        Upstream::End(None),
    ]
}

/// The call id an attached fetch names.
fn call_id(fetch: &Value) -> &str {
    fetch["call_id"].as_str().expect("a call id")
}

/// One of the attached `fetch`'s answer frames, as CYFR seals it for its
/// call id.
fn sealed(fetch: &Value, job: &Job, seq: u64, kind: &str, plain: &[u8]) -> Vec<u8> {
    support::seal_frame(job, call_id(fetch), seq, kind, plain)
}

/// The job, of `first`'s family, that `fetch` is of.
fn of_fetch(fetch: &Value, first: &Job) -> Job {
    first.of(fetch["attempt"].as_str().expect("an attempt"))
}

/// CYFR's whole answer to the attached `fetch`: `status`, `headers` and
/// `body`, sealed for its call id.
fn attached_answer(
    fetch: &Value,
    job: &Job,
    status: u16,
    headers: Value,
    body: &[u8],
) -> Vec<Upstream> {
    let head = json!({"status": status, "headers": headers}).to_string();
    vec![
        Upstream::Frame(sealed(fetch, job, 0, "head", head.as_bytes())),
        Upstream::Frame(sealed(fetch, job, 1, "chunk", body)),
        Upstream::Frame(sealed(fetch, job, 2, "end", b"")),
        Upstream::End(None),
    ]
}

/// `pieces`, each with the credit it spends, sent only once the runner's
/// credit covers it, as a service sends them, then the fetch's end once
/// every byte sent was granted back; and the bytes they spent.
fn credited(pieces: Vec<(Upstream, usize)>) -> (Vec<Upstream>, u64) {
    let mut answer = Vec::new();
    let mut sent = 0u64;
    for (piece, bytes) in pieces {
        sent += bytes as u64;
        if sent > INITIAL_CREDIT {
            answer.push(Upstream::AfterCredit(sent - INITIAL_CREDIT));
        }
        answer.push(piece);
    }
    answer.push(Upstream::AfterCredit(sent));
    answer.push(Upstream::End(None));
    (answer, sent)
}

/// The sentence CYFR answers an attached request it refuses as `kind`
/// (`contracts/vectors/host_api.json`'s `attached_fetch` refusals): the words
/// the runner's own refusal of the same request speaks.
fn cyfrs_sentence(kind: &str) -> String {
    let v = support::fixture("host_api.json");
    let call = v["calls"]
        .as_array()
        .expect("the calls")
        .iter()
        .find(|call| call["callback"] == "attached_fetch")
        .expect("an attached_fetch call");
    call["refusals"]
        .as_array()
        .expect("the refusals")
        .iter()
        .map(|refusal| {
            serde_json::from_str::<Value>(refusal["answer"].as_str().expect("an answer"))
                .expect("JSON")
        })
        .find(|answer| answer["type"] == kind)
        .and_then(|answer| answer["message"].as_str().map(str::to_owned))
        .unwrap_or_else(|| panic!("host_api.json refuses no attached request {kind}"))
}

// ============================================================================
// A pinned request
// ============================================================================

#[test]
fn a_pinned_request_is_pinned_by_cyfr_sent_naming_the_pin_and_answered_as_its_head_arrives() {
    // A header the reagent built from a credential disclosed to it rides a
    // pinned request as it is, and so does a name that repeats.
    let headers = json!([
        ["accept", "application/json"],
        ["Authorization", "Bearer sk_test"],
        ["accept", "text/plain"]
    ]);
    let posted = b"raw \x00\xff bytes";
    let mut service = Service::start();
    let job = in_turn(vec![
        with(get(&at("/v1/items?page=2")), json!({"headers": headers})),
        with(
            get(&at("/v1/items")),
            json!({"method": "post", "body": b64::encode(posted)}),
        ),
    ]);
    service.assign_fetching(
        &job,
        pinning(),
        Box::new(|_fetch, _job| {
            vec![
                Upstream::Head(
                    200,
                    vec![("content-type", "application/json".to_owned())],
                    b"{\"ok\"".to_vec(),
                ),
                Upstream::Chunk(b":true}".to_vec()),
                Upstream::End(None),
            ]
        }),
    );
    let ran = completed(&service, &job);
    for request in 0..2 {
        let fetched = ran.fetched(request);
        assert_eq!(
            (
                &fetched["status"],
                &fetched["headers"],
                &fetched["length"],
                &fetched["end"]
            ),
            (
                &json!(200),
                &json!([["content-type", "application/json"]]),
                &json!(11),
                &json!("ok")
            ),
            "{}",
            ran.output
        );
        assert_eq!(body(fetched), b"{\"ok\":true}");
    }
    assert!(ran.clean(), "{}", ran.complete);
    assert_eq!(
        pins(&service),
        [
            json!({"ask_no": 1, "url": at("/v1/items?page=2"), "purpose": "fetch"}),
            json!({"ask_no": 2, "url": at("/v1/items"), "purpose": "fetch"}),
        ]
    );
    let sent = service.frames_of("fetch");
    assert_eq!(
        (
            &sent[0]["pin"],
            &sent[0]["method"],
            &sent[0]["path"],
            &sent[0]["headers"],
            &sent[0]["body"]
        ),
        (
            &json!("pin_1"),
            &json!("GET"),
            &json!("/v1/items?page=2"),
            &headers,
            &json!("")
        )
    );
    assert_eq!(
        (&sent[1]["pin"], &sent[1]["method"], &sent[1]["path"]),
        (&json!("pin_2"), &json!("POST"), &json!("/v1/items"))
    );
    assert_eq!(
        b64::decode_carried(sent[1]["body"].as_str().expect("a body")).expect("base64"),
        posted
    );
    assert_eq!(ran.http_events().len(), 2);
    assert_eq!(
        ran.http_event("GET")["metadata"],
        json!({"entry_ref": job.reference, "method": "GET", "hostname": HOST,
               "status": 200})
    );
    assert_eq!(ran.http_event("POST")["metadata"]["method"], "POST");
    assert!(denials(&service).is_empty());
}

#[test]
fn a_host_outside_the_domains_is_refused_by_cyfrs_pin_and_recorded_by_cyfr_alone() {
    // A request forbidden for its method and for its host alike: the
    // runner checks neither, CYFR's pin refuses the host, and CYFR has
    // recorded the refusal, so the runner reports nothing.
    let mut service = Service::start();
    let job = in_turn(vec![with(
        get("https://outside.example.org/v1?k=sk-1"),
        json!({"method": "delete"}),
    )]);
    service.assign(&job, pinned_by(|_url| Reply::Error("domain", json!({}))));
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        refused(
            "domain_blocked",
            &words::pin_domain("https", "outside.example.org")
        )
    );
    assert_eq!(
        service.ops(),
        ["attach", "fetch_artifact", "egress_pin", "complete"]
    );
    assert!(service.frames_of("fetch").is_empty());
    assert!(ran.http_events().is_empty());
}

#[test]
fn a_request_by_a_scheme_the_manifest_leaves_out_is_refused_naming_scheme_and_host() {
    // CYFR refuses a scheme and a domain by one name, so the sentence blames
    // neither alone.
    let mut service = Service::start();
    let job = in_turn(vec![get(&format!("http://{HOST}/"))]);
    service.assign(&job, pinned_by(|_url| Reply::Error("domain", json!({}))));
    let ran = completed(&service, &job);
    let sentence = format!(
        "HTTP egress refused: http://{HOST} is not among the domains and schemes the manifest names"
    );
    assert_eq!(*ran.result(0), refused("domain_blocked", &sentence));
}

#[test]
fn each_pin_cyfr_refuses_answers_the_guest_naming_the_host_and_is_recorded_by_cyfr_alone() {
    // CYFR's refusals are its own and recorded already; a pin it could not
    // give (`unavailable`, or its answer lost) is the runner's own refusal,
    // of a type CYFR records none of.
    const WHYS: [&str; 5] = ["denied", "metadata", "malformed", "unavailable", "lost"];
    let expected = [
        ("private_ip_blocked", words::pin_denied(HOST)),
        ("private_ip_blocked", words::pin_metadata(HOST)),
        ("invalid_request", words::BAD_URL.to_owned()),
        ("dns_error", words::pin_unavailable(HOST)),
        ("dns_error", words::PIN_NOT_CURRENT.to_owned()),
    ];
    let mut service = Service::start();
    let job = in_turn(
        WHYS.iter()
            .map(|why| get(&at(&format!("/{why}"))))
            .collect(),
    );
    service.assign(
        &job,
        pinned_by(|url| {
            let why = WHYS
                .iter()
                .find(|why| url.ends_with(&format!("/{why}")))
                .expect("a reason");
            Reply::Error(why, json!({}))
        }),
    );
    let ran = completed(&service, &job);
    for (index, (why, (kind, message))) in WHYS.iter().zip(&expected).enumerate() {
        assert_eq!(*ran.result(index), refused(kind, message), "{why}");
    }
    assert!(denials(&service).is_empty());
    assert!(service.frames_of("fetch").is_empty());
}

#[test]
fn a_host_cyfr_finds_no_address_for_fails_as_the_network_and_is_never_refused() {
    // The run's grant admitted the host; its name resolves nowhere. CYFR
    // says so at the runner's ask for the pin, at the relay's own ask as
    // the request leaves, and in its refusal of an attached request: each
    // is the network's failure, not a refusal of the grant.
    let mut service = Service::start();
    let job = in_turn(vec![
        get(&at("/resolution")),
        get(&at("/pin_resolution")),
        attached(&at("/attached")),
    ]);
    let mut pins = pinning();
    service.assign_fetching(
        &job,
        Box::new(move |call: &support::Call, job: &Job| {
            let url = call.args["url"].as_str().unwrap_or_default();
            if call.op == "egress_pin" && url.ends_with("/resolution") {
                Reply::Error("resolution", json!({}))
            } else {
                pins(call, job)
            }
        }),
        by_path(|path, fetch, job| {
            if path == "/attached" {
                vec![
                    support::attached_refusal(
                        job,
                        call_id(fetch),
                        "dns_error",
                        &words::pin_resolution(HOST),
                    ),
                    Upstream::End(Some("refused")),
                ]
            } else {
                vec![Upstream::End(Some("pin_resolution"))]
            }
        }),
    );
    let ran = completed(&service, &job);
    for index in 0..3 {
        assert_eq!(
            *ran.result(index),
            failed("dns_error", &words::pin_resolution(HOST)),
            "{index}"
        );
    }
    // The pin refused at the runner's ask opened no fetch.
    let mut fetched: Vec<String> = service.frames_of("fetch").iter().map(path_of).collect();
    fetched.sort();
    assert_eq!(fetched, ["/attached", "/pin_resolution"]);
    assert!(denials(&service).is_empty());
}

#[test]
fn a_pin_naming_another_origin_than_the_urls_or_one_prima_would_not_read_is_refused_unsent() {
    // The second is an IPv4 address beside family 6.
    let mut service = Service::start();
    let job = in_turn(vec![get(&at("/elsewhere")), get(&at("/unread"))]);
    service.assign(
        &job,
        pinned_by(|url| {
            if url.ends_with("/elsewhere") {
                pin("pin_1", "https", "other.example.test")
            } else {
                Reply::Ok(json!({"id": "pin_2", "ip": "203.0.113.10", "family": 6,
                                 "scheme": "https", "port": 443, "host": HOST,
                                 "expires_at": support::now_ms() + 30_000, "ask_no": 1}))
            }
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        refused("dns_error", &words::pin_elsewhere(HOST))
    );
    assert_eq!(*ran.result(1), refused("dns_error", words::PIN_NOT_CURRENT));
    assert!(service.frames_of("fetch").is_empty());
    assert!(service.frames_of("close").is_empty());
    assert!(denials(&service).is_empty());
}

#[test]
fn the_relays_refusal_of_a_pinned_request_refuses_it_and_is_reported_once_when_cyfr_records_its_kind()
 {
    // The relay's service end decides a pinned request's method, scheme,
    // headers, size, rate and address before it connects: nothing was
    // done, so each is refused. An answer past its size was begun, and
    // fails. The runner records each of its refusals CYFR records, through
    // the request's watcher.
    const CODES: [&str; 8] = [
        "method_blocked",
        "scheme_blocked",
        "request_too_large",
        "rate_limited",
        "domain_blocked",
        "private_ip_blocked",
        "response_too_large",
        "invalid_request",
    ];
    let expected = [
        (words::SERVICE_METHOD.to_owned(), true),
        (words::SERVICE_SCHEME.to_owned(), true),
        (words::SERVICE_SIZE.to_owned(), true),
        (words::RATE_LIMITED.to_owned(), true),
        (words::service_domain(HOST), true),
        (words::SERVICE_METADATA.to_owned(), true),
        (words::response_too_large(5_242_880), true),
        (words::SERVICE_HEADER.to_owned(), false),
    ];
    let mut service = Service::start();
    let job = in_turn(
        CODES
            .iter()
            .map(|code| get(&at(&format!("/{code}"))))
            .collect(),
    );
    service.assign_fetching(
        &job,
        pinning(),
        by_path(|path, _fetch, _job| {
            let code = CODES
                .iter()
                .find(|code| path == format!("/{code}"))
                .expect("a code");
            vec![Upstream::End(Some(*code))]
        }),
    );
    let ran = completed(&service, &job);
    let mut recorded = Vec::new();
    for (index, (code, (message, records))) in CODES.iter().zip(&expected).enumerate() {
        let answered = if *code == "response_too_large" {
            failed(code, message)
        } else {
            refused(code, message)
        };
        assert_eq!(*ran.result(index), answered, "{code}");
        if *records {
            recorded.push(denial(code, message));
        }
    }
    let mut reported = denials(&service);
    reported.sort_by_key(Value::to_string);
    recorded.sort_by_key(Value::to_string);
    assert_eq!(reported, recorded);
    // Each ended with no head: its event says so.
    assert_eq!(ran.http_statuses(), vec![json!("error"); CODES.len()]);
}

#[test]
fn a_url_that_does_not_read_is_refused_in_the_runners_words_unpinned_and_unreported() {
    // The sentence names none of a URL's credentials; a header with no
    // name is refused with it, before anything is asked.
    let cases = [
        ("not-a-url", words::NO_HOSTNAME),
        ("http:///path", words::NO_HOSTNAME),
        (
            "http://user:secret@api.example.test/x",
            words::URL_CREDENTIALS,
        ),
        ("http://user@api.example.test/x", words::URL_CREDENTIALS),
        ("http://:@api.example.test/x", words::URL_CREDENTIALS),
        ("https://api.example.test:port/x", words::BAD_URL),
        ("https://api.example.test:0/x", words::BAD_URL),
        ("https://api.example.test:65536/x", words::BAD_URL),
    ];
    let mut ops: Vec<Value> = cases.iter().map(|(url, _)| get(url)).collect();
    ops.push(with(get(&at("/x")), json!({"headers": [["", "a"]]})));
    let mut service = Service::start();
    let job = in_turn(ops);
    service.assign(&job, Box::new(standard));
    let ran = completed(&service, &job);
    for (index, (url, message)) in cases.iter().enumerate() {
        assert_eq!(
            *ran.result(index),
            refused("invalid_request", message),
            "{url}"
        );
    }
    assert_eq!(
        *ran.result(cases.len()),
        refused("invalid_request", words::BAD_HEADERS)
    );
    assert_eq!(service.ops(), ["attach", "fetch_artifact", "complete"]);
}

#[test]
fn a_url_of_a_scheme_no_edge_admits_is_refused_scheme_blocked_and_recorded_unpinned() {
    // A reagent's URL names http or https: any other scheme is outside
    // every edge's egress schemes, refused as the scheme it is and
    // recorded as a scheme refusal, before any pin is asked.
    let cases = [
        ("ftp://api.example.test/file", Some("ftp")),
        ("FTP://api.example.test:21/file", Some("ftp")),
        ("ws://api.example.test/socket", Some("ws")),
        // A host and no scheme.
        ("//api.example.test/file", None),
    ];
    let mut service = Service::start();
    let job = in_turn(cases.iter().map(|(url, _)| get(url)).collect());
    service.assign(&job, Box::new(standard));
    let ran = completed(&service, &job);
    let mut recorded = Vec::new();
    for (index, (url, scheme)) in cases.iter().enumerate() {
        let sentence = words::scheme_blocked(*scheme);
        assert_eq!(
            *ran.result(index),
            refused("scheme_blocked", &sentence),
            "{url}"
        );
        recorded.push(denial("scheme_blocked", &sentence));
    }
    assert_eq!(denials(&service), recorded);
    assert!(pins(&service).is_empty());
    assert!(service.frames_of("fetch").is_empty());
}

#[test]
fn a_request_the_runner_refuses_in_its_own_words_is_answered_the_guest_error_vectors_sentence() {
    // `contracts/vectors/guest_error.json`'s `fetch_refusals`, each sentence
    // naming what the reagent's author changes. A case whose request holds
    // a member of no typed form (a body that is no text) is refused by the
    // world's types before any import, and is not sent.
    let vector = support::fixture("guest_error.json");
    let cases: Vec<(Value, Value)> = vector["fetch_refusals"]
        .as_array()
        .expect("the fetch refusals")
        .iter()
        .filter_map(|case| {
            let request = case["request"].as_object()?;
            if request
                .keys()
                .any(|member| member != "method" && member != "url")
            {
                return None;
            }
            let method = request["method"].as_str()?.to_ascii_lowercase();
            let op = with(get(request["url"].as_str()?), json!({"method": method}));
            let kind = case["type"].as_str().expect("a type");
            let message = case["message"].as_str().expect("a message");
            Some((op, refused(kind, message)))
        })
        .collect();
    assert!(!cases.is_empty());
    let mut service = Service::start();
    let job = in_turn(cases.iter().map(|(op, _)| op.clone()).collect());
    service.assign(&job, Box::new(standard));
    let ran = completed(&service, &job);
    for (index, (op, expected)) in cases.iter().enumerate() {
        assert_eq!(ran.result(index), expected, "{op}");
    }
    assert!(service.frames_of("fetch").is_empty());
}

#[test]
fn a_body_of_max_request_size_is_sent_and_one_byte_more_is_refused_recorded_and_unpinned() {
    let mut service = Service::start();
    let post =
        |path: &str, fill: u64| with(get(&at(path)), json!({"method": "post", "fill": fill}));
    let job = probe(
        "in-turn",
        json!({"ops": [post("/fits", 1_000), post("/over", 1_001)]}),
        json!({"max_request_size": 1_000}),
    );
    service.assign_fetching(&job, pinning(), Box::new(|_fetch, _job| ok()));
    let ran = completed(&service, &job);
    assert_eq!(ran.fetched(0)["status"], json!(200), "{}", ran.output);
    assert_eq!(
        *ran.result(1),
        refused("request_too_large", words::REQUEST_TOO_LARGE)
    );
    assert_eq!(
        denials(&service),
        [denial("request_too_large", words::REQUEST_TOO_LARGE)]
    );
    assert_eq!(pins(&service).len(), 1);
    let sent = service.frames_of("fetch");
    let bytes = b64::decode_carried(sent[0]["body"].as_str().expect("a body")).expect("base64");
    assert_eq!(bytes, (0..1_000u64).map(|at| at as u8).collect::<Vec<u8>>());
}

#[test]
fn a_request_the_relays_frame_cannot_carry_is_refused_unsent_and_unreported() {
    // A header value with a control byte, which no frame carries.
    let mut service = Service::start();
    let job = in_turn(vec![with(
        get(&at("/x")),
        json!({"headers": [["x-note", "a\u{1}b"]]}),
    )]);
    service.assign(&job, pinning());
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        refused("invalid_request", words::UNSENDABLE)
    );
    assert!(service.frames_of("fetch").is_empty());
    assert!(denials(&service).is_empty());
}

// ============================================================================
// How a request ends before its head
// ============================================================================

#[test]
fn a_connect_names_the_shorter_of_its_limits_and_a_wait_for_the_answer_the_requests() {
    // A timeout is no refusal CYFR records.
    for (timeout, ends) in [
        (
            "1s",
            vec![("connect_timeout", words::connect_timeout(1_000))],
        ),
        (
            "30s",
            vec![
                ("connect_timeout", words::connect_timeout(5_000)),
                ("timeout", words::request_timeout(30_000)),
            ],
        ),
    ] {
        let codes: Vec<&'static str> = ends.iter().map(|(code, _)| *code).collect();
        let mut service = Service::start();
        let ops = codes
            .iter()
            .map(|code| get(&at(&format!("/{code}"))))
            .collect::<Vec<_>>();
        let job = probe("in-turn", json!({"ops": ops}), json!({"timeout": timeout}));
        service.assign_fetching(
            &job,
            pinning(),
            by_path(move |path, _fetch, _job| {
                let code = codes
                    .iter()
                    .find(|code| path == format!("/{code}"))
                    .expect("a code");
                vec![Upstream::End(Some(*code))]
            }),
        );
        let ran = completed(&service, &job);
        for (index, (code, message)) in ends.iter().enumerate() {
            assert_eq!(
                *ran.result(index),
                failed("timeout", message),
                "{timeout}: {code}"
            );
        }
        assert!(denials(&service).is_empty(), "{timeout}");
    }
}

#[test]
fn a_request_whose_head_does_not_come_within_its_timeout_and_the_relays_grace_fails_timeout() {
    // A node whose timeout is one second, and an upstream that answers
    // nothing.
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [get(&at("/silent"))]}),
        json!({"timeout": "1s"}),
    );
    service.assign_fetching(&job, pinning(), support::silent_fetches());
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        failed("timeout", &words::request_timeout(1_000))
    );
    let waited = ran.output["millis"].as_u64().expect("its time");
    let bound = 1_000 + u64::try_from(RELAY_GRACE.as_millis()).expect("a grace");
    assert!(
        (bound..bound + 10_000).contains(&waited),
        "waited {waited} ms for a head bound at {bound} ms"
    );
    assert!(denials(&service).is_empty());
}

#[test]
fn a_pin_code_off_the_roster_or_a_transports_code_fails_the_request_as_the_http_error_it_names() {
    // A pinned fetch the transport lost is no doubt of CYFR's: the runner
    // is reused.
    const CODES: [&str; 5] = [
        "pin_future",
        "econnrefused",
        "http_error",
        "fetch_failed",
        "lost",
    ];
    let expected = [
        words::http_failed("pin_future"),
        words::http_failed("econnrefused"),
        words::HTTP_FAILED.to_owned(),
        words::HTTP_FAILED.to_owned(),
        words::HTTP_FAILED.to_owned(),
    ];
    let mut service = Service::start();
    let job = in_turn(
        CODES
            .iter()
            .map(|code| get(&at(&format!("/{code}"))))
            .collect(),
    );
    service.assign_fetching(
        &job,
        pinning(),
        by_path(|path, _fetch, _job| {
            let code = CODES
                .iter()
                .find(|code| path == format!("/{code}"))
                .expect("a code");
            vec![Upstream::End(Some(*code))]
        }),
    );
    let ran = completed(&service, &job);
    for (index, (code, message)) in CODES.iter().zip(&expected).enumerate() {
        assert_eq!(*ran.result(index), failed("http_error", message), "{code}");
    }
    assert!(denials(&service).is_empty());
    assert!(ran.clean(), "{}", ran.complete);
}

#[test]
fn each_pin_code_the_relay_ends_a_fetch_with_refuses_it_as_that_refused_pin_and_reports_nothing() {
    // CYFR decides the send again at the relay's own ask, before it
    // connects: nothing was done, so the request is refused, as the same
    // pin refused at the runner's ask is. Its refusal there is the
    // reagent's and recorded by CYFR already; a pin the service could not
    // take (`unavailable`, `lost`, `elsewhere`, `expired`) is the runner's
    // own refusal, of a type CYFR records none of.
    const CODES: [&str; 9] = [
        "pin_domain",
        "pin_denied",
        "pin_metadata",
        "pin_redirect_credentials",
        "pin_malformed",
        "pin_unavailable",
        "pin_lost",
        "pin_elsewhere",
        "pin_expired",
    ];
    let expected = [
        ("domain_blocked", words::pin_domain("https", HOST)),
        ("private_ip_blocked", words::pin_denied(HOST)),
        ("private_ip_blocked", words::pin_metadata(HOST)),
        ("redirect_credentials", words::redirect_refused(HOST)),
        ("invalid_request", words::BAD_URL.to_owned()),
        ("dns_error", words::pin_unavailable(HOST)),
        ("dns_error", words::PIN_NOT_CURRENT.to_owned()),
        ("dns_error", words::pin_elsewhere(HOST)),
        ("dns_error", words::pin_expired(HOST)),
    ];
    let mut service = Service::start();
    let job = in_turn(
        CODES
            .iter()
            .map(|code| get(&at(&format!("/{code}"))))
            .collect(),
    );
    service.assign_fetching(
        &job,
        pinning(),
        by_path(|path, _fetch, _job| {
            let code = CODES
                .iter()
                .find(|code| path == format!("/{code}"))
                .expect("a code");
            vec![Upstream::End(Some(*code))]
        }),
    );
    let ran = completed(&service, &job);
    for (index, (code, (kind, message))) in CODES.iter().zip(&expected).enumerate() {
        assert_eq!(*ran.result(index), refused(kind, message), "{code}");
    }
    assert_eq!(pins(&service).len(), CODES.len());
    assert_eq!(service.frames_of("fetch").len(), CODES.len());
    assert!(denials(&service).is_empty());
}

#[test]
fn the_service_ending_the_relay_in_the_middle_of_a_fetch_ends_the_runner_naming_the_attempt() {
    let mut service = Service::start();
    let job = in_turn(vec![get(&at("/x"))]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![vec![
            Upstream::Head(200, Vec::new(), b"part".to_vec()),
            Upstream::Close,
        ]]),
    );
    let exit = service.frame(SOON);
    assert_eq!(
        exit,
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
}

// ============================================================================
// The body
// ============================================================================

#[test]
fn a_body_of_exactly_max_response_size_is_read_whole_and_one_byte_more_ends_response_too_large_reported()
 {
    // A node whose answers are at most 100 bytes: one of 101 arrives in one
    // piece, and the reagent reads none of it.
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [get(&at("/100")), get(&at("/101")), get(&at("/0"))]}),
        json!({"max_response_size": 100}),
    );
    service.assign_fetching(
        &job,
        pinning(),
        by_path(|path, _fetch, _job| {
            let bytes: usize = path[1..].parse().expect("a size");
            vec![
                Upstream::Head(200, Vec::new(), vec![b'a'; bytes]),
                Upstream::End(None),
            ]
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(body(ran.fetched(0)), vec![b'a'; 100]);
    assert_eq!(ran.fetched(0)["end"], json!("ok"));
    let message = words::response_counted(101, 100);
    assert_eq!(
        (&ran.fetched(1)["status"], &ran.fetched(1)["length"]),
        (&json!(200), &json!(0))
    );
    assert_eq!(
        ran.fetched(1)["end"],
        failed("response_too_large", &message)
    );
    assert_eq!(
        (&ran.fetched(2)["length"], &ran.fetched(2)["end"]),
        (&json!(0), &json!("ok"))
    );
    // The runner's own refusal of a size, of a type CYFR records.
    assert_eq!(
        denials(&service),
        [denial("response_too_large", &message)],
        "the body the runner ended past max_response_size was not reported"
    );
}

#[test]
fn a_body_past_max_response_size_ends_there_and_drains_every_byte_granted_back() {
    // Each piece is sent once the runner granted back what came before, so
    // the reagent's reads are the pieces: the second takes it past 100
    // bytes. What arrives after is granted back as it comes, and the fetch,
    // open still, is the relay's until its end: the runner is not reused.
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [get(&at("/big"))]}),
        json!({"max_response_size": 100}),
    );
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![vec![
            Upstream::Head(200, Vec::new(), vec![b'a'; 60]),
            Upstream::AfterCredit(60),
            Upstream::Chunk(vec![b'b'; 60]),
            Upstream::AfterCredit(120),
            Upstream::Chunk(vec![b'c'; 1_000]),
        ]]),
    );
    let ran = completed(&service, &job);
    assert_eq!(body(ran.fetched(0)), vec![b'a'; 60]);
    assert_eq!(
        ran.fetched(0)["end"],
        failed("response_too_large", &words::response_counted(120, 100))
    );
    assert!(!ran.clean(), "{}", ran.complete);
    support::eventually(|| credit(&service) == 1_120);
}

#[test]
fn a_body_read_in_part_or_not_at_all_and_dropped_drains_its_fetch_every_byte_granted_back() {
    // The reagent reads 1,000 bytes of one answer and none of another, and
    // drops each body: each fetch drains, what it held and what arrives
    // after granted back. The service ends each once every byte it sent
    // was granted back, and the end still comes to the reagent waiting for
    // it.
    let mut service = Service::start();
    let job = in_turn(vec![
        with(get(&at("/part")), json!({"read": 1_000, "keep": 0})),
        with(get(&at("/unread")), json!({"read": 0})),
    ]);
    service.assign_fetching(
        &job,
        pinning(),
        Box::new(|_fetch, _job| {
            vec![
                Upstream::Head(200, Vec::new(), vec![b'x'; 100_000]),
                Upstream::AfterCredit(100_000),
                Upstream::Chunk(vec![b'y'; 50_000]),
                Upstream::AfterCredit(150_000),
                Upstream::End(None),
            ]
        }),
    );
    let ran = completed(&service, &job);
    for (index, read) in [(0, 1_000), (1, 0)] {
        let fetched = ran.fetched(index);
        assert_eq!(
            (&fetched["length"], &fetched["body"], &fetched["end"]),
            (&json!(read), &json!(""), &json!("ok")),
            "{}",
            ran.output
        );
        assert_eq!(granted(&service, index), 150_000, "{index}");
    }
    assert!(ran.clean(), "{}", ran.complete);
    assert_eq!(ran.http_statuses(), [json!(200), json!(200)]);
}

#[test]
fn a_body_is_its_bytes_as_they_arrive_however_the_upstream_cuts_them() {
    // No text is read: an invalid byte, and a character whose bytes arrive
    // apart, pass as they are.
    let mut service = Service::start();
    let job = in_turn(vec![get(&at("/bytes"))]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![vec![
            Upstream::Head(200, Vec::new(), vec![0xff]),
            Upstream::Chunk(vec![0xc3]),
            Upstream::Pause(Duration::from_millis(300)),
            Upstream::Chunk(vec![0xa9, 0x00, 0x80]),
            Upstream::End(None),
        ]]),
    );
    let ran = completed(&service, &job);
    assert_eq!(body(ran.fetched(0)), [0xff, 0xc3, 0xa9, 0x00, 0x80]);
    assert_eq!(ran.fetched(0)["end"], json!("ok"));
}

#[test]
fn a_body_that_outlives_its_pin_reads_on_to_its_end() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, Ordering};
    let expires = Arc::new(AtomicU64::new(0));
    let pinned = expires.clone();
    let mut service = Service::start();
    let long = at("/long");
    let job = in_turn(vec![get(&long)]);
    service.assign_fetching(
        &job,
        pinned_by(move |_url| {
            let expires_at = support::now_ms() + 1_000;
            pinned.store(expires_at, Ordering::SeqCst);
            Reply::Ok(json!({"id": "pin_1", "ip": "203.0.113.10", "family": 4,
                             "scheme": "https", "port": 443, "host": HOST,
                             "expires_at": expires_at, "ask_no": 1}))
        }),
        // The rest of the answer comes half a second past the pin's expiry.
        answers(vec![vec![
            Upstream::Head(200, Vec::new(), b"first ".to_vec()),
            Upstream::Pause(Duration::from_millis(1_500)),
            Upstream::Chunk(b"last".to_vec()),
            Upstream::End(None),
        ]]),
    );
    let ran = completed(&service, &job);
    let ended_at = support::now_ms();
    assert_eq!(body(ran.fetched(0)), b"first last");
    assert_eq!(ran.fetched(0)["end"], json!("ok"));
    let expired = expires.load(Ordering::SeqCst);
    assert!(
        ended_at > expired,
        "ended {ended_at}, its pin expired {expired}"
    );
    // The one pin a request asks for, when it is sent.
    assert_eq!(
        pins(&service),
        [json!({"ask_no": 1, "url": long, "purpose": "fetch"})]
    );
}

#[test]
fn an_answer_past_one_credit_window_is_read_whole_granted_back_pinned_by_its_body_attached_by_its_frames()
 {
    // Seven tenths of a window more than a window: a pinned answer in
    // pieces of 64 KiB, its credit spent by its body's bytes; an attached
    // one in frames of 32 KiB, its credit spent by each frame's bytes.
    let window = usize::try_from(INITIAL_CREDIT).expect("a size");
    let whole: Vec<u8> = (0..window + window * 7 / 10)
        .map(|at| b'a' + u8::try_from(at % 26).expect("a letter"))
        .collect();
    let sent = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let totals = sent.clone();
    let answered = whole.clone();
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [with(get(&at("/pinned")), json!({"keep": 64})),
                       with(attached(&at("/attached")), json!({"keep": 64}))]}),
        json!({"max_response_size": 3 * INITIAL_CREDIT}),
    );
    service.assign_fetching(
        &job,
        pinning(),
        Box::new(move |fetch, job| {
            let pieces: Vec<(Upstream, usize)> = if fetch.get("call_id").is_some() {
                let head = json!({"status": 200, "headers": []}).to_string();
                let mut frames = vec![sealed(fetch, job, 0, "head", head.as_bytes())];
                for (seq, chunk) in answered.chunks(32 * 1024).enumerate() {
                    frames.push(sealed(fetch, job, seq as u64 + 1, "chunk", chunk));
                }
                let seq = frames.len() as u64;
                frames.push(sealed(fetch, job, seq, "end", b""));
                frames
                    .into_iter()
                    .map(|frame| {
                        let bytes = frame.len();
                        (Upstream::Frame(frame), bytes)
                    })
                    .collect()
            } else {
                answered
                    .chunks(64 * 1024)
                    .enumerate()
                    .map(|(index, piece)| {
                        let upstream = if index == 0 {
                            Upstream::Head(200, Vec::new(), piece.to_vec())
                        } else {
                            Upstream::Chunk(piece.to_vec())
                        };
                        (upstream, piece.len())
                    })
                    .collect()
            };
            let (answer, bytes) = credited(pieces);
            totals.lock().expect("the totals").push(bytes);
            answer
        }),
    );
    let ran = completed(&service, &job);
    for index in 0..2 {
        let fetched = ran.fetched(index);
        assert_eq!(
            (&fetched["status"], &fetched["length"], &fetched["end"]),
            (&json!(200), &json!(whole.len()), &json!("ok")),
            "{index}"
        );
        assert_eq!(body(fetched), whole[..64], "{index}");
    }
    // Every byte each spent was granted back, so the service ended each.
    let sent = sent.lock().expect("the totals").clone();
    assert!(sent.iter().all(|bytes| *bytes > INITIAL_CREDIT), "{sent:?}");
    support::eventually(|| granted(&service, 0) == sent[0] && granted(&service, 1) == sent[1]);
}

// ============================================================================
// Redirects
// ============================================================================

#[test]
fn a_redirect_is_answered_as_it_is_and_the_next_request_to_its_location_is_its_hop_from_its_pin() {
    // The redirect points back at the URL asked, however its library spells
    // it, so the reagent's second request is its hop.
    let asked = "https://API.example.test:443/a/b?q=1";
    let mut service = Service::start();
    let job = in_turn(vec![get(asked), get(asked)]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![
            vec![
                Upstream::Head(
                    302,
                    vec![("Location", "../a/./b?q=1".to_owned())],
                    b"moved".to_vec(),
                ),
                Upstream::End(None),
            ],
            vec![
                Upstream::Head(200, Vec::new(), b"there".to_vec()),
                Upstream::End(None),
            ],
        ]),
    );
    let ran = completed(&service, &job);
    let moved = ran.fetched(0);
    assert_eq!(
        (&moved["status"], &moved["headers"], &moved["end"]),
        (
            &json!(302),
            &json!([["Location", "../a/./b?q=1"]]),
            &json!("ok")
        )
    );
    assert_eq!(body(moved), b"moved");
    assert_eq!(body(ran.fetched(1)), b"there");
    assert_eq!(
        pins(&service),
        [
            json!({"ask_no": 1, "url": asked, "purpose": "fetch"}),
            json!({"ask_no": 2, "url": asked, "purpose": "redirect", "from": "pin_1"}),
        ]
    );
    let sent: Vec<Value> = service
        .frames_of("fetch")
        .iter()
        .map(|fetch| fetch["pin"].clone())
        .collect();
    assert_eq!(sent, [json!("pin_1"), json!("pin_2")]);
}

#[test]
fn a_redirects_hop_is_known_by_its_host_in_any_case() {
    // A library that lowercases the Location's host asks the hop as the
    // redirect's, and CYFR decides it against its pin.
    let mut service = Service::start();
    let job = in_turn(vec![get(&at("/a")), get(&at("/a"))]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![
            vec![
                Upstream::Head(
                    302,
                    vec![("Location", "HTTPS://API.Example.TEST/a".to_owned())],
                    Vec::new(),
                ),
                Upstream::End(None),
            ],
            ok(),
        ]),
    );
    let _ = completed(&service, &job);
    assert_eq!(
        pins(&service)[1],
        json!({"ask_no": 2, "url": at("/a"), "purpose": "redirect", "from": "pin_1"})
    );
}

#[test]
fn a_same_origin_hop_carries_the_requests_credentials() {
    let landing = at("/landing");
    let headers = json!([
        ["Authorization", "Bearer sk_test"],
        ["Cookie", "session=1"],
        ["x-trace", "t"]
    ]);
    let request = with(get(&landing), json!({"headers": headers}));
    let mut service = Service::start();
    let job = in_turn(vec![request.clone(), request]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![
            vec![
                Upstream::Head(302, vec![("location", "/landing".to_owned())], Vec::new()),
                Upstream::End(None),
            ],
            vec![
                Upstream::Head(200, Vec::new(), b"landed".to_vec()),
                Upstream::End(None),
            ],
        ]),
    );
    let ran = completed(&service, &job);
    assert_eq!(body(ran.fetched(1)), b"landed");
    assert_eq!(
        pins(&service),
        [
            json!({"ask_no": 1, "url": landing, "purpose": "fetch"}),
            json!({"ask_no": 2, "url": landing, "purpose": "redirect", "from": "pin_1"}),
        ]
    );
    let sent: Vec<(Value, Value)> = service
        .frames_of("fetch")
        .iter()
        .map(|fetch| (fetch["pin"].clone(), fetch["headers"].clone()))
        .collect();
    assert_eq!(
        sent,
        [(json!("pin_1"), headers.clone()), (json!("pin_2"), headers)]
    );
}

#[test]
fn a_hop_cyfr_pins_on_another_origin_than_its_pin_is_refused_unsent_and_the_next_request_there_is_the_reagents_own()
 {
    let start = at("/redirect");
    let elsewhere = "https://other.example.test/elsewhere";
    let credentials = json!([["Authorization", "Bearer sk_test"]]);
    let hop = with(get(elsewhere), json!({"headers": credentials}));
    let mut service = Service::start();
    let job = in_turn(vec![
        with(get(&start), json!({"headers": credentials})),
        hop.clone(),
        hop,
    ]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![
            vec![
                Upstream::Head(302, vec![("location", elsewhere.to_owned())], Vec::new()),
                Upstream::End(None),
            ],
            vec![
                Upstream::Head(200, Vec::new(), b"reached".to_vec()),
                Upstream::End(None),
            ],
        ]),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        (&ran.fetched(0)["status"], &ran.fetched(0)["headers"]),
        (&json!(302), &json!([["location", elsewhere]]))
    );
    // CYFR pins the hop on its own origin, which is not its pin's.
    assert_eq!(
        *ran.result(1),
        refused(
            "redirect_credentials",
            &words::redirect_refused("other.example.test")
        )
    );
    // The hop was the redirect's alone: the reagent's next request there
    // is its own, and carries what it sends.
    assert_eq!(body(ran.fetched(2)), b"reached");
    assert_eq!(
        pins(&service),
        [
            json!({"ask_no": 1, "url": start, "purpose": "fetch"}),
            json!({"ask_no": 2, "url": elsewhere, "purpose": "redirect", "from": "pin_1"}),
            json!({"ask_no": 3, "url": elsewhere, "purpose": "fetch"}),
        ]
    );
    let sent = service.frames_of("fetch");
    assert_eq!(sent.len(), 2);
    assert_eq!(
        (&sent[1]["pin"], &sent[1]["headers"]),
        (&json!("pin_3"), &credentials)
    );
    // No refusal CYFR records (its record of denials takes
    // no `redirect_credentials`): nothing is reported.
    assert!(denials(&service).is_empty());
}

#[test]
fn cyfrs_refusal_of_a_hop_is_redirect_credentials_naming_its_host_unsent_and_unreported() {
    let login = "https://login.other.test/session";
    let credentials = json!([["Authorization", "Bearer sk_test"], ["Cookie", "session=1"]]);
    let mut service = Service::start();
    let job = in_turn(vec![
        with(get(&at("/redirect")), json!({"headers": credentials})),
        with(get(login), json!({"headers": credentials})),
    ]);
    service.assign_fetching(
        &job,
        pinned_by(move |url| {
            if url == login {
                Reply::Error("redirect_credentials", json!({}))
            } else {
                pin("pin_1", "https", HOST)
            }
        }),
        answers(vec![vec![
            Upstream::Head(302, vec![("location", login.to_owned())], Vec::new()),
            Upstream::End(None),
        ]]),
    );
    let ran = completed(&service, &job);
    assert_eq!(ran.fetched(0)["status"], json!(302));
    assert_eq!(
        *ran.result(1),
        refused(
            "redirect_credentials",
            &words::redirect_refused("login.other.test")
        )
    );
    assert_eq!(
        pins(&service)[1],
        json!({"ask_no": 2, "url": login, "purpose": "redirect", "from": "pin_1"})
    );
    assert_eq!(service.frames_of("fetch").len(), 1);
    assert!(denials(&service).is_empty());
}

#[test]
fn a_hops_pin_on_another_port_scheme_or_ipv6_host_than_its_pins_is_refused_unsent_and_the_same_origin_spelled_otherwise_is_sent()
 {
    // The reagent's request, the pin CYFR answers it, where its redirect
    // points, the hop's pin (on the hop's own origin) and the host the
    // refusal names, or none for a hop on its pin's origin.
    type Origin = (&'static str, &'static str, u16);
    const CASES: [(&str, Origin, &str, Origin, Option<&str>); 5] = [
        (
            "https://api.example.test/a1",
            ("https", "api.example.test", 443),
            "https://api.example.test:8443/b",
            ("https", "api.example.test", 8443),
            Some("api.example.test"),
        ),
        (
            "https://api.example.test:8080/a2",
            ("https", "api.example.test", 8080),
            "http://api.example.test:8080/b",
            ("http", "api.example.test", 8080),
            Some("api.example.test"),
        ),
        (
            "https://[2001:db8::1]/a3",
            ("https", "[2001:db8::1]", 443),
            "https://[2001:db8::2]/b",
            ("https", "[2001:db8::2]", 443),
            Some("2001:db8::2"),
        ),
        (
            "https://api.example.test/a4",
            ("https", "api.example.test", 443),
            "https://API.example.test:443/c",
            ("https", "api.example.test", 443),
            None,
        ),
        (
            "https://[2001:db8::1]/a5",
            ("https", "[2001:db8::1]", 443),
            "https://[2001:DB8:0::1]:443/c",
            ("https", "[2001:db8::1]", 443),
            None,
        ),
    ];
    let credentials = json!([["Authorization", "Bearer sk_test"]]);
    let ops = CASES
        .iter()
        .flat_map(|(start, _, hop, _, _)| {
            [
                with(get(start), json!({"headers": credentials})),
                with(get(hop), json!({"headers": credentials})),
            ]
        })
        .collect();
    let mut service = Service::start();
    let job = in_turn(ops);
    service.assign_fetching(
        &job,
        pinned_by(|url| {
            for (index, (start, from, hop, pinned, _)) in CASES.iter().enumerate() {
                let ((scheme, host, port), name) = if url == *start {
                    (from, "start")
                } else if url == *hop {
                    (pinned, "hop")
                } else {
                    continue;
                };
                return pin_of(&format!("{name}_{index}"), scheme, host, *port);
            }
            unreachable!("a pin of no case's URL: {url}")
        }),
        Box::new(|fetch, _job| {
            let pin = fetch["pin"].as_str().expect("a pin");
            match pin.strip_prefix("start_") {
                Some(index) => {
                    let (_, _, hop, _, _) = CASES[index.parse::<usize>().expect("an index")];
                    vec![
                        Upstream::Head(302, vec![("location", hop.to_owned())], Vec::new()),
                        Upstream::End(None),
                    ]
                }
                None => ok(),
            }
        }),
    );
    let ran = completed(&service, &job);
    let asked = pins(&service);
    let sent = service.frames_of("fetch");
    for (index, (_, _, hop, _, refusal)) in CASES.iter().enumerate() {
        assert_eq!(ran.fetched(2 * index)["status"], json!(302), "{hop}");
        assert_eq!(
            asked[2 * index + 1],
            // Each request takes the run's next number, the hop its own.
            json!({"ask_no": 2 * index + 2, "url": hop, "purpose": "redirect",
                   "from": format!("start_{index}")}),
            "{hop}"
        );
        let followed = sent
            .iter()
            .find(|fetch| fetch["pin"] == json!(format!("hop_{index}")));
        match refusal {
            Some(host) => {
                assert_eq!(
                    *ran.result(2 * index + 1),
                    refused("redirect_credentials", &words::redirect_refused(host)),
                    "{hop}"
                );
                assert!(followed.is_none(), "{hop}");
            }
            None => {
                assert_eq!(body(ran.fetched(2 * index + 1)), b"ok", "{hop}");
                assert_eq!(
                    followed.map(|fetch| fetch["headers"].clone()),
                    Some(credentials.clone()),
                    "{hop}"
                );
            }
        }
    }
    assert!(denials(&service).is_empty());
}

#[test]
fn a_run_keeps_its_latest_eight_redirects_the_oldest_forgotten_first() {
    // Nine redirects, none followed: a request to where the first points
    // is the reagent's own, to where the second or the ninth points their
    // hop.
    let mut ops: Vec<Value> = (0..9)
        .map(|index| get(&at(&format!("/r{index}"))))
        .collect();
    ops.extend([get(&at("/n0")), get(&at("/n1")), get(&at("/n8"))]);
    let mut service = Service::start();
    let job = in_turn(ops);
    service.assign_fetching(
        &job,
        pinning(),
        by_path(|path, _fetch, _job| match path.strip_prefix("/r") {
            Some(index) => vec![
                Upstream::Head(302, vec![("location", format!("/n{index}"))], Vec::new()),
                Upstream::End(None),
            ],
            None => ok(),
        }),
    );
    let ran = completed(&service, &job);
    for index in 9..12 {
        assert_eq!(body(ran.fetched(index)), b"ok", "{}", ran.output);
    }
    assert_eq!(
        pins(&service)[9..],
        [
            json!({"ask_no": 10, "url": at("/n0"), "purpose": "fetch"}),
            json!({"ask_no": 11, "url": at("/n1"), "purpose": "redirect", "from": "pin_2"}),
            json!({"ask_no": 12, "url": at("/n8"), "purpose": "redirect", "from": "pin_9"}),
        ]
    );
}

#[test]
fn the_relays_metadata_refusal_of_a_hop_refuses_it_private_ip_blocked_and_is_reported_once() {
    // The relay's connection, not the runner, refuses a metadata address
    // however CYFR pinned it, before it connects, and ends the fetch the
    // runner sent with its code.
    let latest = at("/latest");
    let mut service = Service::start();
    let job = in_turn(vec![get(&latest), get(&latest)]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![
            vec![
                Upstream::Head(302, vec![("location", "/latest".to_owned())], Vec::new()),
                Upstream::End(None),
            ],
            vec![Upstream::End(Some("private_ip_blocked"))],
        ]),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(1),
        refused("private_ip_blocked", words::SERVICE_METADATA)
    );
    assert_eq!(
        pins(&service)[1],
        json!({"ask_no": 2, "url": latest, "purpose": "redirect", "from": "pin_1"})
    );
    assert_eq!(
        denials(&service),
        [denial("private_ip_blocked", words::SERVICE_METADATA)]
    );
}

// ============================================================================
// An attached request
// ============================================================================

#[test]
fn an_attached_request_is_cyfrs_to_make_and_its_answer_opens_for_its_call_id_alone() {
    let charge = at("/v1/charge");
    let mut service = Service::start();
    let job = in_turn(vec![
        with(
            attached(&charge),
            json!({"method": "post", "headers": [["content-type", "application/json"]],
                   "body": b64::encode(b"{\"amount\":1}")}),
        ),
        attached(&charge),
    ]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        Box::new(|fetch, job| {
            attached_answer(
                fetch,
                job,
                201,
                json!([["content-type", "application/json"]]),
                b"{\"id\":7}",
            )
        }),
    );
    let ran = completed(&service, &job);
    for index in 0..2 {
        let fetched = ran.fetched(index);
        assert_eq!(
            (&fetched["status"], &fetched["headers"], &fetched["end"]),
            (
                &json!(201),
                &json!([["content-type", "application/json"]]),
                &json!("ok")
            ),
            "{}",
            ran.output
        );
        assert_eq!(body(fetched), b"{\"id\":7}");
    }
    assert!(ran.clean(), "{}", ran.complete);
    // No pin is asked: CYFR pins the request it makes.
    assert!(pins(&service).is_empty());
    let sent = service.frames_of("fetch");
    assert_eq!(
        (
            &sent[0]["connection"],
            &sent[0]["purpose"],
            &sent[0]["method"],
            &sent[0]["url"],
            &sent[0]["headers"]
        ),
        (
            &json!("api_key"),
            &json!("fetch"),
            &json!("POST"),
            &json!(charge),
            &json!([["content-type", "application/json"]])
        )
    );
    assert_eq!(
        b64::decode_carried(sent[0]["body"].as_str().expect("a body")).expect("base64"),
        b"{\"amount\":1}"
    );
    // Each attached request carries a call id of its own, sixteen bytes in
    // base64url as CYFR reads one.
    let ids: Vec<&str> = sent.iter().map(call_id).collect();
    assert_ne!(ids[0], ids[1]);
    for id in &ids {
        assert_eq!(
            (
                id.len(),
                b64::decode_url_carried(id).map(|bytes| bytes.len())
            ),
            (22, Some(16)),
            "{id}"
        );
    }
    assert_eq!(
        ran.http_event("POST")["metadata"],
        json!({"entry_ref": job.reference, "method": "POST", "hostname": HOST,
               "status": 201})
    );
}

#[test]
fn an_attached_answer_sealed_for_another_call_reads_as_no_answer() {
    let mut service = Service::start();
    let job = in_turn(vec![attached(&at("/v1/charge"))]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        Box::new(|_fetch, job| {
            let head = json!({"status": 200, "headers": []}).to_string();
            vec![Upstream::Frame(support::seal_frame(
                job,
                "ICEiIyQlJicoKSorLC0uLw",
                0,
                "head",
                head.as_bytes(),
            ))]
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(*ran.result(0), failed("http_error", words::HTTP_FAILED));
    assert!(denials(&service).is_empty());
}

#[test]
fn cyfrs_refusal_of_an_attached_request_is_refused_in_its_own_type_and_sentence_and_recorded_by_cyfr_alone()
 {
    let mut service = Service::start();
    let job = in_turn(vec![attached(&at("/v1/charge"))]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        Box::new(|fetch, job| {
            vec![
                support::attached_refusal(
                    job,
                    call_id(fetch),
                    "connection_not_granted",
                    "The connection is not granted.",
                ),
                Upstream::End(Some("refused")),
            ]
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        refused("connection_not_granted", "The connection is not granted.")
    );
    assert!(denials(&service).is_empty());
    assert_eq!(ran.http_statuses(), [json!("error")]);
}

#[test]
fn an_attached_request_cyfr_refuses_for_an_expired_grant_is_refused_and_one_it_began_and_failed_fails()
 {
    // CYFR checks the grant before it makes the request: nothing was done.
    // Its `error` frame is of a request it made: done or begun.
    let mut service = Service::start();
    let job = in_turn(vec![attached(&at("/expired")), attached(&at("/begun"))]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        by_path(|path, fetch, job| {
            if path == "/expired" {
                vec![
                    support::attached_refusal(
                        job,
                        call_id(fetch),
                        "grant_expired",
                        "The grant for this account has expired; grant it again.",
                    ),
                    Upstream::End(Some("refused")),
                ]
            } else {
                let error = json!({"type": "timeout", "message": "HTTP request timed out"});
                vec![
                    Upstream::Frame(sealed(fetch, job, 0, "error", error.to_string().as_bytes())),
                    Upstream::End(None),
                ]
            }
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        refused(
            "grant_expired",
            "The grant for this account has expired; grant it again."
        )
    );
    assert_eq!(*ran.result(1), failed("timeout", "HTTP request timed out"));
    assert!(denials(&service).is_empty());
}

#[test]
fn a_credential_or_framing_or_override_header_is_refused_by_shape_beside_a_connection_alone() {
    // Beside a connection, CYFR attaches the credential and the request is
    // read as CYFR reads it: neither refusal is a policy decision of
    // CYFR's, so nothing is reported. Without one, the same headers are
    // sent, and the relay's service end decides them.
    let credential = cyfrs_sentence("credential_header_refused");
    let cases = [
        (
            json!([["Authorization", "Bearer guest-supplied"]]),
            "credential_header_refused",
            credential.clone(),
        ),
        (
            json!([["COOKIE", "a=b"]]),
            "credential_header_refused",
            credential.clone(),
        ),
        (
            json!([["x-api-key", "k"]]),
            "credential_header_refused",
            credential,
        ),
        (
            json!([["Host", "other.test"]]),
            "invalid_request",
            words::attached_header("Host"),
        ),
        (
            json!([["X-Forwarded-For", "203.0.113.7"]]),
            "invalid_request",
            words::attached_header("X-Forwarded-For"),
        ),
        (
            json!([["X-HTTP-Method-Override", "DELETE"]]),
            "invalid_request",
            words::attached_header("X-HTTP-Method-Override"),
        ),
    ];
    let pinned_headers = json!([
        ["Authorization", "Bearer sk_test"],
        ["Host", "other.test"],
        ["X-Forwarded-For", "203.0.113.7"]
    ]);
    let mut ops: Vec<Value> = cases
        .iter()
        .map(|(headers, _, _)| with(attached(&at("/v1/charge")), json!({"headers": headers})))
        .collect();
    ops.push(with(
        get(&at("/pinned")),
        json!({"headers": pinned_headers}),
    ));
    let mut service = Service::start();
    let job = in_turn(ops);
    service.assign_fetching(
        &job,
        pinning(),
        Box::new(|_fetch, _job| vec![Upstream::End(Some("invalid_request"))]),
    );
    let ran = completed(&service, &job);
    for (index, (headers, kind, message)) in cases.iter().enumerate() {
        assert_eq!(*ran.result(index), refused(kind, message), "{headers}");
    }
    assert_eq!(
        *ran.result(cases.len()),
        refused("invalid_request", words::SERVICE_HEADER)
    );
    let sent = service.frames_of("fetch");
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["headers"], pinned_headers);
    assert!(denials(&service).is_empty());
}

#[test]
fn a_connection_that_names_no_need_is_refused_unsent_and_unreported() {
    // Neither is a refusal CYFR records (its record of denials takes
    // no `invalid_request`).
    let long = "a".repeat(40);
    let connections = ["Not A Need", "API KEY", "", "1key", long.as_str()];
    let mut service = Service::start();
    let job = in_turn(
        connections
            .iter()
            .map(|connection| with(get(&at("/x")), json!({"connection": connection})))
            .collect(),
    );
    service.assign(&job, Box::new(standard));
    let ran = completed(&service, &job);
    for (index, connection) in connections.iter().enumerate() {
        assert_eq!(
            *ran.result(index),
            refused("invalid_request", words::ATTACHED_UNREAD),
            "{connection}"
        );
    }
    assert_eq!(service.ops(), ["attach", "fetch_artifact", "complete"]);
    assert!(service.frames_of("fetch").is_empty());
}

#[test]
fn an_attached_request_the_relay_refuses_is_refused_as_its_rule_says_naming_the_host_asked_and_is_reported()
 {
    // D5 (a) keeps the asked host in the reagent's words and the report,
    // for an attached request too.
    let mut service = Service::start();
    let job = in_turn(vec![
        attached(&at("/method_blocked")),
        attached(&at("/domain_blocked")),
    ]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        by_path(|path, _fetch, _job| {
            let code = if path == "/method_blocked" {
                "method_blocked"
            } else {
                "domain_blocked"
            };
            vec![Upstream::End(Some(code))]
        }),
    );
    let ran = completed(&service, &job);
    let domain = words::service_domain(HOST);
    assert_eq!(
        *ran.result(0),
        refused("method_blocked", words::SERVICE_METHOD)
    );
    assert_eq!(*ran.result(1), refused("domain_blocked", &domain));
    // Each is reported by its own fetch's watcher after its guest was
    // answered, so the two reports arrive in either order.
    let mut reported = denials(&service);
    reported.sort_by_key(Value::to_string);
    let mut recorded = vec![
        denial("method_blocked", words::SERVICE_METHOD),
        denial("domain_blocked", &domain),
    ];
    recorded.sort_by_key(Value::to_string);
    assert_eq!(reported, recorded);
}

#[test]
fn an_attached_answer_lost_or_uncertain_leaves_the_runner_unclean_and_one_refused_does_not() {
    // What CYFR did is unknown: the runner is not reused, though nothing of
    // the relay is outstanding.
    for (code, result, clean) in [
        ("uncertain", failed("http_error", words::HTTP_FAILED), false),
        ("lost", failed("http_error", words::HTTP_FAILED), false),
        (
            "method_blocked",
            refused("method_blocked", words::SERVICE_METHOD),
            true,
        ),
    ] {
        let mut service = Service::start();
        let job = in_turn(vec![attached(&at("/v1/charge"))]);
        service.assign_fetching(
            &job,
            Box::new(standard),
            Box::new(move |_fetch, _job| vec![Upstream::End(Some(code))]),
        );
        let ran = completed(&service, &job);
        assert_eq!(*ran.result(0), result, "{code}");
        assert_eq!(ran.clean(), clean, "{code}: {}", ran.complete);
    }
}

#[test]
fn an_attached_answer_that_ends_before_its_own_end_says_so_at_its_end() {
    // Its head and a chunk, then the service's end with no code: CYFR's
    // answer is short of its `end` frame.
    let mut service = Service::start();
    let job = in_turn(vec![attached(&at("/v1/charge"))]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        Box::new(|fetch, job| {
            let head = json!({"status": 200, "headers": []}).to_string();
            vec![
                Upstream::Frame(sealed(fetch, job, 0, "head", head.as_bytes())),
                Upstream::Frame(sealed(fetch, job, 1, "chunk", b"part")),
                Upstream::End(None),
            ]
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(body(ran.fetched(0)), b"part");
    assert_eq!(
        ran.fetched(0)["end"],
        failed("http_error", words::HTTP_FAILED)
    );
    // CYFR answered what it was asked: the runner is reused.
    assert!(ran.clean(), "{}", ran.complete);
    assert!(denials(&service).is_empty());
}

#[test]
fn cyfrs_lost_refusal_of_an_attached_request_leaves_the_runner_unclean_and_its_unavailable_or_one_naming_no_call_id_reads_as_no_answer()
 {
    // CYFR's `lost`: what it did is unknown, as of a lost host call. Its
    // `unavailable` (a member that does not hold the control plane) did
    // nothing, and a guest error naming no call id is no answer to this
    // call: the reagent reads either as a failed request, and the runner
    // is reused.
    for (answer, clean) in [
        (json!({"v": 5, "error": "lost"}), false),
        (json!({"v": 5, "error": "unavailable"}), true),
        (
            json!({"v": 5, "error": "guest_error", "type": "connection_not_granted",
                   "message": "No."}),
            true,
        ),
    ] {
        let mut service = Service::start();
        let job = in_turn(vec![attached(&at("/v1/charge"))]);
        let refusal = answer.clone();
        service.assign_fetching(
            &job,
            Box::new(standard),
            Box::new(move |_fetch, job| {
                vec![
                    support::answered_refusal(job, &refusal, &support::Signed::default()),
                    Upstream::End(Some("refused")),
                ]
            }),
        );
        let ran = completed(&service, &job);
        assert_eq!(
            *ran.result(0),
            failed("http_error", words::HTTP_FAILED),
            "{answer}"
        );
        assert_eq!(ran.clean(), clean, "{answer}: {}", ran.complete);
        assert!(denials(&service).is_empty(), "{answer}");
    }
}

#[test]
fn an_attached_refusal_is_verified_as_it_arrives_within_its_headers_window() {
    // One signed 25 s before it arrives is CYFR's; one signed past the
    // header's 30 s window is no answer.
    let mut service = Service::start();
    let job = in_turn(vec![attached(&at("/fresh")), attached(&at("/stale"))]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        by_path(|path, fetch, job| {
            let signed = support::Signed {
                age_ms: if path == "/fresh" { 25_000 } else { 31_000 },
                ..Default::default()
            };
            vec![
                support::refusal_as(
                    job,
                    call_id(fetch),
                    "connection_not_granted",
                    "Not granted.",
                    &signed,
                ),
                Upstream::End(Some("refused")),
            ]
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        refused("connection_not_granted", "Not granted.")
    );
    assert_eq!(*ran.result(1), failed("http_error", words::HTTP_FAILED));
}

#[test]
fn an_attached_refusal_that_is_not_its_calls_reads_as_no_answer() {
    // Another key's header, another attempt's, another call id's.
    let other = Job::new(PROBE, "{}");
    let mut service = Service::start();
    let job = in_turn(vec![
        attached(&at("/key")),
        attached(&at("/attempt")),
        attached(&at("/call")),
    ]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        by_path(move |path, fetch, job| {
            let (id, signed) = match path {
                "/key" => (
                    call_id(fetch).to_owned(),
                    support::Signed {
                        call_key: Some(other.call_key),
                        ..Default::default()
                    },
                ),
                "/attempt" => (
                    call_id(fetch).to_owned(),
                    support::Signed {
                        attempt: Some(other.attempt()),
                        ..Default::default()
                    },
                ),
                _ => (
                    "ICEiIyQlJicoKSorLC0uLw".to_owned(),
                    support::Signed::default(),
                ),
            };
            vec![
                support::refusal_as(job, &id, "connection_not_granted", "No.", &signed),
                Upstream::End(Some("refused")),
            ]
        }),
    );
    let ran = completed(&service, &job);
    for (index, case) in ["another key", "another attempt", "another call id"]
        .iter()
        .enumerate()
    {
        assert_eq!(
            *ran.result(index),
            failed("http_error", words::HTTP_FAILED),
            "{case}"
        );
    }
    assert!(denials(&service).is_empty());
}

#[test]
fn an_attached_answers_error_frame_keeps_cyfrs_type_and_sentence() {
    let mut service = Service::start();
    let job = in_turn(vec![attached(&at("/events"))]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        Box::new(|fetch, job| {
            let error =
                json!({"type": "http_error", "message": "The upstream reset the connection."});
            vec![
                Upstream::Frame(sealed(fetch, job, 0, "error", error.to_string().as_bytes())),
                Upstream::End(None),
            ]
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        failed("http_error", "The upstream reset the connection.")
    );
    assert!(denials(&service).is_empty());
}

#[test]
fn a_close_names_no_request_that_was_answered_however_much_of_its_answer_was_read() {
    // The probe reads the one chunk its upstream sends and drops the body:
    // the request was answered, whether or not its answer's end came.
    let read_in_part = |op: Value, ended: bool| {
        let mut service = Service::start();
        let job = in_turn(vec![with(op, json!({"read": 3, "end": false}))]);
        service.assign_fetching(
            &job,
            pinning(),
            Box::new(move |fetch, job| {
                let mut answer = match fetch["call_id"].as_str() {
                    Some(_) => {
                        let head = json!({"status": 200, "headers": []}).to_string();
                        vec![
                            Upstream::Frame(sealed(fetch, job, 0, "head", head.as_bytes())),
                            Upstream::Frame(sealed(fetch, job, 1, "chunk", b"one")),
                        ]
                    }
                    None => vec![Upstream::Head(200, Vec::new(), b"one".to_vec())],
                };
                if ended {
                    answer.push(Upstream::End(None));
                }
                answer
            }),
        );
        let _ = completed(&service, &job);
        (service, job)
    };
    let read = json!({"ok": {"fetched": {"status": 200, "headers": [], "body": "b25l",
                                         "length": 3, "end": null}}});
    for (op, ended) in [
        (get(&at("/events")), false),
        (attached(&at("/events")), false),
        (get(&at("/events")), true),
    ] {
        let (service, job) = read_in_part(op.clone(), ended);
        let close = whole_close(&service);
        assert_eq!(
            close,
            closed(&job, &close, json!([read]), json!([])),
            "{op}, ended {ended}"
        );
    }

    // In one run with an emit, a call never asked again, whose answer never
    // came: that one is named, by the nonce its header carried.
    let mut service = Service::start();
    let job = in_turn(vec![
        json!({"emit": r#"{"type":"stream.opening"}"#}),
        with(get(&at("/events")), json!({"read": 3, "end": false})),
    ]);
    let mut pins = pinning();
    service.assign_fetching(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "push_deltas" => Reply::Dropped,
            _ => pins(call, job),
        }),
        Box::new(|_fetch, _job| vec![Upstream::Head(200, Vec::new(), b"one".to_vec())]),
    );
    let _ = completed(&service, &job);
    let emitted = service.calls_of("push_deltas");
    assert_eq!(emitted.len(), 1, "{:?}", service.ops());
    let close = whole_close(&service);
    assert_eq!(
        close,
        closed(
            &job,
            &close,
            json!([{"err": {"uncertain": "push_deltas"}}, read]),
            json!([{"key": nonce_of(&emitted[0]), "op": "push_deltas"}])
        )
    );
}

#[test]
fn a_run_whose_budget_ends_while_a_request_waits_for_its_answer_names_that_request_in_its_fail() {
    // Nothing of the request's answer comes: a pinned one is named by its
    // pin and an attached one by its call id.
    for op in [get(&at("/slow")), attached(&at("/slow"))] {
        let mut service = Service::start();
        let first = warmed(&mut service, pinning());
        let mut job = in_turn(vec![op.clone()]);
        job.timeout_ms = 2_000;
        assign_next(&mut service, &first, &job);
        let ended = loop {
            let line = service.line(SOON);
            if line["type"] != "event" {
                break line;
            }
        };
        assert_eq!(ended["type"], "complete", "{op}: {ended}");
        let sent = service.frames_of("fetch");
        assert_eq!(sent.len(), 1, "{op}");
        let name = sent[0]["call_id"].as_str().unwrap_or("pin_1");
        let fail = service.calls_of("fail");
        assert_eq!(fail.len(), 1, "{op}: {:?}", service.ops());
        let outcome = &fail[0].args["outcome"];
        assert_eq!(
            outcome["error"],
            words::timeout(Over::Own, job.timeout_ms),
            "{op}"
        );
        assert_eq!(outcome["abandoned"], true, "{op}");
        assert_eq!(
            outcome["uncertain"],
            json!([{"key": name, "op": "fetch"}]),
            "{op}"
        );
    }
}

#[test]
fn a_run_whose_budget_ends_while_a_call_never_asked_again_waits_names_that_call_in_its_fail() {
    // The read's answer never comes and the run's budget ends while it
    // waits: the call is named by the nonce it was posted under, though
    // the runner stopped waiting for it. The runner keeps the probe's
    // compile from a first run, so the budget is the probe's alone: one
    // that began with a compile could end before the read is posted.
    let mut service = Service::start();
    let first = warmed(
        &mut service,
        Box::new(|call, job| match call.op.as_str() {
            "storage" => Reply::Silent,
            _ => standard(call, job),
        }),
    );
    let mut job = in_turn(vec![json!({"read": "notes/a.txt"})]);
    job.timeout_ms = 2_000;
    assign_next(&mut service, &first, &job);
    let ended = loop {
        let line = service.line(SOON);
        if line["type"] != "event" {
            break line;
        }
    };
    assert_eq!(ended["type"], "complete", "{ended}");
    assert_eq!(
        service.ops(),
        [
            "attach",
            "fetch_artifact",
            "complete",
            "attach",
            "storage",
            "fail"
        ]
    );
    let read = service.calls_of("storage");
    assert_eq!(read.len(), 1, "{:?}", service.ops());
    let fail = service.calls_of("fail");
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    assert_eq!(
        fail[0].args,
        json!({"outcome": {"attempt": job.attempt, "execution_id": job.execution_id, "fence": 2,
                           "abandoned": true, "status": "failed",
                           "error": words::timeout(Over::Own, job.timeout_ms),
                           "uncertain": [{"key": nonce_of(&read[0]), "op": "storage"}]}})
    );
}

#[test]
fn a_run_stopped_at_its_budget_failed_unless_something_it_asked_for_is_in_doubt() {
    // Each run makes one request and then sleeps past its budget. One that
    // was answered, its body unread, or that did not go out is in no doubt;
    // one that was sent and has no answer is, though it has ended, and is
    // named.
    let head = |fetch: &Value, job: &Job| match fetch["call_id"].as_str() {
        Some(_) => {
            let head = json!({"status": 200, "headers": []}).to_string();
            vec![
                Upstream::Frame(sealed(fetch, job, 0, "head", head.as_bytes())),
                Upstream::Frame(sealed(fetch, job, 1, "chunk", b"one")),
            ]
        }
        None => vec![Upstream::Head(200, Vec::new(), b"one".to_vec())],
    };
    let unsent = |fetch: &Value, job: &Job| {
        let error = json!({"type": "request_failed", "message": "No."}).to_string();
        vec![Upstream::Frame(sealed(
            fetch,
            job,
            0,
            "error",
            error.as_bytes(),
        ))]
    };
    type Answers = Box<dyn Fn(&Value, &Job) -> Vec<Upstream> + Send>;
    let ends = |code| -> Answers { Box::new(move |_, _| vec![Upstream::End(Some(code))]) };
    let (pinned, attached) = (get(&at("/a")), attached(&at("/a")));
    let mut cases: Vec<(String, Value, Answers, bool)> = vec![
        ("answered".into(), pinned.clone(), Box::new(head), false),
        (
            "attached, answered".into(),
            attached.clone(),
            Box::new(head),
            false,
        ),
        (
            "attached, not sent".into(),
            attached.clone(),
            Box::new(unsent),
            false,
        ),
    ];
    for (code, abandoned) in [
        ("method_blocked", false),
        ("connect_timeout", false),
        ("econnrefused", false),
        ("ehostunreach", false),
        ("enetunreach", false),
        ("response_too_large", false),
        ("response_headers_too_large", false),
        ("timeout", true),
        ("http_error", true),
        ("fetch_failed", true),
        ("closed", true),
        ("lost", true),
        ("uncertain", true),
    ] {
        for op in [&pinned, &attached] {
            let of = format!("{code} {}", op["fetch"]["connection"]);
            cases.push((of, op.clone(), ends(code), abandoned));
        }
    }
    for (of, op, answers, abandoned) in cases {
        let mut service = Service::start();
        let mut job = in_turn(vec![
            with(op, json!({"read": 3, "end": false})),
            json!({"sleep": 60_000}),
        ]);
        let first = Job::new(
            PROBE,
            &call("test:probe/api@0.1.0#echo", json!({"text": ""})),
        );
        service.assign_fetching(
            &first,
            pinning(),
            Box::new(move |fetch, job| answers(fetch, &of_fetch(fetch, job))),
        );
        assert_eq!(service.frame(SOON)["clean"], true, "{of}");
        job.timeout_ms = 2_000;
        assign_next(&mut service, &first, &job);
        let mut statuses = Vec::new();
        let ended = loop {
            let line = service.line(SOON);
            if line["type"] != "event" {
                break line;
            }
            if line["name"] == "http.request" {
                statuses.push(line["metadata"]["status"].clone());
            }
        };
        let status = if of.ends_with("answered") {
            json!(200)
        } else {
            json!("error")
        };
        assert_eq!(statuses, [status], "{of}");
        assert_eq!(ended["type"], "complete", "{of}: {ended}");
        let fail = service.calls_of("fail");
        assert_eq!(fail.len(), 1, "{of}: {:?}", service.ops());
        let outcome = &fail[0].args["outcome"];
        assert_eq!(
            outcome["error"],
            words::timeout(Over::Own, job.timeout_ms),
            "{of}"
        );
        let sent = &service.frames_of("fetch")[0];
        let name = sent["call_id"].as_str().unwrap_or("pin_1");
        let named = if abandoned {
            json!([{"key": name, "op": "fetch"}])
        } else {
            json!([])
        };
        assert_eq!(outcome["uncertain"], named, "{of}");
        assert_eq!(outcome["abandoned"], abandoned, "{of}");
    }
}

#[test]
fn a_request_that_is_lost_as_its_run_is_closed_is_in_doubt_whenever_that_comes() {
    // Its end comes a little before the run's budget, with it and after it:
    // the close reads what has ended and what has not at once, so it falls
    // between no two looks.
    for after in [1_900, 1_990, 2_000, 2_010, 2_100] {
        let mut service = Service::start();
        let first = Job::new(
            PROBE,
            &call("test:probe/api@0.1.0#echo", json!({"text": ""})),
        );
        service.assign_fetching(
            &first,
            pinning(),
            Box::new(move |_fetch, _job| {
                vec![
                    Upstream::Later(Duration::from_millis(after)),
                    Upstream::End(Some("lost")),
                ]
            }),
        );
        assert_eq!(service.frame(SOON)["clean"], true, "{after}");
        let mut job = in_turn(vec![attached(&at("/a")), json!({"sleep": 60_000})]);
        job.timeout_ms = 2_000;
        assign_next(&mut service, &first, &job);
        let ended = loop {
            let line = service.line(SOON);
            if line["type"] != "event" {
                break line;
            }
        };
        assert_eq!(ended["type"], "complete", "{after}: {ended}");
        let name = service.frames_of("fetch")[0]["call_id"].clone();
        let fail = service.calls_of("fail");
        assert_eq!(fail.len(), 1, "{after}: {:?}", service.ops());
        let outcome = &fail[0].args["outcome"];
        assert_eq!(
            outcome["uncertain"],
            json!([{"key": name, "op": "fetch"}]),
            "{after}"
        );
        assert_eq!(outcome["abandoned"], true, "{after}");
    }
}

#[test]
fn a_run_goes_on_with_what_it_had_left_once_nobody_answered_and_says_so() {
    // Two seconds of its own, and three until nobody answered, twice over.
    let nobody = |kind| refused(kind, words::UNANSWERED);
    for (op, told) in [
        (
            sends_it(),
            json!({"ok": {"answered": {"none": "unavailable"}}}),
        ),
        (get(&at("/a")), nobody("http_error")),
        (attached(&at("/a")), nobody("http_error")),
        (reads(), nobody(words::STORAGE_KIND)),
    ] {
        let mut service = Service::start();
        let first = Job::new(
            PROBE,
            &call("test:probe/api@0.1.0#echo", json!({"text": ""})),
        );
        waits_at_a_card(&mut service, &first, || {
            let none = json!({"answer": {"none": "unavailable"}});
            Reply::Later(Duration::from_secs(3), none)
        });
        let mut job = in_turn(vec![op.clone(), op.clone()]);
        job.timeout_ms = 2_000;
        assign_next(&mut service, &first, &job);
        let ended = last(&service);
        assert_eq!(ended["type"], "complete", "{op}: {ended}");
        assert_eq!(service.calls_of("question_wait").len(), 2, "{op}");
        let closes = service.calls_of("complete");
        let own = closes.iter().filter(|call| call.attempt == job.attempt);
        let outcomes: Vec<&Value> = own.map(|call| &call.args["outcome"]).collect();
        assert_eq!(outcomes.len(), 1, "{op}: {:?}", service.ops());
        let results = &outcomes[0]["output"]["results"];
        assert_eq!(*results, json!([told, told]), "{op}");
        assert_eq!(outcomes[0]["uncertain"], json!([]), "{op}");
    }
}

/// Asks its person's leave for something, and reads a file.
fn sends_it() -> Value {
    json!({"ask": {"action": "send_it", "summary": "Send it", "operation": "{}"}})
}
fn reads() -> Value {
    json!({"read": "notes/a.txt"})
}

/// Has `service` run `first`, whose compile is kept, and then ask about each
/// guarded call there is, whose wait it answers with `answer`.
fn waits_at_a_card(
    service: &mut Service,
    first: &Job,
    answer: impl Fn() -> Reply + Send + 'static,
) {
    service.assign_fetching(
        first,
        Box::new(move |call, job| match call.op.as_str() {
            "question_ask" => Reply::Ok(json!({"pending": true})),
            "egress_pin" | "storage" => {
                Reply::Error("asked", json!({"ask_no": call.args["ask_no"]}))
            }
            "question_wait" => answer(),
            _ => standard(call, job),
        }),
        Box::new(|fetch, job| {
            let job = &of_fetch(fetch, job);
            let asked = json!({"v": 5, "error": "asked", "ask_no": fetch["ask_no"],
                               "call_id": fetch["call_id"]});
            let refusal = support::answered_refusal(job, &asked, &support::Signed::default());
            vec![refusal, Upstream::End(Some("refused"))]
        }),
    );
    assert_eq!(service.frame(SOON)["clean"], true);
}

/// The last line of a runner that is not one of its events.
fn last(service: &Service) -> Value {
    loop {
        let line = service.line(SOON);
        if line["type"] != "event" {
            return line;
        }
    }
}

#[test]
fn a_run_that_still_waits_for_its_person_at_its_deadline_failed_for_its_time() {
    // What waits at a card was not done, so nothing of it is in doubt: a
    // question of the run's own, and a request that is asked about first.
    for op in [sends_it(), get(&at("/a")), attached(&at("/a")), reads()] {
        let mut service = Service::start();
        let first = Job::new(
            PROBE,
            &call("test:probe/api@0.1.0#echo", json!({"text": ""})),
        );
        waits_at_a_card(&mut service, &first, || Reply::Silent);
        let mut job = in_turn(vec![op.clone()]);
        (job.timeout_ms, job.at_cards_ms) = (2_000, 1_000);
        assign_next(&mut service, &first, &job);
        let ended = last(&service);
        assert_eq!(ended["type"], "complete", "{op}: {ended}");
        assert_eq!(service.calls_of("question_wait").len(), 1, "{op}");
        let fail = service.calls_of("fail");
        assert_eq!(fail.len(), 1, "{op}: {:?}", service.ops());
        let outcome = &fail[0].args["outcome"];
        // Its own time was not used up, and it does not say so.
        let error = words::timeout(Over::Deadline, 2_000);
        assert_eq!(outcome["error"], error, "{op}");
        assert_eq!(outcome["uncertain"], json!([]), "{op}");
        assert_eq!(outcome["abandoned"], false, "{op}");
    }
}

/// The whole args of the attempt's one `complete`.
fn whole_close(service: &Service) -> Value {
    let complete = service.calls_of("complete");
    assert_eq!(complete.len(), 1, "{:?}", service.ops());
    complete[0].args.clone()
}

/// The close of `job` completed with the probe's `results`, naming
/// `uncertain`; its time is the one `close` measured, a number.
fn closed(job: &Job, close: &Value, results: Value, uncertain: Value) -> Value {
    let millis = close["outcome"]["output"]["millis"].clone();
    assert!(millis.is_u64(), "{close}");
    json!({"outcome": {"attempt": job.attempt, "execution_id": job.execution_id, "fence": 2,
                       "output": {"results": results, "millis": millis},
                       "status": "completed", "uncertain": uncertain}})
}

/// The nonce a call's signed header carried.
fn nonce_of(call: &support::Call) -> String {
    call.header
        .split(' ')
        .find_map(|token| token.strip_prefix("nonce="))
        .expect("the header's nonce")
        .to_owned()
}

#[test]
fn an_attached_frame_that_does_not_read_ends_the_answer_there_and_every_byte_after_is_granted_back()
{
    // The service ends the fetch only once every byte it sent was granted
    // back: a runner that held any back would hold the fetch open.
    let sent = std::sync::Arc::new(std::sync::Mutex::new(0u64));
    let total = sent.clone();
    let mut service = Service::start();
    let job = in_turn(vec![with(
        attached(&at("/v1/chat")),
        json!({"method": "post", "body": b64::encode(b"{}")}),
    )]);
    service.assign_fetching(
        &job,
        Box::new(standard),
        Box::new(move |fetch, job| {
            let head = json!({"status": 200, "headers": []}).to_string();
            let frames = vec![
                sealed(fetch, job, 0, "head", head.as_bytes()),
                sealed(fetch, job, 1, "chunk", b"data: a\n\n"),
                // A chunk's kind byte before what is no sealed frame: the
                // answer ends here, and nothing after it is read.
                b"cforged".to_vec(),
                sealed(fetch, job, 2, "chunk", &[b'b'; 40_000]),
                sealed(fetch, job, 3, "end", b""),
            ];
            let (answer, bytes) = credited(
                frames
                    .into_iter()
                    .map(|frame| {
                        let bytes = frame.len();
                        (Upstream::Frame(frame), bytes)
                    })
                    .collect(),
            );
            *total.lock().expect("the total") = bytes;
            answer
        }),
    );
    let ran = completed(&service, &job);
    assert_eq!(body(ran.fetched(0)), b"data: a\n\n");
    assert_eq!(
        ran.fetched(0)["end"],
        failed("http_error", words::HTTP_FAILED)
    );
    assert!(denials(&service).is_empty());
    let sent = *sent.lock().expect("the total");
    support::eventually(|| granted(&service, 0) == sent);
}

// ============================================================================
// What an answer means for its attempt, read or not
// ============================================================================

#[test]
fn a_request_dropped_before_its_answer_still_sends_its_event_and_reports_the_relays_refusal() {
    // The reagent drops its first request a second after sending it, which
    // its pin and fetch take some milliseconds of, before its answer arrives
    // two and a half seconds after the fetch, and sends a second; the
    // first's answer is recorded as it arrives.
    for (first, reported, statuses) in [
        (
            vec![Upstream::End(Some("method_blocked"))],
            vec![denial("method_blocked", words::SERVICE_METHOD)],
            vec![json!("error"), json!(200)],
        ),
        (
            vec![
                Upstream::Head(201, Vec::new(), b"ok".to_vec()),
                Upstream::End(None),
            ],
            Vec::new(),
            vec![json!(200), json!(201)],
        ),
    ] {
        let mut late = vec![Upstream::Pause(Duration::from_millis(2_500))];
        late.extend(first);
        let mut service = Service::start();
        let job = probe(
            "dropping",
            json!({"ops": [get(&at("/first"))], "after": 1_000, "then": [get(&at("/second"))]}),
            json!({}),
        );
        service.assign_fetching(&job, pinning(), answers(vec![late, ok()]));
        let ran = completed(&service, &job);
        let results = ran.output["results"].as_array().expect("the results");
        assert_eq!(results.len(), 1, "{}", ran.output);
        assert_eq!(body(ran.fetched(0)), b"ok");
        assert_eq!(denials(&service), reported);
        let mut expected = statuses;
        expected.sort_by_key(Value::to_string);
        assert_eq!(ran.http_statuses(), expected);
        assert!(ran.clean(), "{}", ran.complete);
    }
}

#[test]
fn an_attempt_waits_for_a_watchers_report_before_it_completes() {
    // The relay's refusal arrives at once and the reagent returns, and CYFR
    // answers its report two seconds later: the attempt completes only once
    // the report is answered.
    let mut service = Service::start();
    let job = in_turn(vec![get(&at("/x"))]);
    let mut pins = 0;
    service.assign_fetching(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "egress_pin" => {
                pins += 1;
                pin(&format!("pin_{pins}"), "https", HOST)
            }
            "record_denial" => Reply::Later(Duration::from_secs(2), json!(true)),
            _ => standard(call, job),
        }),
        answers(vec![vec![Upstream::End(Some("method_blocked"))]]),
    );
    let ran = completed(&service, &job);
    assert_eq!(
        *ran.result(0),
        refused("method_blocked", words::SERVICE_METHOD)
    );
    let ops = service.ops();
    let answered = ops.iter().position(|op| op == "answered:record_denial");
    let complete = ops.iter().position(|op| op == "complete");
    assert!(
        answered.is_some() && answered < complete,
        "the attempt completed before its report was answered: {ops:?}"
    );
}

// ============================================================================
// The relay's places and a host call's signing, in this process
// ============================================================================

#[tokio::test]
async fn guests_calls_take_no_more_than_their_share_and_the_runners_own_still_find_a_place() {
    use cyfr_runner::host::Post as _;
    use cyfr_runner::relay::{MAX_CALLS, MAX_GUEST_CALLS, Relay};
    let attempt = "att_shares";
    let (_ours, theirs) = tokio::io::duplex(1 << 20);
    let (reader, writer) = tokio::io::split(theirs);
    let relay = Relay::start(reader, writer);
    relay.bind(attempt).await.expect("bound");
    let tool = Callback::ToolCall;
    let fail = Callback::Fail;
    let is_guests = cyfr_runner::host::is_guests;
    assert!(is_guests(tool) && !is_guests(fail));
    let mut held = Vec::new();
    for _ in 0..MAX_GUEST_CALLS {
        held.push(relay.poster(attempt).place(tool).await.expect("a place"));
    }
    // A guest's next call waits for its share; the runner's own calls take
    // every place past it.
    let mut guest = relay.poster(attempt);
    let waiting = tokio::time::timeout(Duration::from_millis(200), guest.place(tool)).await;
    assert!(waiting.is_err(), "a guest's place past {MAX_GUEST_CALLS}");
    for _ in MAX_GUEST_CALLS..MAX_CALLS {
        let place = tokio::time::timeout(SOON, relay.poster(attempt).place(fail)).await;
        held.push(
            place
                .expect("the runner's call has a place")
                .expect("a place"),
        );
    }
    drop(held);
}

#[tokio::test]
async fn a_body_held_unread_is_granted_nothing_and_a_read_exactly_what_it_took() {
    // Credit goes back to the service only as the guest takes the body:
    // a whole window held unread is granted nothing, and a read of part of
    // it grants back that part exactly. The relay writes in order, so a
    // call's frame read after the window was taken in shows every credit
    // granted before it.
    use cyfr_runner::host::Post as _;
    use cyfr_runner::relay::{Outgoing, Relay, Taken};
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let attempt = "att_unread";
    let (ours, theirs) = tokio::io::duplex(1 << 16);
    let (reader, writer) = tokio::io::split(theirs);
    let relay = Relay::start(reader, writer);
    relay.bind(attempt).await.expect("bound");
    let (mut service_reads, mut service_writes) = tokio::io::split(ours);
    let mut wire = Vec::new();
    let mut next_frame = async move || -> Value {
        loop {
            if wire.len() >= 4 {
                let length = u32::from_be_bytes(wire[..4].try_into().expect("four")) as usize;
                if wire.len() >= 4 + length {
                    let frame = serde_json::from_slice(&wire[4..4 + length]).expect("a frame");
                    wire.drain(..4 + length);
                    return frame;
                }
            }
            let mut piece = [0u8; 4096];
            let read = service_reads.read(&mut piece).await.expect("the wire");
            assert!(read > 0, "the wire ended");
            wire.extend_from_slice(&piece[..read]);
        }
    };
    let mut seq = 0u64;
    let mut frame_of = |members: Value| -> Vec<u8> {
        let mut frame = json!({"v": relay::VERSION, "attempt": attempt, "seq": seq});
        seq += 1;
        frame
            .as_object_mut()
            .expect("an object")
            .extend(members.as_object().expect("an object").clone());
        let text = frame.to_string();
        let mut bytes = u32::try_from(text.len())
            .expect("small")
            .to_be_bytes()
            .to_vec();
        bytes.extend_from_slice(text.as_bytes());
        bytes
    };
    let op = Callback::Renew;
    // A call the service answers, or not, on a task of its own.
    let call = || {
        let mut poster = relay.poster(attempt);
        tokio::spawn(async move {
            let place = poster.place(op).await.expect("a place");
            poster
                .post(op, "v1 header".to_owned(), b"body".to_vec(), place)
                .await
        })
    };
    let mut fetch = relay
        .fetch(
            Outgoing::PinnedFetch {
                attempt: attempt.to_owned(),
                pin: "pin_1".to_owned(),
                method: "GET".to_owned(),
                path: "/events".to_owned(),
                headers: Vec::new(),
                left: 0,
                body: Vec::new(),
            },
            None,
            None,
        )
        .await
        .expect("sent");
    let sent = next_frame().await;
    assert_eq!(sent["kind"], "fetch", "{sent}");
    let re = sent["seq"].clone();
    // The whole window, and then the answer to a call made after it.
    let answered = call();
    let first = next_frame().await;
    assert_eq!(first["kind"], "host_call", "{first}");
    let window = usize::try_from(INITIAL_CREDIT).expect("a size");
    let mut answer = frame_of(json!({"kind": "fetch_chunk", "re": re, "status": 200,
                                     "headers": [], "body": ""}));
    for _ in 0..4 {
        answer.extend(frame_of(
            json!({"kind": "fetch_chunk", "re": re, "status": null,
                                      "headers": null,
                                      "body": b64::encode(&vec![b'a'; window / 4])}),
        ));
    }
    answer.extend(frame_of(json!({"kind": "host_answer", "re": first["seq"],
                                  "status": 200, "left": 0, "body": ""})));
    service_writes.write_all(&answer).await.expect("the answer");
    assert!(answered.await.expect("the call").is_some());
    // Held unread: nothing is granted before the next call.
    let _second = call();
    assert_eq!(next_frame().await["kind"], "host_call");
    // A read of 1000 bytes: exactly those are granted, before the call
    // after it.
    assert!(matches!(
        fetch.try_next(usize::MAX),
        Some(Taken::Head { status: 200, .. })
    ));
    let Some(Taken::Body(body)) = fetch.try_next(1000) else {
        panic!("the body held unread is not there to read");
    };
    assert_eq!(body.len(), 1000);
    let _third = call();
    let credit = next_frame().await;
    assert_eq!(
        (&credit["kind"], &credit["re"], &credit["bytes"]),
        (&json!("credit"), &re, &json!(1000)),
        "{credit}"
    );
    assert_eq!(next_frame().await["kind"], "host_call");
}

#[tokio::test]
async fn a_host_call_past_the_relays_places_waits_unsigned_and_one_whose_caller_left_is_never_sent()
{
    // A service that answers nothing.
    use cyfr_runner::host::Post as _;
    use cyfr_runner::relay::{MAX_CALLS, Relay};
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let attempt = "att_places";
    let (ours, theirs) = tokio::io::duplex(1 << 20);
    let (reader, writer) = tokio::io::split(theirs);
    let relay = Relay::start(reader, writer);
    relay.bind(attempt).await.expect("bound");
    let (mut service_reads, mut service_writes) = tokio::io::split(ours);
    let op = Callback::Renew;
    let mut answers = Vec::new();
    for _ in 0..MAX_CALLS {
        let mut poster = relay.poster(attempt);
        let place = poster.place(op).await.expect("a place");
        answers.push(tokio::spawn(async move {
            poster
                .post(op, "v1 header".to_owned(), b"body".to_vec(), place)
                .await
        }));
    }
    // The one past them has no place: nothing of it is signed or sent.
    let mut late = relay.poster(attempt);
    let waiting = tokio::time::timeout(Duration::from_millis(200), late.place(op)).await;
    assert!(waiting.is_err(), "a place past {MAX_CALLS}");
    let frames = |bytes: &[u8]| {
        let mut at = 0;
        let mut kinds = Vec::new();
        while at + 4 <= bytes.len() {
            let length = u32::from_be_bytes(bytes[at..at + 4].try_into().expect("four")) as usize;
            if at + 4 + length > bytes.len() {
                break;
            }
            let frame: Value =
                serde_json::from_slice(&bytes[at + 4..at + 4 + length]).expect("a frame");
            kinds.push(frame["kind"].as_str().expect("a kind").to_owned());
            at += 4 + length;
        }
        kinds
    };
    let mut wire = vec![0u8; 1 << 20];
    let mut read = 0;
    while frames(&wire[..read]).len() < MAX_CALLS {
        read += service_reads
            .read(&mut wire[read..])
            .await
            .expect("the wire");
    }
    assert_eq!(frames(&wire[..read]), vec!["host_call"; MAX_CALLS]);
    // A caller that stops waiting for its place, and an answer that frees
    // one: nothing more is sent.
    let gone = tokio::spawn(async move {
        let mut late = late;
        let _ = late.place(op).await;
        unreachable!("the waiter is stopped before a place opens");
    });
    tokio::task::yield_now().await;
    gone.abort();
    let answer = json!({"v": relay::VERSION, "attempt": attempt, "seq": 0, "kind": "host_answer",
                        "re": 0, "status": 200, "left": 0, "body": ""})
    .to_string();
    let mut bytes = u32::try_from(answer.len())
        .expect("small")
        .to_be_bytes()
        .to_vec();
    bytes.extend_from_slice(answer.as_bytes());
    service_writes.write_all(&bytes).await.expect("the answer");
    assert!(answers.remove(0).await.expect("the call").is_some());
    let more = tokio::time::timeout(
        Duration::from_millis(300),
        service_reads.read(&mut wire[read..]),
    )
    .await;
    assert!(more.is_err(), "a call was sent for a caller that left");
}

#[tokio::test]
async fn a_host_call_is_signed_only_once_it_has_its_place() {
    // The header's time is the place's, not the call's start.
    use cyfr_runner::host::{self, Place, Post, Reached};
    struct Slow {
        placed_at: u64,
        signed_at: Option<u64>,
    }
    impl Post for Slow {
        async fn place(&mut self, _op: Callback) -> Option<Place> {
            tokio::time::sleep(Duration::from_millis(300)).await; // sleep-ok: a place that comes 300 ms later, as the test scripts it
            self.placed_at = support::now_ms();
            Some(Place::default())
        }

        async fn post(
            &mut self,
            _op: Callback,
            header: String,
            _body: Vec<u8>,
            _place: Place,
        ) -> Option<Reached> {
            self.signed_at = Some(support::call_fields(&header).ts);
            None
        }
    }
    let job = Job::new(PROBE, "{}");
    let caller = support::caller(&job);
    let mut post = Slow {
        placed_at: 0,
        signed_at: None,
    };
    let started = support::now_ms();
    let op = Callback::ReleaseChild;
    let _ = host::call(
        &mut post,
        &caller,
        op,
        &cyfr_runner::wire::request_body(op.name(), &serde_json::Map::new()),
    )
    .await;
    let signed = post.signed_at.expect("posted");
    assert!(
        signed >= post.placed_at && signed >= started + 300,
        "signed {signed}, placed {}",
        post.placed_at
    );
}

// ============================================================================
// A URL, as a redirect's hop is known by it
// ============================================================================

#[test]
fn dot_segments_are_removed_as_rfc_3986_removes_them() {
    for (path, removed) in [
        ("/a/b/c/./../../g", "/a/g"),
        ("mid/content=5/../6", "mid/6"),
        ("/./a/b/", "/a/b/"),
        ("/a/b/..", "/a/"),
        ("/a/b/.", "/a/b/"),
        ("/../a", "/a"),
        ("../a/./b", "a/b"),
        ("/", "/"),
        ("", ""),
    ] {
        assert_eq!(remove_dot_segments(path), removed, "{path}");
    }
}

#[test]
fn a_redirects_path_of_400_000_segments_is_resolved_in_one_pass() {
    // Half of them dots. The bound stands far over a hosted runner's test
    // build (about 28 ms here) and far under what a quadratic removal
    // takes (1,957 ms).
    let path = "/a/..".repeat(200_000);
    let started = std::time::Instant::now();
    assert_eq!(remove_dot_segments(&path), "/");
    let took = started.elapsed();
    assert!(took < Duration::from_millis(500), "dots: {took:?}");
}

#[test]
fn a_reference_is_resolved_against_its_url_as_rfc_3986_resolves_it() {
    // RFC 3986, section 5.4: the normal and abnormal examples, against
    // its base.
    let base = Url::parse("http://a/b/c/d;p?q").expect("a URL");
    for (reference, resolved) in [
        ("g:h", "g:h"),
        ("g", "http://a/b/c/g"),
        ("./g", "http://a/b/c/g"),
        ("g/", "http://a/b/c/g/"),
        ("/g", "http://a/g"),
        ("//g", "http://g"),
        ("?y", "http://a/b/c/d;p?y"),
        ("g?y", "http://a/b/c/g?y"),
        ("#s", "http://a/b/c/d;p?q#s"),
        ("g#s", "http://a/b/c/g#s"),
        ("g?y#s", "http://a/b/c/g?y#s"),
        (";x", "http://a/b/c/;x"),
        ("g;x", "http://a/b/c/g;x"),
        ("g;x?y#s", "http://a/b/c/g;x?y#s"),
        ("", "http://a/b/c/d;p?q"),
        (".", "http://a/b/c/"),
        ("./", "http://a/b/c/"),
        ("..", "http://a/b/"),
        ("../", "http://a/b/"),
        ("../g", "http://a/b/g"),
        ("../..", "http://a/"),
        ("../../", "http://a/"),
        ("../../g", "http://a/g"),
        ("../../../g", "http://a/g"),
        ("../../../../g", "http://a/g"),
        ("/./g", "http://a/g"),
        ("/../g", "http://a/g"),
        ("g.", "http://a/b/c/g."),
        (".g", "http://a/b/c/.g"),
        ("g..", "http://a/b/c/g.."),
        ("..g", "http://a/b/c/..g"),
        ("./../g", "http://a/b/g"),
        ("./g/.", "http://a/b/c/g/"),
        ("g/./h", "http://a/b/c/g/h"),
        ("g/../h", "http://a/b/c/h"),
        ("g;x=1/./y", "http://a/b/c/g;x=1/y"),
        ("g;x=1/../y", "http://a/b/c/y"),
        ("g?y/./x", "http://a/b/c/g?y/./x"),
        ("g?y/../x", "http://a/b/c/g?y/../x"),
        ("g#s/./x", "http://a/b/c/g#s/./x"),
        ("g#s/../x", "http://a/b/c/g#s/../x"),
        ("http:g", "http:g"),
    ] {
        let reference = Url::parse(reference).expect("a reference");
        assert_eq!(
            base.merge(&reference).canonical().as_str(),
            resolved,
            "{resolved}"
        );
    }
}

#[test]
fn a_urls_spelling_its_hop_is_known_by_ignores_its_scheme_and_hosts_case_and_a_default_port() {
    for (url, canonical) in [
        (
            "HTTPS://API.Example.TEST:443/a/b?q=1#f",
            "https://api.example.test/a/b?q=1#f",
        ),
        ("http://api.example.test:80", "http://api.example.test"),
        (
            "http://api.example.test:8080/x",
            "http://api.example.test:8080/x",
        ),
        (
            "https://[2001:DB8::1]:8443/x",
            "https://[2001:db8::1]:8443/x",
        ),
    ] {
        assert_eq!(
            Url::parse(url).expect("a URL").canonical().as_str(),
            canonical,
            "{url}"
        );
    }
    // An origin is its scheme, host and effective port; an IPv6 host is
    // the address however it is spelled.
    let origin = |url: &str| {
        Url::parse(url)
            .and_then(|url| url.origin())
            .expect("an origin")
    };
    assert!(origin("https://[2001:DB8:0::1]:443/a").same(&origin("https://[2001:db8::1]/b")));
    assert!(origin("https://API.example.test/a").same(&origin("https://api.example.test:443/")));
    assert!(!origin("https://api.example.test/").same(&origin("http://api.example.test:443/")));
    assert!(!origin("https://api.example.test/").same(&origin("https://api.example.test:8443/")));
    // A URL with no scheme a request may name, no host, or credentials is
    // never a hop.
    for url in [
        "ftp://api.example.test/x",
        "https:///x",
        "https://user@api.example.test/x",
    ] {
        assert!(!Url::parse(url).expect("a URL").admissible(), "{url}");
    }
    assert!(
        Url::parse("https://api.example.test/x")
            .expect("a URL")
            .admissible()
    );
}

#[test]
fn a_nodes_timeout_is_a_duration_of_64_bits_or_its_authority_is_refused() {
    use prima::locus::authority::Authority;
    let read = |timeout: &str| {
        let limits = json!({"max_concurrent_tasks": 1, "max_memory_bytes": 1,
            "max_request_size": 1, "max_response_size": 1, "timeout": timeout,
            "rate_limit": {"requests": 1, "window": "1m"}});
        let wire = json!({"cursor": {"bound": "r:local.test"},
            "policy": {"nodes": {"r:local.test": {"limits": limits}}}});
        let wire = prima::json::read(wire.to_string().as_bytes()).expect("a document");
        let read = Authority::read(&wire).ok()?;
        Some(read.limits.timeout_ms())
    };
    for (text, ms) in [
        ("30s", Some(30_000)),
        ("500ms", Some(500)),
        ("5m", Some(300_000)),
        ("1h", Some(3_600_000)),
        ("90", Some(90_000)),
        ("+2s", Some(2_000)),
        ("0ms", Some(0)),
        ("000", Some(0)),
        ("9223372036854775807ms", Some(9_223_372_036_854_775_807)),
        // Below zero, or past what its milliseconds are counted in: no run is
        // held to one, so none is started.
        ("-2s", None),
        ("18446744073709551616ms", None),
        ("99999999999999999999999h", None),
        ("9999999999999h", None),
        ("5mm", None),
        ("", None),
        ("1.5s", None),
    ] {
        assert_eq!(read(text), ms, "{text}");
    }
}

// ============================================================================
// What is left of a request once its attempt closes
// ============================================================================

/// What a scan of the runner's writable memory finds once a request's
/// attempt has closed: how many times its own reference, the request's
/// path, its header, its URL's query, the redirect's `Location` beside the
/// run's output, and the run's output (the reagent's answer, which carries
/// the `Location` as the probe answered it) are left. The query rides the
/// URL and the `Location` alike, each counted where it stands.
fn left_after_a_redirect() -> [usize; 6] {
    let path = "PPNEEDLEPATHtok-0123456789abcdefPP";
    let query = "QQNEEDLEQUERYsk-live-0123456789abcdefQQ";
    let header = "HHNEEDLEHEADERBearer-0123456789abcdefHH";
    let mut service = Service::start();
    let job = in_turn(vec![with(
        get(&at(&format!("/v1/{path}/items?api_key={query}"))),
        json!({"method": "post", "headers": [["authorization", header]],
               "body": b64::encode(b"{}"), "keep": 0}),
    )]);
    service.assign_fetching(
        &job,
        pinning(),
        answers(vec![vec![
            Upstream::Head(
                302,
                vec![("location", format!("/next?code={query}"))],
                Vec::new(),
            ),
            Upstream::End(None),
        ]]),
    );
    let _ = completed(&service, &job);
    let in_url = format!("api_key={query}");
    let location = format!("code={query}");
    // The `Location` as the output's JSON text writes it, closing its pair.
    let in_output = format!("code={query}\"]");
    let needles: [&[u8]; 6] = [
        support::RUNNER.as_bytes(),
        path.as_bytes(),
        header.as_bytes(),
        in_url.as_bytes(),
        location.as_bytes(),
        in_output.as_bytes(),
    ];
    let found = support::scan(service.pid(), &needles);
    assert!(found[0] > 0, "the scan read the runner's memory: {found:?}");
    let mut left = [0; 6];
    left.copy_from_slice(&found);
    // The `Location` beside the output: its copies the output's text holds
    // are the output's.
    left[4] -= left[5];
    left
}

#[test]
fn a_requests_url_and_headers_and_its_redirects_location_are_left_at_most_once_after_its_attempt_closes()
 {
    // A scan shows what is found and attributes it to nothing, and freed
    // memory is often reused, so it shows no copy absent: the copies the
    // runner makes are held cleared by reading. Before an answer's headers
    // were held cleared, the `Location`'s query was found twice.
    let left = left_after_a_redirect();
    for (needle, count) in ["path", "header", "URL's query", "Location"]
        .iter()
        .zip(&left[1..5])
    {
        assert!(*count <= 1, "the {needle} is left {count} times: {left:?}");
    }
}

#[test]
fn the_runs_output_carrying_an_answers_location_is_not_left_after_its_attempt_closes() {
    // The reagent's answer may carry what it fetched with: the attempt
    // clears a guest's output once its close has ended, as it clears the
    // arguments the call was built with. Its JSON text is the runner's
    // own, so no copy of it is left.
    let left = left_after_a_redirect();
    assert_eq!(
        left[5], 0,
        "the run's output is left {} times once its attempt closed: {left:?}",
        left[5]
    );
}
