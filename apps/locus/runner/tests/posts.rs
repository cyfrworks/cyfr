// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run's posts on the real binary (C4 of `docs/plans/reagents.md`, and
//! P2 (b), P2 (c)'s import half and P11's permit half of the design): the
//! test reagent (`tests/wasm/probe`) makes its imports' calls together, and
//! the scripted service answers them as each test says.

mod support;

use std::time::Duration;

use serde_json::{Value, json};

use cyfr_runner::boundary::VAL_BYTES;
use cyfr_runner::budget;
use cyfr_runner::wire::decode_base64;
use cyfr_runner::words;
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
    // Three reads: two are admitted, answered late, and the third waits
    // behind them for its answer's room. All are dropped after 100 ms: the
    // waiter leaves the line unposted; each admitted post keeps its permit
    // until its late answer retires its relay entry, so of sixteen calls
    // made then, the last two are refused while they are out.
    let mut service = Service::start();
    let then: Vec<Value> = (0..budget::POSTS)
        .map(|at| json!({"exists": format!("then/{at}")}))
        .collect();
    let job = probe(
        "dropping",
        json!({"ops": [{"read": "slow-1.txt"}, {"read": "slow-2.txt"},
                       {"read": "waiting.txt"}],
               "after": 100, "then": then}),
    );
    service.assign(
        &job,
        Box::new(
            |call, job| match (call.op.as_str(), call.args["path"].as_str()) {
                ("storage", Some(path)) if path.starts_with("slow") => Reply::Later(
                    Duration::from_millis(2_000),
                    json!({"path": path, "content": "", "size": 0}),
                ),
                ("storage", Some(path)) => Reply::Later(
                    Duration::from_millis(300),
                    json!({"path": path, "exists": true}),
                ),
                _ => standard(call, job),
            },
        ),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(results.len(), budget::POSTS);
    let refused = results
        .iter()
        .filter(|result| refusal_kind(result) == Some("posts_in_flight"))
        .count();
    assert_eq!(refused, 2, "{output}");
    let reads: Vec<Value> = service
        .calls_of("storage")
        .iter()
        .filter(|call| call.args["action"] == "read")
        .map(|call| call.args["path"].clone())
        .collect();
    assert_eq!(
        reads,
        vec![json!("slow-1.txt"), json!("slow-2.txt")],
        "the waiter was never posted"
    );
}

/// The ops the service saw, in order: each call's op, and `answered:<op>`
/// when a late answer was written.
fn order(service: &Service, of: &str) -> Vec<String> {
    service
        .ops()
        .into_iter()
        .filter(|op| op == of || *op == format!("answered:{of}"))
        .collect()
}

#[test]
fn two_storage_reads_are_answered_at_once_and_the_third_waits_for_one_to_retire() {
    // A read's room is a large answer's ceiling: the posts' share holds
    // two, and the third waits in the line until an answer retires one.
    let mut service = Service::start();
    let job = probe(
        "together",
        json!({"ops": [{"read": "a"}, {"read": "b"}, {"read": "c"}]}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "storage" => Reply::Later(
                Duration::from_millis(300),
                json!({"path": call.args["path"], "content": "b2s=", "size": 2}),
            ),
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    for result in output["results"].as_array().expect("the results") {
        assert_eq!(result["ok"]["bytes"], json!("b2s="), "{output}");
    }
    // The third read is posted only once an answer has come.
    let order = order(&service, "storage");
    let calls: Vec<usize> = (0..order.len())
        .filter(|at| order[*at] == "storage")
        .collect();
    let first_answer = order.iter().position(|op| op == "answered:storage");
    assert_eq!(calls.len(), 3, "{order:?}");
    assert!(
        first_answer.is_some_and(|answer| calls[1] < answer && answer < calls[2]),
        "{order:?}"
    );
}

#[test]
fn a_read_behind_emits_holding_its_room_waits_for_them_to_retire_and_is_answered() {
    // An emit takes its whole room at its call, admitted at once: two
    // large ones leave no room for a read's answer beside them, so the
    // read waits in the line for them to retire, never refused while
    // they are still to.
    let event = format!(r#"{{"p":"{}"}}"#, "A".repeat(620_000));
    let text = cyfr_runner::wire::json_len(&event) as u64 + 256;
    let emit = budget::call_room(event.len() as u64, text) + budget::SMALL_ANSWER_BYTES;
    assert!(2 * emit + budget::LARGE_ANSWER_BYTES > budget::RESERVE_BYTES);
    let mut service = Service::start();
    let job = Job::new(
        PROBE,
        &call(
            "test:probe/api@0.1.0#together",
            json!({"ops": [{"emit": event}, {"emit": event}, {"read": "notes/a.txt"}]}),
        ),
    )
    .bound(json!({"max_request_size": 10_485_760}));
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "push_deltas" => {
                let deltas = call.args["deltas"].as_array().map_or(0, Vec::len);
                Reply::Ok(json!(vec![r#"{"ok":true}"#; deltas]))
            }
            "storage" => Reply::Ok(json!({"path": "notes/a.txt", "content": "b2s=", "size": 2})),
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    assert_eq!(
        output["results"],
        json!([{"ok": "nothing"}, {"ok": "nothing"}, {"ok": {"bytes": "b2s="}}]),
        "{output}"
    );
    assert_eq!(service.calls_of("storage").len(), 1);
}

#[test]
fn a_guest_at_its_memory_ceiling_is_handed_two_reads_answered_at_their_ceiling_together() {
    // The run tests/locus-runtime-image/memory.py measures, here for what
    // it answers: the probe holds all the memory the node lets it have, one
    // page more refused, and the two large reads the posts' share admits,
    // answered together at a large answer's ceiling, reach it whole.
    let ceiling: u64 = 256 * 1024 * 1024;
    let content = largest_read();
    let mut service = Service::start();
    let job = Job::new(
        PROBE,
        &call(
            "test:probe/api@0.1.0#sizes",
            json!({"ops": [{"fill": 16 * 1024 * 1024}, {"read": "held/1"}, {"read": "held/2"}]}),
        ),
    )
    .bound(json!({"max_memory_bytes": ceiling}));
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "storage" => Reply::Later(
                Duration::from_millis(300),
                json!({"content": cyfr_runner::wire::encode_base64(&vec![7; content])}),
            ),
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    assert_eq!(
        output,
        json!([{"ok": ceiling}, {"ok": content}, {"ok": content}])
    );
}

/// The largest contents a read is answered in one host answer, whose
/// sealed text is at most a large answer's ceiling: the answer's text, its
/// IV and tag before it, sealed as unpadded base64url.
fn largest_read() -> usize {
    let plain = |length: usize| {
        json!({"v": 4, "ok": {"content": ""}}).to_string().len() + length.div_ceil(3) * 4
    };
    let sealed = |length: usize| ((12 + 16 + plain(length)) * 4).div_ceil(3);
    let ceiling = budget::LARGE_ANSWER_BYTES as usize;
    let (mut low, mut high) = (0, ceiling);
    while low < high {
        let middle = (low + high).div_ceil(2);
        if sealed(middle) <= ceiling {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    low
}

#[test]
fn twelve_children_are_admitted_at_once_and_the_thirteenth_waits_for_one_to_retire() {
    // A child's room is a child's answer's ceiling: the posts' share holds
    // twelve, and the thirteenth's admission waits in the line until an
    // answer retires one. Each admission here answers no assignment, so
    // no child runs, and each call is answered failed.
    let mut service = Service::start();
    let children: Vec<Value> = (0..13)
        .map(|at| {
            json!({"child": {"reference": format!("r:local.child-{at}:0.1.0"),
                                   "function": "api#run", "args": "{}"}})
        })
        .collect();
    let job = probe("together", json!({"ops": children}));
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "admit_child" => Reply::Later(Duration::from_millis(300), json!({})),
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    assert_eq!(
        output["results"].as_array().map(Vec::len),
        Some(13),
        "{output}"
    );
    let order = order(&service, "admit_child");
    assert!(
        order[..12].iter().all(|op| op == "admit_child"),
        "{order:?}"
    );
    assert_eq!(order[12], "answered:admit_child", "{order:?}");
}

#[test]
fn two_answers_arriving_together_each_reach_their_own_call() {
    // Answers are opened one at a time, each under the run's opening, and
    // each is its own call's: two reads answered at the same moment are
    // read apart.
    let mut service = Service::start();
    let job = probe("together", json!({"ops": [{"read": "a"}, {"read": "b"}]}));
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "storage" => {
                let path = call.args["path"].as_str().expect("a path").to_owned();
                let content = cyfr_runner::wire::encode_base64(path.repeat(1024).as_bytes());
                Reply::Later(
                    Duration::from_millis(200),
                    json!({"path": path, "content": content, "size": 1024}),
                )
            }
            _ => standard(call, job),
        }),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    for (result, path) in results.iter().zip(["a", "b"]) {
        let bytes =
            cyfr_runner::wire::decode_base64(result["ok"]["bytes"].as_str().expect("its bytes"))
                .expect("base64");
        assert_eq!(bytes, path.repeat(1024).into_bytes(), "{output}");
    }
}

#[test]
fn a_dropped_calls_answer_is_never_opened() {
    // A read is dropped before its answer arrives; the answer, nested past
    // the depth a document is read to, would end the run were it opened.
    let mut service = Service::start();
    let job = probe(
        "dropping",
        json!({"ops": [{"read": "late.txt"}], "after": 100, "then": [{"exists": "x"}]}),
    );
    let deep = format!(
        r#"{{"v":4,"ok":{}}}"#,
        support::nested(cyfr_runner::wire::MAX_DEPTH)
    );
    service.assign(
        &job,
        Box::new(
            move |call, job| match (call.op.as_str(), call.args["action"].as_str()) {
                ("storage", Some("read")) => {
                    // The service answers late, after the call was dropped:
                    // its other calls wait behind this answer, as text.
                    std::thread::sleep(Duration::from_millis(500)); // sleep-ok: the read's late answer, as the test scripts it
                    Reply::Plain(deep.clone().into_bytes())
                }
                ("storage", _) => Reply::Ok(json!({"path": "x", "exists": true})),
                _ => standard(call, job),
            },
        ),
    );
    let output = completed(&service, &job);
    assert_eq!(output["results"][0]["ok"]["flag"], json!(true), "{output}");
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
                // Ten MiB, each piece sent only once the runner's credit
                // covers it, and no end.
                let credit = cyfr_runner::relay::INITIAL_CREDIT;
                let mut upstream = vec![Upstream::Head(200, vec![], vec![b'x'; 65_536])];
                for piece in 1..160u64 {
                    upstream.push(Upstream::AfterCredit(
                        ((piece + 1) * 65_536).saturating_sub(credit),
                    ));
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
        // The run's first guarded call, under the number 1.
        let call = cyfr_runner::imports::args([
            ("action", Value::String("write".to_owned())),
            ("ask_no", Value::from(1u64)),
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

#[test]
fn an_attached_body_on_each_side_of_one_calls_room_is_sent_or_refused_at_the_import() {
    // P2 (c)'s attached half: CYFR makes a request that names a connection
    // as one host call, so the largest body whose call seals within a host
    // call's bound is sent, and one byte more is refused before anything
    // is sent, whatever the node's max_request_size says.
    let url = "https://api.example.test/upload";
    let fits = largest_attached_body(url, "api_key");
    let attached = |fill: u64| {
        json!({"fetch": {"method": "post", "url": url, "headers": [], "body": "", "fill": fill,
                         "connection": "api_key", "end": true}})
    };
    let mut service = Service::start();
    let job = Job::new(
        PROBE,
        &call(
            "test:probe/api@0.1.0#in-turn",
            json!({"ops": [attached(fits), attached(fits + 1)]}),
        ),
    )
    .bound(json!({"max_request_size": 10_485_760}));
    service.assign_fetching(
        &job,
        Box::new(standard),
        Box::new(|_fetch, _job| vec![Upstream::End(None)]),
    );
    let output = completed(&service, &job);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(
        results[1]["err"]["refused"],
        json!({"kind": "request_too_large", "message": words::ATTACHED_TOO_LARGE,
               "remediation": null}),
        "{output}"
    );
    let sent = service.frames_of("fetch");
    assert_eq!(sent.len(), 1, "{output}");
    let body = decode_base64(sent[0]["body"].as_str().expect("a body")).expect("base64");
    assert_eq!(body.len() as u64, fits);
    assert!((570 * 1024..=576 * 1024).contains(&fits), "{fits}");
}

/// The largest body a request naming `connection` carries in the one host
/// call CYFR makes it with, from that call's own encoding
/// (`Prima.AttachedRequest.to_args/1`).
fn largest_attached_body(url: &str, connection: &str) -> u64 {
    let sealed = |length: usize| {
        // The run's first request, under the number 1.
        let call = cyfr_runner::imports::args([
            ("ask_no", Value::from(1u64)),
            ("call_id", Value::String("A".repeat(22))),
            ("connection", Value::String(connection.to_owned())),
            ("headers", Value::Array(Vec::new())),
            ("method", Value::String("POST".to_owned())),
            ("purpose", Value::String("fetch".to_owned())),
            ("url", Value::String(url.to_owned())),
            ("body", Value::String("A".repeat(length.div_ceil(3) * 4))),
            ("body_encoding", Value::String("base64".to_owned())),
        ]);
        cyfr_runner::host::sealed_len("attached_fetch", &call)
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
    let built = VAL_BYTES * (n + 1);
    let left = budget::RESERVE_BYTES - built;
    assert_eq!(
        (n / 1024, built / 1024 / 1024, left / 1024 / 1024),
        (249, 11, 1)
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
    let n = budget::FUEL_BYTES / VAL_BYTES;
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

/// What `job` made its runner hold at its peak beyond what `small`, the
/// same call with a small answer, made one hold: each run on a runner of
/// its own, the same reagent compiled in each.
fn held_beyond(small: &Job, job: &Job, script: fn(&support::Call, &Job) -> Reply) -> u64 {
    let peak = |job: &Job| {
        let mut service = Service::start();
        service.assign(job, Box::new(script));
        completed(&service, job);
        support::peak_kib(service.pid()) * 1024
    };
    peak(job).saturating_sub(peak(small))
}

/// About as many one-digit numbers, and one-letter names, as an answer at
/// the host's bound carries: its sealed text at
/// `crate::relay::MAX_BODY_BYTES`, its opened text 3.75 MiB.
const TINY_NUMBERS: usize = 1_900_000;
const TINY_NAMES: usize = 950_000;

fn tiny_answers(call: &support::Call, job: &Job) -> Reply {
    match (call.op.as_str(), call.args["args"]["size"].as_str()) {
        ("tool_call", Some("big")) => Reply::Ok(Value::Array(vec![json!(0); TINY_NUMBERS])),
        ("tool_call", _) => Reply::Ok(json!([0])),
        ("storage", _) if call.args["path"] == "big/" => Reply::Ok(json!({
            "path": "big/", "files": Value::Array(vec![json!("a"); TINY_NAMES])})),
        ("storage", _) => Reply::Ok(json!({"path": "small/", "files": ["a"]})),
        _ => standard(call, job),
    }
}

/// The bound a run of one large answer of tiny elements stays in: the
/// relay's decode of its frame (about 19 MiB for an answer at its bound,
/// in the runner's base), its room and one opening, and the guest's own
/// copy of the text it is handed, with slack. A tree of the same answer
/// alone would hold about thirty times its 3.75 MiB of text.
const TINY_BOUND: u64 = 64 * 1024 * 1024;

#[test]
fn a_tool_answer_of_tiny_elements_at_its_ceiling_is_held_as_its_text() {
    let call = |size: &str| {
        probe(
            "repeat",
            json!({"op": {"tool": ["catalog", "read", json!({"size": size}).to_string()]},
                   "times": 1}),
        )
    };
    let held = held_beyond(&call("small"), &call("big"), tiny_answers);
    assert!(
        held < TINY_BOUND,
        "the run held {} MiB beyond its warm-up",
        held >> 20
    );
}

#[test]
fn a_list_of_tiny_names_past_its_room_is_refused_unbuilt() {
    // A list of names is built only when the names fit its room as the
    // typed value Wasmtime is handed; this one, at the host's bound, would
    // hold some 50 MiB, and is refused.
    let list = |prefix: &str| probe("in-turn", json!({"ops": [{"list": prefix}]}));
    let mut service = Service::start();
    let job = list("big/");
    service.assign(&job, Box::new(tiny_answers));
    let output = completed(&service, &job);
    assert_eq!(
        output["results"][0]["err"]["failed"]["kind"],
        json!("storage_error"),
        "{output}"
    );
    let held = held_beyond(&list("small/"), &list("big/"), tiny_answers);
    assert!(
        held < TINY_BOUND,
        "the run held {} MiB beyond its warm-up",
        held >> 20
    );
}
