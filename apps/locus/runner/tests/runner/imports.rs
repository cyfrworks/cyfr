// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The imports `cyfr:host/storage`, `secrets`, `events`, `ask` and `clock`
//! on the real binary: the test reagent (`tests/wasm/probe`) makes their
//! calls, together or in turn, and the scripted service answers each host
//! call as a test says. Each test reads what the guest was answered (the
//! probe's result) beside the host calls the runner made.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use prima::b64;
use prima::locus::host_api::Callback;
use serde_json::{Value, json};

use crate::support::{self, Job, PROBE, Reply, Service, call, standard};
use cyfr_runner::recipient::Recipient;
use cyfr_runner::time::Over;
use cyfr_runner::words;

const SOON: Duration = Duration::from_secs(60);

/// The probe's function `function` with `args`, on a node of its own.
fn probe(function: &str, args: Value) -> Job {
    bound(function, args, json!({}))
}

/// The probe's function `function` with `args`, on a node of its own whose
/// limits are the zero limits with `limits` in their place.
fn bound(function: &str, args: Value, limits: Value) -> Job {
    Job::new(
        PROBE,
        &call(&format!("test:probe/api@0.1.0#{function}"), args),
    )
    .bound(limits)
}

/// The control lines the runner writes up to its subtree's end: the
/// events, and the line that ended them.
fn lines(service: &Service, job: &Job) -> (Vec<Value>, Value) {
    let wait = SOON.max(Duration::from_millis(job.timeout_ms));
    let mut events = Vec::new();
    loop {
        let line = service.line(wait);
        if line["type"] != "event" {
            return (events, line);
        }
        events.push(line);
    }
}

/// The run's output once the runner reports the subtree complete, and the
/// events it wrote before.
fn closed(service: &Service, job: &Job) -> (Value, Vec<Value>) {
    let (events, complete) = lines(service, job);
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
    (close[0].args["outcome"]["output"].clone(), events)
}

/// The run's output: what it was answered, op by op.
fn results(service: &Service, job: &Job) -> Vec<Value> {
    let (output, _events) = closed(service, job);
    output["results"]
        .as_array()
        .unwrap_or_else(|| panic!("the probe's results: {output}"))
        .clone()
}

/// The run's sentence, when it failed, and the events it wrote before.
fn failure(service: &Service, job: &Job) -> (String, Vec<Value>) {
    let (events, complete) = lines(service, job);
    assert_eq!(complete["type"], "complete", "{complete}");
    let fail = service.calls_of("fail");
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    let sentence = fail[0].args["outcome"]["error"]
        .as_str()
        .expect("a sentence")
        .to_owned();
    (sentence, events)
}

/// An op's result: CYFR's refusal of `kind`, before anything was done.
fn refused(kind: &str, message: &str) -> Value {
    json!({"err": {"refused": {"kind": kind, "message": message, "remediation": null}}})
}

/// An op's result: CYFR's failure of `kind`, once the call was made.
fn failed(kind: &str, message: &str) -> Value {
    json!({"err": {"failed": {"kind": kind, "message": message, "remediation": null}}})
}

/// An op's result: a call of `op` whose answer was lost.
fn uncertain(op: &str) -> Value {
    json!({"err": {"uncertain": op}})
}

/// The args of each call of `op` the service was sent, in order.
fn args_of(service: &Service, op: &str) -> Vec<Value> {
    service
        .calls_of(op)
        .into_iter()
        .map(|call| call.args)
        .collect()
}

/// The ops of the calls the service was sent, in order, of those `kept`.
fn ops_among(service: &Service, kept: &[&str]) -> Vec<String> {
    service
        .ops()
        .into_iter()
        .filter(|op| kept.contains(&op.as_str()))
        .collect()
}

/// A script that answers each call of `op` with the next of `replies`, and
/// any other call as CYFR answers a job that runs and closes.
fn in_order(op: &'static str, replies: Vec<Reply>) -> support::Script {
    let mut replies = replies.into_iter();
    Box::new(move |call, job| {
        if call.op == op {
            replies.next().unwrap_or(Reply::Silent)
        } else {
            standard(call, job)
        }
    })
}

// ============================================================================
// cyfr:host/storage
// ============================================================================

/// The `storage.call` events among `events`: each one's action and status.
fn storage_events(events: &[Value], job: &Job) -> Vec<(String, String)> {
    events
        .iter()
        .filter(|event| event["name"] == "storage.call")
        .map(|event| {
            assert_eq!(event["metadata"]["entry_ref"], json!(job.reference));
            assert!(event["measurements"]["duration_ms"].is_u64(), "{event}");
            (
                event["metadata"]["action"]
                    .as_str()
                    .expect("an action")
                    .to_owned(),
                event["metadata"]["status"]
                    .as_str()
                    .expect("a status")
                    .to_owned(),
            )
        })
        .collect()
}

fn pairs(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    pairs
        .iter()
        .map(|(a, b)| ((*a).to_owned(), (*b).to_owned()))
        .collect()
}

#[test]
fn nothing_a_reagent_wrote_to_a_file_is_left_in_the_runners_memory() {
    // The contents cross from the guest as bytes, and go to CYFR as base64:
    // the runner's own copy of the bytes is cleared once that is made of them.
    // They are long enough for what an allocator writes into freed memory to
    // leave most of them standing, and each piece of them is looked for.
    const KEY: &str = "sk-live-0123456789abcdef";
    let contents: String = (0..400).map(|n| format!("{n:05} {KEY}\n")).collect();
    let mut service = Service::start();
    let write = json!({"write": ["notes/a.txt", b64::encode(contents.as_bytes())]});
    let job = probe("in-turn", json!({"ops": [write]}));
    let size = contents.len();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "storage" => Reply::Ok(json!({"path": "notes/a.txt", "written": true, "size": size})),
            _ => standard(call, job),
        }),
    );
    let (output, _events) = closed(&service, &job);
    assert_eq!(output["results"], json!([{"ok": {"size": size}}]));
    let found = support::scan(service.pid(), &[support::RUNNER.as_bytes(), KEY.as_bytes()]);
    assert!(found[0] > 0, "the scan read the runner's memory: {found:?}");
    assert_eq!(found[1], 0, "pieces of the file that are left");
}

#[test]
fn storage_runs_each_operation_and_answers_the_members_cyfr_answers() {
    // A read's base64 content crosses as its bytes, a write's or an
    // append's size as its size, a list's files as its paths, a delete's
    // deleted and an exists' exists as a flag. The guest's contents go to
    // CYFR as base64, and each call is a storage.call event.
    let mut service = Service::start();
    let ops = json!([
        {"read": "notes/a.txt"},
        {"write": ["notes/a.txt", "aGVsbG8="]},
        {"append": ["notes/a.txt", "IHdvcmxk"]},
        {"replace": ["notes/a.txt", WAS, "aGVsbG8="]},
        {"replace": ["notes/a.txt", WAS, "aGVsbG8="]},
        {"list": "notes/"},
        {"delete": "notes/a.txt"},
        {"exists": "notes/b.txt"},
    ]);
    let job = probe("in-turn", json!({"ops": ops}));
    service.assign(
        &job,
        Box::new(|call, job| match call.args["action"].as_str() {
            Some("read") => Reply::Ok(json!({"path": "notes/a.txt", "content": "aGk=", "size": 2})),
            Some("write") => Reply::Ok(json!({"path": "notes/a.txt", "written": true, "size": 5})),
            Some("append") => {
                Reply::Ok(json!({"path": "notes/a.txt", "appended": true, "size": 11}))
            }
            Some("replace") if call.args["ask_no"] == 4 => {
                Reply::Ok(json!({"path": "notes/a.txt", "written": true, "size": 5}))
            }
            Some("replace") => Reply::Ok(json!({"path": "notes/a.txt", "written": false})),
            Some("list") => Reply::Ok(json!({"files": ["notes/a.txt", "notes/old/"]})),
            Some("delete") => Reply::Ok(json!({"path": "notes/a.txt", "deleted": true})),
            Some("exists") => Reply::Ok(json!({"path": "notes/b.txt", "exists": false})),
            _ => standard(call, job),
        }),
    );
    let (output, events) = closed(&service, &job);
    assert_eq!(
        output["results"],
        json!([
            {"ok": {"bytes": "aGk="}},
            {"ok": {"size": 5}},
            {"ok": {"size": 11}},
            {"ok": {"size": 5}},
            {"ok": "nothing"},
            {"ok": {"paths": ["notes/a.txt", "notes/old/"]}},
            {"ok": {"flag": true}},
            {"ok": {"flag": false}},
        ]),
        "{output}"
    );
    assert_eq!(
        args_of(&service, "storage"),
        [
            json!({"action": "read", "ask_no": 1, "path": "notes/a.txt"}),
            json!({"action": "write", "ask_no": 2, "path": "notes/a.txt",
                   "content": "aGVsbG8="}),
            json!({"action": "append", "ask_no": 3, "path": "notes/a.txt",
                   "content": "IHdvcmxk"}),
            json!({"action": "replace", "ask_no": 4, "path": "notes/a.txt",
                   "content": "aGVsbG8=", "was": WAS}),
            json!({"action": "replace", "ask_no": 5, "path": "notes/a.txt",
                   "content": "aGVsbG8=", "was": WAS}),
            json!({"action": "list", "ask_no": 6, "path": "notes/"}),
            json!({"action": "delete", "ask_no": 7, "path": "notes/a.txt"}),
            json!({"action": "exists", "ask_no": 8, "path": "notes/b.txt"}),
        ]
    );
    assert_eq!(
        storage_events(&events, &job),
        pairs(&[
            ("read", "ok"),
            ("write", "ok"),
            ("append", "ok"),
            ("replace", "ok"),
            ("replace", "ok"),
            ("list", "ok"),
            ("delete", "ok"),
            ("exists", "ok"),
        ])
    );
}

/// The digest of what a file held, as a guest spells it.
const WAS: &str = "sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

#[test]
fn a_replace_that_names_no_digest_is_refused_before_anything_is_posted() {
    let mut service = Service::start();
    let bare = WAS.strip_prefix("sha256:").expect("a digest");
    let shouted = format!("sha256:{}", bare.to_uppercase());
    let wrong = ["", bare, &WAS[..70], &shouted];
    let ops: Vec<Value> = wrong
        .iter()
        .map(|was| json!({"replace": ["a.txt", was, "aGk="]}))
        .collect();
    let job = probe("in-turn", json!({"ops": ops}));
    service.assign(&job, Box::new(standard));
    let (output, events) = closed(&service, &job);
    let no = refused(words::INVALID_KIND, words::STORAGE_WAS);
    assert_eq!(output["results"], json!(vec![no; 4]), "{output}");
    assert!(service.calls_of("storage").is_empty());
    assert_eq!(
        storage_events(&events, &job),
        pairs(&[("replace", "error"); 4])
    );
}

#[test]
fn storage_answers_an_answer_without_the_member_its_operation_reads_as_a_storage_error() {
    // A read with no content or content that is not base64, a write with
    // no size, a list whose files are not all paths, a delete or an exists
    // with no flag, and an answer that is no object: none is an answer the
    // guest is handed, and each is asked once.
    let mut service = Service::start();
    let ops = json!([
        {"read": "a.txt"},
        {"read": "a.txt"},
        {"write": ["a.txt", "aGk="]},
        {"list": ""},
        {"delete": "a.txt"},
        {"exists": "a.txt"},
        {"append": ["a.txt", "aGk="]},
    ]);
    let job = probe("in-turn", json!({"ops": ops}));
    service.assign(
        &job,
        in_order(
            "storage",
            vec![
                Reply::Ok(json!({"path": "a.txt", "size": 2})),
                Reply::Ok(json!({"path": "a.txt", "content": "not base64!", "size": 2})),
                Reply::Ok(json!({"path": "a.txt", "written": true})),
                Reply::Ok(json!({"files": ["a.txt", 7]})),
                Reply::Ok(json!({"path": "a.txt", "deleted": "yes"})),
                Reply::Ok(json!({"path": "a.txt"})),
                Reply::Ok(json!("appended")),
            ],
        ),
    );
    let (output, _events) = closed(&service, &job);
    let not_current = failed(words::STORAGE_KIND, words::STORAGE_NOT_CURRENT);
    assert_eq!(output["results"], json!(vec![not_current; 7]), "{output}");
    assert_eq!(service.calls_of("storage").len(), 7);
}

#[test]
fn a_storage_call_whose_guest_is_answered_an_error_is_an_error_event() {
    // A storage.call event's status is what the guest was answered: a read
    // CYFR answered with no content is a storage_error to the guest, and
    // an error event.
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [{"read": "a.txt"}]}));
    service.assign(
        &job,
        in_order(
            "storage",
            vec![Reply::Ok(json!({"path": "a.txt", "size": 2}))],
        ),
    );
    let (output, events) = closed(&service, &job);
    assert_eq!(
        output["results"],
        json!([failed(words::STORAGE_KIND, words::STORAGE_NOT_CURRENT)]),
        "{output}"
    );
    assert_eq!(storage_events(&events, &job), pairs(&[("read", "error")]));
}

#[test]
fn a_storage_call_that_came_to_nothing_is_the_error_the_shape_of_its_answer_says() {
    // Each class CYFR refuses a storage call with, as guest_error.json has
    // it answered, and the two words of an attempt that is over: the guest
    // meets the case the vector names, and storage is never asked again.
    let vectors = support::fixture("guest_error.json");
    let cases = vectors["cases"].as_array().expect("the cases");
    let mut replies = Vec::new();
    let mut expected = Vec::new();
    for case in cases {
        let answer = &case["answer"];
        let message = answer["message"].as_str().unwrap_or_default();
        let (reply, told) = match answer["error"].as_str() {
            None => (Reply::Dropped, uncertain("storage")),
            Some("failed") => (
                Reply::Error("failed", json!({"message": message})),
                failed(words::STORAGE_KIND, message),
            ),
            Some("guest_error") => (
                Reply::Error(
                    "guest_error",
                    json!({"type": answer["type"], "message": message}),
                ),
                refused(answer["type"].as_str().expect("a type"), message),
            ),
            Some("unavailable") => (
                Reply::Error("unavailable", json!({})),
                refused(words::STORAGE_KIND, words::STORAGE_UNAVAILABLE),
            ),
            other => panic!("no reply for {other:?}"),
        };
        assert!(
            told["err"][case["error"].as_str().expect("an error")] != Value::Null,
            "{case}"
        );
        replies.push(reply);
        expected.push(told);
    }
    for over in ["lost", "ended"] {
        replies.push(Reply::Error(over, json!({})));
        expected.push(refused(words::STORAGE_KIND, words::STORAGE_NOT_CURRENT));
    }
    // CYFR's guest error crosses with its remediation, as JSON text.
    replies.push(Reply::Error(
        "guest_error",
        json!({"type": "storage_path_denied", "message": "No.",
               "remediation": {"grant": "notes/"}}),
    ));
    expected.push(
        json!({"err": {"refused": {"kind": "storage_path_denied", "message": "No.",
                                   "remediation": r#"{"grant":"notes/"}"#}}}),
    );
    let calls = replies.len();
    let mut service = Service::start();
    let write = json!({"write": ["notes/a.txt", "aGk="]});
    let job = probe("in-turn", json!({"ops": vec![write; calls]}));
    service.assign(&job, in_order("storage", replies));
    let (output, events) = closed(&service, &job);
    assert_eq!(output["results"], json!(expected), "{output}");
    assert_eq!(
        service.calls_of("storage").len(),
        calls,
        "{:?}",
        service.ops()
    );
    assert_eq!(
        storage_events(&events, &job),
        pairs(&vec![("write", "error"); calls])
    );
}

#[test]
fn a_storage_call_that_ends_while_the_person_is_waited_for_is_refused_and_not_made_again() {
    // Asked about, and not made again: nothing of it was done, whether nobody
    // answered, the attempt is over, or the wait's own answer is no decision
    // or never came.
    let ends: [Vec<Reply>; 4] = [
        vec![Reply::Ok(json!({"answer": {"none": "unavailable"}}))],
        vec![Reply::Error("ended", json!({}))],
        vec![Reply::Ok(json!({"answer": "maybe"}))],
        vec![Reply::Dropped, Reply::Dropped],
    ];
    let mut service = Service::start();
    let append = json!({"append": ["notes/a.txt", "aGk="]});
    let job = probe("in-turn", json!({"ops": vec![append; ends.len()]}));
    let mut waits = ends
        .into_iter()
        .flat_map(|end| std::iter::once(Reply::Ok(json!({"pending": true}))).chain(end))
        .collect::<Vec<_>>()
        .into_iter();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "storage" => Reply::Error("asked", json!({"ask_no": call.args["ask_no"]})),
            "question_wait" => waits.next().unwrap_or(Reply::Silent),
            _ => standard(call, job),
        }),
    );
    let unavailable = refused(words::STORAGE_KIND, words::STORAGE_UNAVAILABLE);
    assert_eq!(
        results(&service, &job),
        [
            refused(words::STORAGE_KIND, words::UNANSWERED),
            refused(words::STORAGE_KIND, words::STORAGE_NOT_CURRENT),
            unavailable.clone(),
            unavailable,
        ]
    );
    assert_eq!(service.calls_of("storage").len(), 4, "{:?}", service.ops());
}

#[test]
fn storage_sends_contents_at_max_request_size_and_refuses_one_byte_more_unasked() {
    // Whatever the host call's bound (tests/posts.rs), contents past the
    // node's max_request_size are refused in the call's first poll; the
    // refused call is a storage.call event all the same.
    let mut service = Service::start();
    let seventeen = prima::b64::encode(&[7u8; 17]);
    let ops = json!([
        {"write-filled": ["a.bin", 16]},
        {"write-filled": ["a.bin", 17]},
        {"append": ["a.bin", seventeen]},
    ]);
    let job = bound(
        "in-turn",
        json!({"ops": ops}),
        json!({"max_request_size": 16}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "storage" => Reply::Ok(json!({"path": "a.bin", "written": true, "size": 16})),
            _ => standard(call, job),
        }),
    );
    let (output, events) = closed(&service, &job);
    let too_large = refused(words::TOO_LARGE_KIND, &words::storage_too_large(16));
    assert_eq!(
        output["results"],
        json!([{"ok": {"size": 16}}, too_large, too_large]),
        "{output}"
    );
    assert_eq!(service.calls_of("storage").len(), 1);
    assert_eq!(
        storage_events(&events, &job),
        pairs(&[("write", "ok"), ("write", "error"), ("append", "error")])
    );
}

#[test]
fn a_storage_answer_nested_past_the_depth_bound_ends_the_run() {
    let deep = format!(
        r#"{{"v":5,"ok":{}}}"#,
        support::nested(prima::json::MAX_DEPTH)
    );
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [{"list": "notes/"}]}));
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "storage" => Reply::Plain(deep.clone().into_bytes()),
            _ => standard(call, job),
        }),
    );
    let (sentence, events) = failure(&service, &job);
    assert_eq!(sentence, words::answer_too_deep(Callback::Storage));
    assert_eq!(service.calls_of("storage").len(), 1, "never asked again");
    // Its call's event is sent all the same, an error.
    assert_eq!(storage_events(&events, &job), pairs(&[("list", "error")]));
}

// ============================================================================
// cyfr:host/secrets
// ============================================================================

#[test]
fn secrets_get_asks_cyfr_for_each_get_under_a_number_of_its_own_and_answers_what_cyfr_answers() {
    // Every get is a secret_get of its own, the same field twice included:
    // the runner holds no field and decides no refusal, so a field no
    // declared need holds and one CYFR only attaches are CYFR's guest
    // errors, recorded by CYFR, and the runner reports nothing.
    let mut service = Service::start();
    let ops = json!([
        {"secret": "KEY"},
        {"secret": "KEY"},
        {"secret": "OTHER"},
        {"secret": "BEARER"},
        {"exists": "after"},
    ]);
    let job = probe("in-turn", json!({"ops": ops}));
    let mut gets = vec![
        Reply::Ok(json!("the-value")),
        Reply::Ok(json!("the-value")),
        Reply::Error(
            "guest_error",
            json!({"type": "secret_denied", "message": "OTHER"}),
        ),
        Reply::Error(
            "guest_error",
            json!({"type": "disclosure_refused", "message": "BEARER"}),
        ),
    ]
    .into_iter();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            // No root's attach answers a field: one it did would be read
            // by no get.
            "attach" => Reply::Ok(json!({"KEY": "attach's"})),
            "secret_get" => gets.next().unwrap_or(Reply::Silent),
            "storage" => Reply::Ok(json!({"path": "after", "exists": true})),
            _ => standard(call, job),
        }),
    );
    assert_eq!(
        results(&service, &job),
        [
            json!({"ok": {"text": "the-value"}}),
            json!({"ok": {"text": "the-value"}}),
            refused("secret_denied", "OTHER"),
            refused("disclosure_refused", "BEARER"),
            json!({"ok": {"flag": true}}),
        ]
    );
    assert_eq!(
        args_of(&service, "secret_get"),
        [
            json!({"ask_no": 1, "field": "KEY"}),
            json!({"ask_no": 2, "field": "KEY"}),
            json!({"ask_no": 3, "field": "OTHER"}),
            json!({"ask_no": 4, "field": "BEARER"}),
        ]
    );
    // An attempt has one key, which each of its gets names.
    let keys: BTreeSet<_> = service
        .calls_of("secret_get")
        .into_iter()
        .map(|call| call.recipient.expect("whom it is sealed to"))
        .collect();
    assert_eq!(keys.len(), 1);
    assert!(args_of(&service, "record_denial").is_empty());
}

#[test]
fn a_credential_not_sealed_to_the_runners_key_as_this_calls_answer_is_no_answer() {
    // CYFR has both keys an answer is sealed under, and could write any. A
    // value as it is, one sealed to another's key or for another call, and
    // one with a member more are each no answer: the get is uncertain.
    let mut service = Service::start();
    let ops = vec![json!({"secret": "KEY"}); 5];
    let job = probe("in-turn", json!({"ops": ops}));
    let mut asked = 0;
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.op != "secret_get" {
                return standard(call, job);
            }
            asked += 1;
            let fields = support::call_fields(&call.header);
            let own = call.recipient.as_deref().expect("its key");
            let another = Recipient::default();
            let mut later = fields.clone();
            later.nonce.push('1');
            let planted = match asked {
                1 => json!("planted"),
                2 => support::disclosed(another.public_key(), &fields, "planted"),
                3 => support::disclosed(own, &later, "planted"),
                4 => {
                    let mut more = support::disclosed(own, &fields, "planted");
                    more["more"] = json!(1);
                    more
                }
                _ => return Reply::Ok(json!("the-value")),
            };
            Reply::Plain(json!({"v": 5, "ok": planted}).to_string().into_bytes())
        }),
    );
    let mut expected = vec![uncertain("secret_get"); 4];
    expected.push(json!({"ok": {"text": "the-value"}}));
    assert_eq!(results(&service, &job), expected);
}

#[test]
fn a_get_whose_key_nobody_vouched_for_is_asked_of_nobody() {
    let mut service = Service::start();
    service.vouches(false);
    let job = probe("in-turn", json!({"ops": [{"secret": "KEY"}]}));
    service.assign(&job, Box::new(standard));
    assert_eq!(
        results(&service, &job),
        [refused(
            words::CREDENTIALS_KIND,
            words::CREDENTIALS_UNAVAILABLE
        )]
    );
    assert!(args_of(&service, "secret_get").is_empty());
}

#[test]
fn a_secret_get_whose_answer_is_lost_is_uncertain_and_never_asked_again() {
    // A get discloses: its class is never, so a lost answer may have
    // disclosed the field, and the get is not posted again.
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [{"secret": "KEY"}]}));
    service.assign(&job, in_order("secret_get", vec![Reply::Dropped]));
    assert_eq!(results(&service, &job), [uncertain("secret_get")]);
    assert_eq!(args_of(&service, "secret_get").len(), 1);
}

#[test]
fn a_secret_name_the_contract_bounds_out_is_refused_unasked_and_never_logged() {
    // CYFR reads 1 to 256 bytes with no control
    // character. An empty name, one of 257 bytes and one with a control
    // character are refused unasked; one of 256 bytes is asked. No log
    // line carries a guest's name.
    let longest = format!("N{}", "a".repeat(255));
    let past = format!("{longest}a");
    let control = "BAD\u{7}NAME".to_owned();
    let mut service = Service::start();
    let ops = json!([
        {"secret": ""},
        {"secret": past},
        {"secret": control},
        {"secret": longest},
    ]);
    let job = probe("in-turn", json!({"ops": ops}));
    service.assign(&job, in_order("secret_get", vec![Reply::Ok(json!("v"))]));
    let unasked = refused(words::INVALID_KIND, words::FIELD_NAME);
    assert_eq!(
        results(&service, &job),
        [
            unasked.clone(),
            unasked.clone(),
            unasked,
            json!({"ok": {"text": "v"}}),
        ]
    );
    assert_eq!(
        args_of(&service, "secret_get"),
        [json!({"ask_no": 4, "field": longest})]
    );
    assert_eq!(service.exit_after_close(SOON).code(), Some(0));
    let log = service.errors();
    for name in [&longest, &control] {
        assert!(!log.contains(name.as_str()), "{log}");
    }
    assert!(!log.contains("BAD"), "{log}");
}

#[test]
fn secrets_token_answers_cyfrs_token_or_hands_on_its_refusal_and_a_lost_answer_is_uncertain() {
    // A provider's name is 1 to 256 bytes, refused unasked otherwise;
    // oauth_token is never asked again.
    let mut service = Service::start();
    let github = json!({"token": "github"});
    let ops = json!([
        github,
        github,
        github,
        github,
        github,
        github,
        {"token": ""},
        {"token": "p".repeat(257)},
    ]);
    let job = probe("in-turn", json!({"ops": ops}));
    service.assign(
        &job,
        in_order(
            "oauth_token",
            vec![
                Reply::Ok(json!("gho_token")),
                Reply::Error(
                    "guest_error",
                    json!({"type": "authorization_required", "message": "Consent first.",
                           "remediation": {"consent": "github"}}),
                ),
                Reply::Dropped,
                Reply::Error("unavailable", json!({})),
                Reply::Error("ended", json!({})),
                Reply::Error("failed", json!({"message": "Its provider did not answer."})),
            ],
        ),
    );
    assert_eq!(
        results(&service, &job),
        [
            json!({"ok": {"text": "gho_token"}}),
            json!({"err": {"refused": {"kind": "authorization_required",
                                       "message": "Consent first.",
                                       "remediation": r#"{"consent":"github"}"#}}}),
            uncertain("oauth_token"),
            // Nothing was begun, and what was begun came to nothing.
            refused(words::CREDENTIALS_KIND, words::CREDENTIALS_UNAVAILABLE),
            refused(words::CREDENTIALS_KIND, words::CREDENTIALS_UNAVAILABLE),
            failed(words::CREDENTIALS_KIND, "Its provider did not answer."),
            refused(words::INVALID_KIND, words::PROVIDER_NAME),
            refused(words::INVALID_KIND, words::PROVIDER_NAME),
        ]
    );
    // Each call takes a number of its own, those refused unasked too.
    assert_eq!(
        args_of(&service, "oauth_token"),
        (1..=6)
            .map(|ask_no| json!({"ask_no": ask_no, "provider": "github"}))
            .collect::<Vec<_>>()
    );
}

// ============================================================================
// A guarded call's number
// ============================================================================

/// The args and answer of each case of `host_api.json`'s guarded cases'
/// `section`, in order.
fn guarded(section: &str) -> Vec<(String, Value, Value)> {
    let v = support::fixture("host_api.json");
    v["guarded_cases"][section]
        .as_array()
        .unwrap_or_else(|| panic!("no guarded cases {section}"))
        .iter()
        .map(|case| {
            let body: Value =
                serde_json::from_str(case["body"].as_str().expect("a body")).expect("JSON");
            let answer: Value = case["answer"].as_str().map_or(Value::Null, |answer| {
                serde_json::from_str(answer).expect("JSON")
            });
            (
                case["callback"].as_str().expect("a callback").to_owned(),
                body["args"].clone(),
                answer,
            )
        })
        .collect()
}

/// A script's reply of a vector's answer.
fn reply(answer: &Value) -> Reply {
    match answer.get("ok") {
        Some(ok) => Reply::Ok(ok.clone()),
        None => {
            let name = match answer["error"].as_str() {
                Some("asked") => "asked",
                Some("line_denied") => "line_denied",
                Some("spent") => "spent",
                other => panic!("no reply for {other:?}"),
            };
            let mut fields = answer.clone();
            let fields_of = fields.as_object_mut().expect("an answer");
            fields_of.remove("v");
            fields_of.remove("error");
            Reply::Error(name, fields)
        }
    }
}

#[test]
fn a_guarded_call_cyfr_asks_the_person_for_waits_on_its_number_and_is_made_again_under_it() {
    // host_api.json's storage write under its number: answered asked, the
    // runner waits on the question under that number, and once it is
    // allowed the same write goes again under the same number and is
    // admitted. The calls are the vector's, in its order, renumbered as
    // this run numbers them: the write is the run's first guarded call.
    let cases = guarded("storage");
    let (_, write, _) = &cases[0];
    let path = write["path"].as_str().expect("a path");
    let content = write["content"].as_str().expect("content");
    let encoded = prima::b64::encode(content.as_bytes());
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [{"write": [path, encoded]}]}));
    // The vector's own number is 6; this run's write takes 1.
    let numbered = |args: &Value| {
        let mut args = args.clone();
        args["ask_no"] = json!(1);
        if args.get("content").is_some() {
            args["content"] = json!(encoded);
        }
        args
    };
    let renumbered = |answer: &Value| {
        let mut answer = answer.clone();
        if answer.get("ask_no").is_some() {
            answer["ask_no"] = json!(1);
        }
        answer
    };
    // The three decisions that end in the write's admission.
    let replies: Vec<Reply> = cases[..3]
        .iter()
        .map(|(_, _, answer)| reply(&renumbered(answer)))
        .collect();
    let mut replies = replies.into_iter();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "storage" | "question_wait" => replies.next().unwrap_or(Reply::Silent),
            _ => standard(call, job),
        }),
    );
    assert_eq!(
        results(&service, &job),
        [json!({"ok": {"size": content.len()}})]
    );
    let sent: Vec<(String, Value)> = service
        .calls
        .lock()
        .expect("the calls")
        .iter()
        .filter(|call| call.op == "storage" || call.op == "question_wait")
        .map(|call| (call.op.clone(), call.args.clone()))
        .collect();
    let cased: Vec<(String, Value)> = cases[..3]
        .iter()
        .map(|(op, args, _)| (op.clone(), numbered(args)))
        .collect();
    assert_eq!(sent, cased);
}

#[test]
fn a_guarded_call_the_person_said_no_to_is_refused_line_denied_and_each_call_has_its_number() {
    // A pin's line asked, waited on and denied: its repeat under the same
    // number is refused line_denied, which the guest is answered and which
    // opens no fetch. Two separate storage acts take two numbers, each
    // asked again under its own.
    let mut service = Service::start();
    let ops = json!([
        {"fetch": {"method": "get", "url": "https://wttr.in/Paris?format=j1", "headers": [],
                   "body": "", "fill": 0, "end": true}},
        {"exists": "a"},
        {"exists": "b"},
    ]);
    let job = probe("in-turn", json!({"ops": ops}));
    let pin_denied = guarded("pin_denied");
    let mut pins = pin_denied
        .iter()
        .filter(|(op, _, _)| op == "egress_pin")
        .map(|(_, _, answer)| {
            let mut answer = answer.clone();
            answer["ask_no"] = json!(1);
            reply(&answer)
        })
        .collect::<Vec<_>>()
        .into_iter();
    let mut storage = vec![
        Reply::Error("asked", json!({"ask_no": 2})),
        Reply::Ok(json!({"path": "a", "exists": true})),
        Reply::Error("asked", json!({"ask_no": 3})),
        Reply::Ok(json!({"path": "b", "exists": false})),
    ]
    .into_iter();
    let mut waits = vec![
        Reply::Ok(json!({"answer": "denied"})),
        Reply::Ok(json!({"pending": true})),
        Reply::Ok(json!({"answer": "allowed"})),
        Reply::Ok(json!({"answer": "allowed"})),
    ]
    .into_iter();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "egress_pin" => pins.next().unwrap_or(Reply::Silent),
            "storage" => storage.next().unwrap_or(Reply::Silent),
            "question_wait" => waits.next().unwrap_or(Reply::Silent),
            _ => standard(call, job),
        }),
    );
    assert_eq!(
        results(&service, &job),
        [
            refused(words::LINE_DENIED_KIND, words::LINE_DENIED),
            json!({"ok": {"flag": true}}),
            json!({"ok": {"flag": false}}),
        ]
    );
    let numbers = |op: &str| -> Vec<Value> {
        args_of(&service, op)
            .iter()
            .map(|args| args["ask_no"].clone())
            .collect()
    };
    assert_eq!(numbers("egress_pin"), [json!(1), json!(1)]);
    assert_eq!(
        numbers("question_wait"),
        [json!(1), json!(2), json!(2), json!(3)]
    );
    assert_eq!(numbers("storage"), [json!(2), json!(2), json!(3), json!(3)]);
    assert!(service.frames_of("fetch").is_empty());
    assert!(args_of(&service, "record_denial").is_empty());
}

#[test]
fn an_attached_fetch_cyfr_asks_for_is_sent_again_under_its_number_with_a_fresh_call_id() {
    // An attached request refused asked, naming its call id: the runner
    // waits on its number and sends it again, the same number and every
    // stable member, under a new call id, whose answer it reads.
    let mut service = Service::start();
    let url = "https://api.example.com/v1/items?page=2";
    let ops = json!([
        {"fetch": {"method": "get", "url": url, "headers": [["accept", "application/json"]],
                   "body": "", "fill": 0, "end": true, "connection": "api_key"}},
    ]);
    let job = probe("in-turn", json!({"ops": ops}));
    let mut tries = 0;
    service.assign_fetching(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "question_wait" => Reply::Ok(json!({"answer": "allowed"})),
            _ => standard(call, job),
        }),
        Box::new(move |fetch, job| {
            tries += 1;
            let call_id = fetch["call_id"].as_str().expect("a call id");
            if tries == 1 {
                let asked = json!({"v": 5, "error": "asked", "ask_no": fetch["ask_no"],
                                   "call_id": call_id});
                return vec![
                    support::answered_refusal(job, &asked, &support::Signed::default()),
                    support::Upstream::End(Some("refused")),
                ];
            }
            let head = json!({"status": 200, "headers": []}).to_string();
            vec![
                support::Upstream::Frame(support::seal_frame(
                    job,
                    call_id,
                    0,
                    "head",
                    head.as_bytes(),
                )),
                support::Upstream::Frame(support::seal_frame(job, call_id, 1, "chunk", b"ok")),
                support::Upstream::Frame(support::seal_frame(job, call_id, 2, "end", b"")),
                support::Upstream::End(None),
            ]
        }),
    );
    let results = results(&service, &job);
    assert_eq!(
        results[0]["ok"]["fetched"]["status"],
        json!(200),
        "{results:?}"
    );
    let fetches = service.frames_of("fetch");
    assert_eq!(fetches.len(), 2, "{fetches:?}");
    let stable = |fetch: &Value| {
        let mut fetch = fetch.clone();
        for member in ["call_id", "seq"] {
            fetch.as_object_mut().expect("a frame").remove(member);
        }
        fetch
    };
    assert_eq!(stable(&fetches[0]), stable(&fetches[1]));
    assert_eq!(fetches[0]["ask_no"], json!(1));
    assert_ne!(fetches[0]["call_id"], fetches[1]["call_id"]);
    assert_eq!(
        args_of(&service, "question_wait"),
        [json!({"ask_no": 1, "max_wait_ms": 20_000})]
    );
}

// ============================================================================
// cyfr:host/events
// ============================================================================

/// CYFR's reply to each delta of a `push_deltas` call: acknowledged.
fn acknowledged(call: &support::Call) -> Value {
    let deltas = call.args["deltas"].as_array().map_or(0, Vec::len);
    json!(vec![r#"{"ok":true,"sequence":"3.0"}"#; deltas])
}

/// The events of each `push_deltas` call the service was sent, in order.
fn batches(service: &Service) -> Vec<Vec<Value>> {
    service
        .calls_of("push_deltas")
        .iter()
        .map(|call| {
            call.args["deltas"]
                .as_array()
                .expect("the deltas")
                .iter()
                .map(|delta| delta["event"].clone())
                .collect()
        })
        .collect()
}

#[test]
fn emit_pushes_its_event_as_a_delta_and_answers_cyfrs_reply_to_it() {
    // An acknowledged event is ok; CYFR's refusal of the event crosses as
    // it is; a call CYFR refuses, or answers with a reply for some other
    // number of events, is a dispatch_error.
    let mut service = Service::start();
    let ops: Vec<Value> = (1..=4)
        .map(|n| json!({"emit": format!(r#"{{"n":{n}}}"#)}))
        .collect();
    let job = probe("in-turn", json!({"ops": ops}));
    service.assign(
        &job,
        in_order(
            "push_deltas",
            vec![
                Reply::Ok(json!([r#"{"ok":true,"sequence":"3.0"}"#])),
                Reply::Ok(json!([
                    r#"{"error":{"type":"emit_budget","message":"The run's emit budget is spent."}}"#
                ])),
                Reply::Error("lost", json!({})),
                Reply::Ok(json!([r#"{"ok":true}"#, r#"{"ok":true}"#])),
            ],
        ),
    );
    assert_eq!(
        results(&service, &job),
        [
            json!({"ok": "nothing"}),
            refused("emit_budget", "The run's emit budget is spent."),
            failed(words::DISPATCH_KIND, words::EMIT_FAILED),
            failed(words::DISPATCH_KIND, words::EMIT_FAILED),
        ]
    );
    let sent = service.calls_of("push_deltas");
    assert_eq!(sent.len(), 4);
    for (n, call) in (1..=4).zip(&sent) {
        assert_eq!(
            call.args,
            json!({"deltas": [{"attempt": job.attempt, "event": format!(r#"{{"n":{n}}}"#),
                               "execution_id": job.execution_id, "fence": 2}]})
        );
    }
}

#[test]
fn emits_made_together_while_a_batch_is_in_flight_go_in_one_batch_in_call_order() {
    // The first event's batch is answered two seconds after it is posted;
    // the probe drops its emit after 300 ms, the batch long taken, and
    // makes three more together. One batch is in flight at a time: the
    // three wait, and go as one push_deltas, in the order they were made,
    // once the first is answered.
    let mut service = Service::start();
    let then: Vec<Value> = ["a", "b", "c"]
        .iter()
        .map(|name| json!({"emit": format!(r#"{{"e":"{name}"}}"#)}))
        .collect();
    let job = probe(
        "dropping",
        json!({"ops": [{"emit": r#"{"e":"first"}"#}], "after": 300, "then": then}),
    );
    let mut pushed = 0;
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "push_deltas" => {
                pushed += 1;
                if pushed == 1 {
                    Reply::Later(Duration::from_millis(2_000), acknowledged(call))
                } else {
                    Reply::Ok(acknowledged(call))
                }
            }
            _ => standard(call, job),
        }),
    );
    assert_eq!(results(&service, &job), vec![json!({"ok": "nothing"}); 3]);
    assert_eq!(
        batches(&service),
        [
            vec![json!(r#"{"e":"first"}"#)],
            vec![
                json!(r#"{"e":"a"}"#),
                json!(r#"{"e":"b"}"#),
                json!(r#"{"e":"c"}"#)
            ],
        ]
    );
    assert_eq!(
        ops_among(&service, &["push_deltas", "answered:push_deltas"]),
        ["push_deltas", "answered:push_deltas", "push_deltas"]
    );
}

#[test]
fn a_batch_whose_answer_is_lost_is_uncertain_to_each_of_its_emits_and_never_posted_again() {
    // The first batch is in flight as three emits are made together, as
    // above; the batch they then go in is lost. CYFR may have pushed and
    // charged its events: each is then on the stream once or not at all.
    let mut service = Service::start();
    let then: Vec<Value> = ["a", "b", "c"]
        .iter()
        .map(|name| json!({"emit": format!(r#"{{"e":"{name}"}}"#)}))
        .collect();
    let job = probe(
        "dropping",
        json!({"ops": [{"emit": r#"{"e":"first"}"#}], "after": 300, "then": then}),
    );
    let mut pushed = 0;
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "push_deltas" => {
                pushed += 1;
                if pushed == 1 {
                    Reply::Later(Duration::from_millis(2_000), acknowledged(call))
                } else {
                    Reply::Dropped
                }
            }
            _ => standard(call, job),
        }),
    );
    assert_eq!(results(&service, &job), vec![uncertain("push_deltas"); 3]);
    let batches = batches(&service);
    assert_eq!(batches.len(), 2, "never posted again: {batches:?}");
    assert_eq!(batches[1].len(), 3, "{batches:?}");
}

#[test]
fn an_event_past_max_request_size_is_refused_unqueued_and_one_at_it_is_pushed() {
    let mut service = Service::start();
    let ops = json!([
        {"emit": r#"{"n":12345}"#},
        {"emit": r#"{"n":123}"#},
        {"emit": r#"{"n":12}"#},
    ]);
    let job = bound(
        "in-turn",
        json!({"ops": ops}),
        json!({"max_request_size": 8}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "push_deltas" => Reply::Ok(acknowledged(call)),
            _ => standard(call, job),
        }),
    );
    let too_large = refused(words::TOO_LARGE_KIND, words::EVENT_TOO_LARGE);
    assert_eq!(
        results(&service, &job),
        [too_large.clone(), too_large, json!({"ok": "nothing"})]
    );
    assert_eq!(batches(&service), [vec![json!(r#"{"n":12}"#)]]);
}

#[test]
fn the_run_closes_only_once_its_last_batch_of_events_is_answered() {
    // The probe drops its emit after 300 ms, its batch long taken, and
    // returns; the batch is answered two seconds after it was posted, and
    // only then is the attempt closed.
    let mut service = Service::start();
    let job = probe(
        "dropping",
        json!({"ops": [{"emit": r#"{"e":"last"}"#}], "after": 300, "then": []}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "push_deltas" => Reply::Later(Duration::from_millis(2_000), acknowledged(call)),
            _ => standard(call, job),
        }),
    );
    let (output, _events) = closed(&service, &job);
    assert_eq!(output["results"], json!([]), "{output}");
    let millis = output["millis"].as_u64().expect("its time");
    assert!(millis < 2_000, "the probe returned after {millis} ms");
    assert_eq!(
        ops_among(
            &service,
            &["push_deltas", "answered:push_deltas", "complete"]
        ),
        ["push_deltas", "answered:push_deltas", "complete"]
    );
}

// ============================================================================
// cyfr:host/ask
// ============================================================================

/// An ask op of the probe's.
fn ask(action: &str, summary: &str, operation: &str) -> Value {
    json!({"ask": {"action": action, "summary": summary, "operation": operation}})
}

fn drop_users() -> Value {
    ask("delete_table", "drop the table users", "DROP TABLE users;")
}

/// An op's result: the answer `answer` in its JSON form.
fn answered(answer: Value) -> Value {
    json!({"ok": {"answered": answer}})
}

fn unanswered(why: &str) -> Value {
    answered(json!({"none": why}))
}

#[test]
fn the_question_cases_are_answered_to_the_guest_as_the_vector_says() {
    // `contracts/vectors/host_api.json`'s question_cases, in the order one
    // attempt asks, each answered as the vector answers it: every ask and
    // wait the runner sends is the case's body, and the guest is answered
    // as each case's answer says. A case's keyed replay and a changed
    // request under an ask's number are CYFR's to answer: the runner sends
    // each ask once under its own number, again only on a lost answer.
    let v = support::fixture("host_api.json");
    let cases: Vec<Value> = v["question_cases"]["cases"]
        .as_array()
        .expect("the question cases")
        .clone();
    let case = |name: &str| -> Value {
        cases
            .iter()
            .find(|case| case["name"] == name)
            .unwrap_or_else(|| panic!("no case {name}"))
            .clone()
    };
    let args = |case: &Value| -> Value {
        serde_json::from_str::<Value>(case["body"].as_str().expect("a body")).expect("JSON")["args"]
            .clone()
    };
    let ok = |case: &Value| -> Value {
        serde_json::from_str::<Value>(case["answer"].as_str().expect("an answer"))
            .expect("JSON")["ok"]
            .clone()
    };
    let request = |case: &Value| {
        let args = args(case);
        ask(
            args["action"].as_str().expect("an action"),
            args["summary"].as_str().expect("a summary"),
            args["operation"].as_str().expect("an operation"),
        )
    };
    // Each ask the guest makes, the cases its calls are answered by in
    // turn, and the answer the guest is handed.
    let asks: Vec<(Vec<Value>, Value)> = vec![
        (
            vec![case("opened"), case("wait_timed_out"), case("allowed")],
            answered(json!("allowed")),
        ),
        (
            vec![case("paced"), case("paced_admitted")],
            answered(json!("allowed")),
        ),
        (vec![case("invalid")], unanswered("invalid")),
    ];
    let scripted: Vec<Reply> = asks
        .iter()
        .flat_map(|(cases, _)| cases.iter().map(|case| Reply::Ok(ok(case))))
        .collect();
    let mut service = Service::start();
    let ops: Vec<Value> = asks.iter().map(|(cases, _)| request(&cases[0])).collect();
    let job = probe("in-turn", json!({"ops": ops}));
    let mut scripted = scripted.into_iter();
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.op.starts_with("question_") {
                scripted.next().unwrap_or(Reply::Silent)
            } else {
                standard(call, job)
            }
        }),
    );
    let expected: Vec<Value> = asks.iter().map(|(_, answer)| answer.clone()).collect();
    assert_eq!(results(&service, &job), expected);
    let sent: Vec<(String, Value)> = service
        .calls
        .lock()
        .expect("the calls")
        .iter()
        .filter(|call| call.op.starts_with("question_"))
        .map(|call| (call.op.clone(), call.args.clone()))
        .collect();
    // The unwatched case, which ends its run, is asked in a run of its own
    // below: the invalid ask takes the number it leaves.
    let cased: Vec<(String, Value)> = asks
        .iter()
        .flat_map(|(cases, _)| cases.iter())
        .map(|asked| {
            let mut sent = args(asked);
            if asked["name"] == "invalid" {
                sent["ask_no"] = args(&case("unwatched"))["ask_no"].clone();
            }
            (
                asked["callback"].as_str().expect("a callback").to_owned(),
                sent,
            )
        })
        .collect();
    assert_eq!(sent, cased);
    // A denied and an unavailable wait answer the guest so.
    for (name, answer) in [
        ("denied", answered(json!("denied"))),
        ("unavailable", unanswered("unavailable")),
    ] {
        let mut service = Service::start();
        let job = probe("in-turn", json!({"ops": [request(&case("opened"))]}));
        let mut scripted =
            vec![Reply::Ok(ok(&case("opened"))), Reply::Ok(ok(&case(name)))].into_iter();
        service.assign(
            &job,
            Box::new(move |call, job| {
                if call.op.starts_with("question_") {
                    scripted.next().unwrap_or(Reply::Silent)
                } else {
                    standard(call, job)
                }
            }),
        );
        assert_eq!(results(&service, &job), [answer], "{name}");
        assert_eq!(
            args_of(&service, "question_wait"),
            [args(&case(name))],
            "{name}"
        );
    }
    // An unwatched run's ask no standing answer covers is refused asked,
    // naming its number: the run ends there, its question left for the
    // person, and nothing is waited on.
    let unwatched = case("unwatched");
    let refusal: Value =
        serde_json::from_str(unwatched["answer"].as_str().expect("an answer")).expect("JSON");
    assert_eq!(refusal["error"], "asked");
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [request(&unwatched), drop_users()]}),
    );
    service.assign(
        &job,
        in_order(
            "question_ask",
            vec![Reply::Error("asked", json!({"ask_no": 1}))],
        ),
    );
    let (sentence, _events) = failure(&service, &job);
    assert_eq!(sentence, words::UNWATCHED_ASK);
    assert_eq!(args_of(&service, "question_ask").len(), 1);
    assert!(args_of(&service, "question_wait").is_empty());
}

#[test]
fn an_ask_waits_out_its_allowance_and_then_its_open_question_and_the_next_takes_the_next_number() {
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [drop_users(), drop_users()]}));
    let (mut asked, mut waited) = (0, 0);
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "question_ask" => {
                asked += 1;
                if asked == 1 {
                    Reply::Ok(json!({"retry_after_ms": 5}))
                } else {
                    Reply::Ok(json!({"pending": true}))
                }
            }
            "question_wait" => {
                waited += 1;
                if waited == 1 {
                    Reply::Ok(json!({"pending": true}))
                } else {
                    Reply::Ok(json!({"answer": "allowed"}))
                }
            }
            _ => standard(call, job),
        }),
    );
    assert_eq!(results(&service, &job), vec![answered(json!("allowed")); 2]);
    assert_eq!(
        ops_among(&service, &["question_ask", "question_wait"]),
        [
            "question_ask",
            "question_ask",
            "question_wait",
            "question_wait",
            "question_ask",
            "question_wait"
        ]
    );
    let asks = args_of(&service, "question_ask");
    assert_eq!(
        asks[0],
        json!({"action": "delete_table", "ask_no": 1, "operation": "DROP TABLE users;",
               "summary": "drop the table users"})
    );
    assert_eq!(asks[1], asks[0]);
    assert_eq!(asks[2]["ask_no"], 2);
    let waits = args_of(&service, "question_wait");
    assert_eq!(waits[0], json!({"ask_no": 1, "max_wait_ms": 20000}));
    assert_eq!(waits[2], json!({"ask_no": 2, "max_wait_ms": 20000}));
}

#[test]
fn a_paced_ask_waits_as_long_as_cyfr_says_before_it_is_sent_again_signed_afresh() {
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [drop_users()]}));
    let asked: Arc<Mutex<Vec<Instant>>> = Arc::new(Mutex::new(Vec::new()));
    let at = asked.clone();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "question_ask" => {
                let mut at = at.lock().expect("the asks");
                at.push(Instant::now());
                if at.len() == 1 {
                    Reply::Ok(json!({"retry_after_ms": 300}))
                } else {
                    Reply::Ok(json!({"answer": "allowed"}))
                }
            }
            _ => standard(call, job),
        }),
    );
    assert_eq!(results(&service, &job), [answered(json!("allowed"))]);
    let asked = asked.lock().expect("the asks").clone();
    assert_eq!(asked.len(), 2);
    let waited = asked[1] - asked[0];
    assert!(
        waited >= Duration::from_millis(300),
        "asked again after {waited:?}"
    );
    let calls = service.calls_of("question_ask");
    assert_eq!(calls[0].args, calls[1].args);
    assert_eq!(calls[0].args["ask_no"], 1);
    assert_ne!(calls[0].header, calls[1].header);
}

#[test]
fn asks_made_together_take_numbers_apart_and_each_keeps_its_own_when_sent_again() {
    // Each ask takes its number once, in its first poll: three made at once
    // are 1, 2 and 3, and each, paced, is sent again under its own.
    let mut service = Service::start();
    let ops: Vec<Value> = ["a", "b", "c"]
        .iter()
        .map(|table| {
            ask(
                "delete_table",
                &format!("drop the table {table}"),
                &format!("DROP TABLE {table};"),
            )
        })
        .collect();
    let job = probe("together", json!({"ops": ops}));
    let mut seen: Vec<Value> = Vec::new();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "question_ask" => {
                let number = call.args["ask_no"].clone();
                if seen.contains(&number) {
                    Reply::Ok(json!({"answer": "allowed"}))
                } else {
                    seen.push(number);
                    Reply::Ok(json!({"retry_after_ms": 50}))
                }
            }
            _ => standard(call, job),
        }),
    );
    assert_eq!(results(&service, &job), vec![answered(json!("allowed")); 3]);
    let calls = service.calls_of("question_ask");
    let mut numbers: Vec<u64> = calls
        .iter()
        .map(|call| call.args["ask_no"].as_u64().expect("a number"))
        .collect();
    numbers.sort_unstable();
    assert_eq!(numbers, [1, 1, 2, 2, 3, 3]);
    for number in 1..=3 {
        let sent: Vec<&support::Call> = calls
            .iter()
            .filter(|call| call.args["ask_no"] == number)
            .collect();
        assert_eq!(sent[0].args, sent[1].args, "{number}");
        assert_ne!(sent[0].header, sent[1].header, "{number}");
    }
    let tables: std::collections::BTreeSet<&str> = calls
        .iter()
        .map(|call| call.args["operation"].as_str().expect("an operation"))
        .collect();
    assert_eq!(tables.len(), 3, "each number is one ask's: {calls:?}");
}

#[test]
fn an_ask_nobody_answers_is_unavailable_and_one_past_the_bound_invalid() {
    // An answer lost twice (question_ask is asked again once, keyed), a
    // refusal and CYFR's own none(unavailable) are unavailable; a request
    // whose call is past the host's bound is invalid, never posted.
    let mut service = Service::start();
    let big = ask(
        "delete_table",
        "drop the table users",
        &"x".repeat(prima::locus::envelope::MAX_BODY_BYTES),
    );
    let job = probe(
        "in-turn",
        json!({"ops": [drop_users(), drop_users(), drop_users(), big]}),
    );
    service.assign(
        &job,
        in_order(
            "question_ask",
            vec![
                Reply::Dropped,
                Reply::Dropped,
                Reply::Error("lost", json!({})),
                Reply::Ok(json!({"answer": {"none": "unavailable"}})),
            ],
        ),
    );
    assert_eq!(
        results(&service, &job),
        [
            unanswered("unavailable"),
            unanswered("unavailable"),
            unanswered("unavailable"),
            unanswered("invalid"),
        ]
    );
    let numbers: Vec<Value> = args_of(&service, "question_ask")
        .iter()
        .map(|args| args["ask_no"].clone())
        .collect();
    assert_eq!(numbers, [json!(1), json!(1), json!(2), json!(3)]);
}

#[test]
fn an_ask_answered_in_no_shape_the_wire_knows_is_unavailable_and_asked_no_more() {
    let shapes = [
        json!({"answer": "maybe"}),
        json!({"answer": {"none": "bored"}}),
        json!({"pending": true, "answer": "allowed"}),
        json!({"retry_after_ms": 0}),
        json!("allowed"),
    ];
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": vec![drop_users(); shapes.len() + 1]}),
    );
    let mut asked = shapes.into_iter();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            // The last ask's question opens, and its wait is answered in no
            // shape either.
            "question_ask" => Reply::Ok(asked.next().unwrap_or(json!({"pending": true}))),
            "question_wait" => Reply::Ok(json!({"answer": "maybe"})),
            _ => standard(call, job),
        }),
    );
    assert_eq!(results(&service, &job), vec![unanswered("unavailable"); 6]);
    let mut asked = vec!["question_ask"; 6];
    asked.push("question_wait");
    assert_eq!(
        ops_among(&service, &["question_ask", "question_wait"]),
        asked
    );
}

#[test]
fn a_guest_stopped_while_it_waits_on_an_ask_waits_no_more_after_its_close() {
    // The run's deadline stops the probe as it waits on an open question: the
    // stop is the attempt's, not the import's.
    let mut service = Service::start();
    let mut job = probe("together", json!({"ops": [drop_users()]}));
    // That holds the probe's compile too, which takes seconds on a loaded
    // host: the probe asks within it, and waits out the rest.
    (job.timeout_ms, job.at_cards_ms) = (15_000, 0);
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "question_ask" => Reply::Ok(json!({"pending": true})),
            // The question stays open: each wait is answered so 20 ms after
            // it is asked, and the probe waits as long as it lives.
            "question_wait" => Reply::Later(Duration::from_millis(20), json!({"pending": true})),
            _ => standard(call, job),
        }),
    );
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": false})
    );
    // A guest left running past its close would wait again every 20 ms or
    // so: this long after it, it would have waited more than a dozen times.
    std::thread::sleep(Duration::from_millis(300)); // sleep-ok: the window after the close in which no question_wait may come
    let ops = service.ops();
    let closed = ops
        .iter()
        .position(|op| op == "fail")
        .expect("the attempt closed");
    let waits: Vec<usize> = (0..ops.len())
        .filter(|at| ops[*at] == "question_wait")
        .collect();
    assert!(
        !waits.is_empty(),
        "it waited on its question: {ops:?}; {:?}",
        service.calls_of("fail")[0].args["outcome"]
    );
    assert!(
        waits.iter().all(|at| *at < closed),
        "a question_wait after the close: {ops:?}"
    );
    assert_eq!(
        service.calls_of("fail")[0].args["outcome"]["error"],
        words::timeout(Over::Deadline, 15_000)
    );
    assert_eq!(service.exit_after_close(SOON).code(), Some(0));
}

// ============================================================================
// cyfr:host/clock
// ============================================================================

/// What a guest waits for by WASI's monotonic clock is its run's own time: it
/// stands still while a question of the run waits, by the clock and by each wait
/// on it.
#[tokio::test]
async fn wasis_monotonic_clock_and_what_waits_on_it_stand_still_with_the_run() {
    use cyfr_runner::imports::Guest;
    use wasmtime::component::Resource;
    use wasmtime_wasi::WasiView as _;
    use wasmtime_wasi::p2::bindings::clocks::monotonic_clock::Host as _;
    use wasmtime_wasi::p2::bindings::io::poll::Host as _;

    const LONG: Duration = Duration::from_millis(100);
    let long = u64::try_from(LONG.as_nanos()).expect("so short");
    let parent = Job::new(PROBE, "{}");
    let run = crate::held::unread(&parent, Box::new(standard)).await;
    let time = run.host.time().clone();
    time.begins(Duration::from_secs(30), 60_000, 0);
    let mut guest = Guest::new(Arc::new(run));
    let waits = time.stands_still();
    let now = guest.now().expect("the time");
    let ready = [
        guest.subscribe_duration(long).expect("a wait"),
        guest.subscribe_instant(now + long).expect("a wait"),
    ];
    for pollable in &ready {
        let one = vec![Resource::new_borrow(pollable.rep())];
        let polled = tokio::time::timeout(3 * LONG, guest.ctx().table.poll(one)).await;
        assert!(polled.is_err(), "it waited for no person");
    }
    assert_eq!(guest.now().expect("the time"), now);
    drop(waits);
    for pollable in &ready {
        let one = vec![Resource::new_borrow(pollable.rep())];
        let polled = tokio::time::timeout(SOON, guest.ctx().table.poll(one)).await;
        assert_eq!(polled.expect("it is ready").expect("a poll"), [0]);
    }
    assert!(guest.now().expect("the time") >= now + long);
}

#[test]
fn a_second_sleep_while_one_is_pending_is_refused_at_once() {
    let mut service = Service::start();
    let job = probe(
        "together",
        json!({"ops": [{"sleep": 300}, {"sleep": 10}, {"sleep": 10}]}),
    );
    service.assign(&job, Box::new(standard));
    let (output, _events) = closed(&service, &job);
    let pending = refused(words::SLEEP_KIND, words::SLEEP_PENDING);
    assert_eq!(
        output["results"],
        json!([{"ok": "nothing"}, pending, pending]),
        "{output}"
    );
    let millis = output["millis"].as_u64().expect("its time");
    assert!(millis >= 300, "the first sleep slept {millis} ms");
}

#[test]
fn a_sleep_ended_by_its_calls_drop_lets_the_next_one_go() {
    // The probe sleeps ten seconds, and its own timer, a second sleep, is
    // refused at once: it drops the pending sleep then, and sleeps again.
    // A dropped sleep that stayed pending would refuse the next.
    let mut service = Service::start();
    let job = probe(
        "dropping",
        json!({"ops": [{"sleep": 10_000}], "after": 100, "then": [{"sleep": 10}]}),
    );
    service.assign(&job, Box::new(standard));
    let (output, _events) = closed(&service, &job);
    assert_eq!(output["results"], json!([{"ok": "nothing"}]), "{output}");
    let millis = output["millis"].as_u64().expect("its time");
    assert!(millis < 5_000, "the dropped sleep held the run {millis} ms");
}
