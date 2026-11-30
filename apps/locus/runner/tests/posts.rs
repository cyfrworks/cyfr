// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run's posts on the real binary (C4 of `docs/plans/reagents.md`, and
//! P2 (b), P2 (c)'s import half and P11's permit half of the design): the
//! test reagent (`tests/wasm/probe`) makes its imports' calls together, and
//! the scripted service answers them as each test says.

mod support;

use std::time::{Duration, Instant};

use serde_json::{Value, json};

use cyfr_runner::budget;
use support::{Job, PROBE, Reply, Service, Upstream, call, pin, standard};

const SOON: Duration = Duration::from_secs(60);

/// The probe's function `function` with `args`, on a node of its own.
fn probe(function: &str, args: Value) -> Job {
    Job::new(
        PROBE,
        &call(&format!("test:probe/api@0.1.0#{function}"), args),
    )
    .bound(json!({}))
}

/// A pinned GET of `url`, its body read whole and its end waited for.
fn get(url: &str) -> Value {
    json!({"fetch": {"method": "get", "url": url, "headers": [], "body": "", "fill": 0,
                     "end": true}})
}

/// The run's output once the runner reports the subtree complete.
fn completed(service: &Service, job: &Job) -> Value {
    let wait = SOON.max(Duration::from_millis(job.timeout_ms));
    let complete = loop {
        let line = service.line(wait);
        if line["type"] != "event" {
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
    close[0].args["outcome"]["output"].clone()
}

/// A refusal's kind, from an op's result in the probe's answer.
fn refusal_kind(result: &Value) -> Option<&str> {
    result["err"]["refused"]["kind"].as_str()
}

#[test]
fn two_sends_awaited_together_end_within_250_ms() {
    let mut service = Service::start();
    let job = probe(
        "together",
        json!({"ops": [get("https://a.example.test/"), get("https://b.example.test/")]}),
    );
    // Each pin is answered after 200 ms, from a thread of its own: the two
    // sends wait for theirs at once.
    service.assign_fetching(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "egress_pin" => {
                let host = cyfr_runner::imports::http::Url::parse(
                    call.args["url"].as_str().expect("a url"),
                )
                .and_then(|url| url.host)
                .expect("a host");
                let pinned = match pin(&format!("pin_{}", &host[..1]), "https", &host) {
                    Reply::Ok(pin) => pin,
                    _ => unreachable!("a pin"),
                };
                Reply::Later(Duration::from_millis(200), pinned)
            }
            _ => standard(call, job),
        }),
        Box::new(|_fetch, _job| {
            vec![
                Upstream::Head(200, vec![], b"ok".to_vec()),
                Upstream::End(None),
            ]
        }),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("two results");
    for result in results {
        assert_eq!(result["ok"]["fetched"]["status"], json!(200), "{output}");
        assert_eq!(result["ok"]["fetched"]["end"], json!("ok"), "{output}");
    }
    let millis = output["millis"].as_u64().expect("its time");
    assert!(
        (200..250).contains(&millis),
        "two 200 ms sends took {millis} ms together"
    );
}

#[test]
fn the_seventeenth_post_in_flight_is_refused_at_once_and_the_sixteen_are_answered() {
    let mut service = Service::start();
    let ops: Vec<Value> = (0..=budget::POSTS)
        .map(|at| json!({"exists": format!("notes/{at}.txt")}))
        .collect();
    let job = probe("together", json!({"ops": ops}));
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "storage" => Reply::Later(
                Duration::from_millis(300),
                json!({"path": call.args["path"], "exists": true}),
            ),
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(results.len(), budget::POSTS + 1);
    let refused: Vec<usize> = results
        .iter()
        .enumerate()
        .filter(|(_, result)| refusal_kind(result) == Some("posts_in_flight"))
        .map(|(at, _)| at)
        .collect();
    assert_eq!(refused, vec![budget::POSTS], "{output}");
    assert_eq!(service.calls_of("storage").len(), budget::POSTS);
}

#[test]
fn a_waiter_whose_room_never_comes_is_refused_at_once() {
    // The call's own arguments hold most of the budget while it lasts, and
    // nothing the run admitted is left to retire: a read, whose answer's
    // room is a host answer's twice, cannot fit and is refused unasked.
    let mut service = Service::start();
    let held = "A".repeat(200 * 1024 / 3 * 4);
    let job = probe(
        "in-turn",
        json!({"ops": [{"append": ["held.bin", held]}, {"read": "notes/a.txt"}]}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "storage" if call.args["action"] == "append" => {
                Reply::Ok(json!({"path": "held.bin", "appended": true, "size": 153_600}))
            }
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(refusal_kind(&results[1]), Some("host_budget"), "{output}");
    assert!(
        service
            .calls_of("storage")
            .iter()
            .all(|call| call.args["action"] != "read")
    );
}

#[test]
fn a_dropped_waiter_is_settled_and_a_dropped_posts_permit_stays_until_its_answer() {
    // Two reads: the first is admitted and answered late, the second waits
    // behind it for its answer's room. Both are dropped after 100 ms: the
    // waiter leaves the line unposted; the first's post keeps its permit
    // until its late answer retires its relay entry, so of sixteen calls
    // made then, the last is refused while it is out.
    let mut service = Service::start();
    let then: Vec<Value> = (0..budget::POSTS)
        .map(|at| json!({"exists": format!("then/{at}")}))
        .collect();
    let job = probe(
        "dropping",
        json!({"ops": [{"read": "slow.txt"}, {"read": "waiting.txt"}], "after": 100,
               "then": then}),
    );
    service.assign(
        &job,
        Box::new(
            |call, job| match (call.op.as_str(), call.args["path"].as_str()) {
                ("storage", Some("slow.txt")) => Reply::Later(
                    Duration::from_millis(2_000),
                    json!({"path": "slow.txt", "content": "", "size": 0}),
                ),
                ("storage", Some(path)) => Reply::Later(
                    Duration::from_millis(300),
                    json!({"path": path, "exists": true}),
                ),
                _ => standard(call, job),
            },
        ),
    );
    let started = Instant::now();
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(results.len(), budget::POSTS);
    let refused = results
        .iter()
        .filter(|result| refusal_kind(result) == Some("posts_in_flight"))
        .count();
    assert_eq!(refused, 1, "{output}");
    let reads: Vec<Value> = service
        .calls_of("storage")
        .iter()
        .filter(|call| call.args["action"] == "read")
        .map(|call| call.args["path"].clone())
        .collect();
    assert_eq!(
        reads,
        vec![json!("slow.txt")],
        "the waiter was never posted"
    );
    assert!(started.elapsed() < SOON);
}

#[test]
fn a_dropped_body_drains_holding_its_fetch_permit_until_its_end() {
    // P11's permit half: a body dropped after 1 MiB of 10 drains in the
    // relay and keeps its place among the run's four fetches, so of four
    // fetches sent then the last is refused.
    let mut service = Service::start();
    let mut first = get("https://big.example.test/");
    first["fetch"]["read"] = json!(1_048_576);
    first["fetch"]["end"] = json!(false);
    first["fetch"]["keep"] = json!(0);
    let then: Vec<Value> = (0..budget::FETCHES)
        .map(|at| get(&format!("https://n{at}.example.test/")))
        .collect();
    let job = probe(
        "dropping",
        json!({"ops": [first], "after": 1_000, "then": then}),
    );
    let mut pins = 0;
    service.assign_fetching(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "egress_pin" => {
                pins += 1;
                let url = call.args["url"].as_str().expect("a url");
                let host = cyfr_runner::imports::http::Url::parse(url)
                    .and_then(|url| url.host)
                    .expect("a host");
                pin(&format!("pin_{pins}"), "https", &host)
            }
            _ => standard(call, job),
        }),
        Box::new(|fetch, _job| {
            if fetch["pin"] == "pin_1" {
                // Ten MiB, sent only as credit allows, and no end.
                let mut upstream = vec![Upstream::Head(200, vec![], vec![b'x'; 65_536])];
                for _ in 1..160 {
                    upstream.push(Upstream::Chunk(vec![b'x'; 65_536]));
                }
                upstream
            } else {
                vec![
                    Upstream::Head(200, vec![], b"ok".to_vec()),
                    Upstream::End(None),
                ]
            }
        }),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(
        results[0]["ok"]["fetched"]["length"],
        json!(1_048_576),
        "{output}"
    );
    let refused = results[1..]
        .iter()
        .filter(|result| refusal_kind(result) == Some("posts_in_flight"))
        .count();
    assert_eq!(refused, 1, "{output}");
}

#[test]
fn headers_at_the_relays_bounds_pass_and_one_more_is_refused_before_the_pin() {
    // P2 (b): 128 headers of the longest name and value, and the longest
    // URL, reach CYFR's pin; one more header, a name or a value one byte
    // longer, or a URL one byte longer, is refused before anything is
    // posted.
    let name = |at: usize| format!("x-{at:0>254}");
    let value = "v".repeat(cyfr_runner::relay::MAX_HEADER_VALUE_BYTES);
    let path = "p".repeat(cyfr_runner::relay::MAX_URL_BYTES - "https://h.example.test/".len());
    let headers =
        |count: usize| -> Vec<Value> { (0..count).map(|at| json!([name(at), value])).collect() };
    let fetch = |url: String, headers: Vec<Value>| {
        json!({"fetch": {"method": "get", "url": url, "headers": headers, "body": "",
                         "fill": 0, "end": false, "read": 0}})
    };
    let url = format!("https://h.example.test/{path}");
    let mut long_name = headers(1);
    long_name[0][0] = json!(format!("x{}", name(0)));
    let mut long_value = headers(1);
    long_value[0][1] = json!(format!("{value}v"));
    let ops = vec![
        fetch(url.clone(), headers(cyfr_runner::relay::MAX_HEADERS)),
        fetch(url.clone(), headers(cyfr_runner::relay::MAX_HEADERS + 1)),
        fetch(url.clone(), long_name),
        fetch(url.clone(), long_value),
        fetch(format!("{url}p"), Vec::new()),
    ];
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": ops}));
    service.assign_fetching(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "egress_pin" => pin("pin_1", "https", "h.example.test"),
            _ => standard(call, job),
        }),
        Box::new(|_fetch, _job| vec![Upstream::Head(200, vec![], Vec::new()), Upstream::End(None)]),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(
        results[0]["ok"]["fetched"]["status"],
        json!(200),
        "{output}"
    );
    for result in &results[1..] {
        assert_eq!(refusal_kind(result), Some("request_too_large"), "{output}");
    }
    assert_eq!(service.calls_of("egress_pin").len(), 1);
}

#[test]
fn a_write_on_each_side_of_one_calls_room_is_sent_or_refused_at_the_import() {
    // P2 (c)'s import half: the largest contents whose storage call seals
    // within a host call's bound is sent, one byte more is refused before
    // anything is posted, whatever the node's max_request_size says.
    let path = "notes/a.bin";
    let fits = largest_write(path);
    let mut service = Service::start();
    let job = Job::new(
        PROBE,
        &call(
            "test:probe/api@0.1.0#in-turn",
            json!({"ops": [{"write-filled": [path, fits]}, {"write-filled": [path, fits + 1]}]}),
        ),
    )
    .bound(json!({"max_request_size": 10_485_760}));
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "storage" => Reply::Ok(json!({"path": path, "written": true, "size": fits})),
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(results[0]["ok"]["size"], json!(fits), "{output}");
    assert_eq!(
        refusal_kind(&results[1]),
        Some("request_too_large"),
        "{output}"
    );
    assert_eq!(service.calls_of("storage").len(), 1);
    assert!((570 * 1024..=576 * 1024).contains(&fits), "{fits}");
}

/// The largest contents a write to `path` carries in one host call, from
/// the call's own encoding.
fn largest_write(path: &str) -> u64 {
    let sealed = |length: usize| {
        let call = cyfr_runner::imports::args([
            ("action", Value::String("write".to_owned())),
            ("path", Value::String(path.to_owned())),
            ("content", Value::String("A".repeat(length.div_ceil(3) * 4))),
        ]);
        cyfr_runner::host::sealed_len("storage", &call)
    };
    let (mut low, mut high) = (0, cyfr_runner::host::MAX_BODY_BYTES);
    while low < high {
        let middle = (low + high).div_ceil(2);
        if sealed(middle) <= cyfr_runner::host::MAX_BODY_BYTES {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    low as u64
}

/// The run's sentence, when it failed: its `fail`'s error.
fn failure(service: &Service, job: &Job) -> String {
    let wait = SOON.max(Duration::from_millis(job.timeout_ms));
    loop {
        let line = service.line(wait);
        if line["type"] != "event" {
            assert_eq!(line["type"], "complete", "{line}");
            break;
        }
    }
    let fail = service.calls_of("fail");
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    fail[0].args["outcome"]["error"]
        .as_str()
        .expect("a sentence")
        .to_owned()
}

#[test]
fn a_list_u8_argument_passes_at_the_budgets_threshold_and_one_byte_more_is_refused() {
    // C4 inward: the call's text, its values built and Wasmtime's copy of
    // them, and the decode of its base64, within the run's host budget.
    let function = "test:probe/api@0.1.0#take-bytes";
    let overhead = call(function, json!({"data": ""})).len() as u64;
    let n = cyfr_runner::boundary::list_u8_threshold(budget::HOST_BUDGET_BYTES, overhead);
    let data = |n: u64| cyfr_runner::wire::encode_base64(&vec![7u8; n as usize]);
    // Built, the arguments hold 48 bytes for the list and for each byte,
    // and the call holds them while it lasts: what its posts may reserve
    // beside them is what is left.
    let built = budget::VAL_BYTES * (n + 1);
    let left = budget::RESERVE_BYTES - built;
    assert_eq!(
        (n / 1024, built / 1024 / 1024, left / 1024 / 1024),
        (249, 11, 5)
    );
    for (length, passes) in [(n, true), (n + 1, false)] {
        let mut service = Service::start();
        let job = probe("take-bytes", json!({"data": data(length)}));
        service.assign(&job, Box::new(standard));
        if passes {
            assert_eq!(completed(&service, &job), json!(n));
        } else {
            let sentence = failure(&service, &job);
            assert!(sentence.starts_with("args/data: "), "{sentence}");
        }
    }
}

#[test]
fn a_list_u8_result_passes_at_the_fuels_threshold_and_one_byte_more_is_refused() {
    // C4 outward: the result's lift is held to the store's hostcall fuel,
    // a value's 48 bytes for each element.
    let n = budget::FUEL_BYTES / budget::VAL_BYTES;
    assert_eq!(n / 1000, 132);
    for (length, passes) in [(n, true), (n + 1, false)] {
        let mut service = Service::start();
        let job = probe("give-bytes", json!({"length": length}));
        service.assign(&job, Box::new(standard));
        if passes {
            let output = completed(&service, &job);
            let bytes = cyfr_runner::wire::decode_base64(output.as_str().expect("base64"))
                .expect("its bytes");
            assert_eq!(bytes.len() as u64, n);
        } else {
            let sentence = failure(&service, &job);
            assert!(
                sentence.contains("past the 6338816 bytes one crossing may take"),
                "{sentence}"
            );
        }
    }
}
