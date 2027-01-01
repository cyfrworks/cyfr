// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/invoke` on the real binary and a scripted service end
//! (`support`): a reagent's children, each admitted by CYFR and run as an
//! attempt of its runner's subtree, and its catalog tool calls; the
//! subtree's cancels, its close and the runner's reuse after it. The
//! parent is the test reagent (`tests/wasm/probe`), whose `child` and
//! `tool` ops make the calls; a child is a run of the probe too, or of
//! another digest where a test needs one.
//!
//! The args of `admit_child`, `release_child` and `tool_call` asserted
//! here are the shapes the runner sends today, ahead of the HostAPI
//! wire's (each such assertion says so).

// A test prints its own diagnostics to the test harness's standard error
// (`clippy.toml` refuses `eprintln!` in the runner).
#![allow(clippy::disallowed_macros)]

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use prima::digest::Digest;
use prima::locus::envelope::{self, MAX_ARGUMENT_DEPTH, MAX_ARGUMENT_VALUES};
use prima::locus::host_api::Callback;
use prima::locus::worker::{Assignment, Attempt, AttemptKeys, Token};
use serde_json::{Value, json};

use crate::support::{self, Job, PROBE, Reply, Service, TEST_WASM, Upstream, call, pin, standard};
use cyfr_runner::budget;
use cyfr_runner::control;
use cyfr_runner::host::Keyed;
use cyfr_runner::time::Over;
use cyfr_runner::words;

const SOON: Duration = Duration::from_secs(60);

/// The probe's interface.
const API: &str = "test:probe/api@0.1.0";

/// The reference a parent names its child by: CYFR resolves it, and the
/// runner hands it on as it is.
const REFERENCE: &str = "r:local.probe:0.1.0";

/// The probe's function `name`, by its canonical name.
fn function(name: &str) -> String {
    format!("{API}#{name}")
}

/// A root running the probe's `name` with `args`, on a node of its own.
fn probe(name: &str, args: Value) -> Job {
    Job::new(PROBE, &call(&function(name), args)).bound(json!({}))
}

/// A child of `parent`'s subtree running the probe's `name` with `args`.
fn child(parent: &Job, name: &str, args: Value) -> Job {
    parent.child(PROBE, &call(&function(name), args))
}

/// The probe's op running its own `name` with `args` as a child.
fn run(name: &str, args: &Value) -> Value {
    json!({"child": {"reference": REFERENCE, "function": function(name),
                     "args": args.to_string()}})
}

/// The probe's op running a child whose args are the text `args`, as given.
fn run_text(reference: &str, args: &str) -> Value {
    json!({"child": {"reference": reference, "function": function("echo"), "args": args}})
}

/// The probe's op calling the catalog tool `name`'s `action` with `args`.
fn tool(name: &str, action: &str, args: &Value) -> Value {
    tool_text(name, action, &args.to_string())
}

/// The probe's op calling a tool whose args are the text `args`, as given.
fn tool_text(name: &str, action: &str, args: &str) -> Value {
    json!({"tool": [name, action, args]})
}

/// CYFR's answers: each `admit_child` answered with the next of `children`
/// admitted under its caller's keys, each `release_child` confirmed, the
/// rest as `standard` answers them.
fn admitting(children: Vec<Job>) -> support::Script {
    let children = Arc::new(Mutex::new(VecDeque::from(children)));
    Box::new(move |call, job| match call.op.as_str() {
        "admit_child" => match children.lock().expect("the children").pop_front() {
            Some(child) => Reply::Ok(job.of(&call.attempt).admitted(&child)),
            None => Reply::Error(
                "guest_error",
                json!({"type": "dispatch_error", "message": "no child scripted"}),
            ),
        },
        "release_child" => Reply::Ok(json!(true)),
        _ => standard(call, job),
    })
}

/// What the runner wrote on its control channel as a test read it: the
/// `child` frames and the events.
#[derive(Default)]
struct Seen {
    children: Vec<Value>,
    events: Vec<Value>,
}

impl Seen {
    /// Read lines until one `wanted` holds for, which is answered, keeping
    /// each child frame and event read on the way.
    fn until(&mut self, service: &Service, wanted: impl Fn(&Value) -> bool) -> Value {
        loop {
            let line = service.line(SOON);
            match line["type"].as_str() {
                Some("event") => self.events.push(line.clone()),
                Some("child") => self.children.push(line.clone()),
                _ => {}
            }
            if wanted(&line) {
                return line;
            }
        }
    }

    /// The subtree's last frame: `complete` or `exit`.
    fn last(&mut self, service: &Service) -> Value {
        self.until(service, |line| {
            matches!(line["type"].as_str(), Some("complete" | "exit"))
        })
    }

    /// Each `invoke.run` and `invoke.tool` event, in order: its name and
    /// its metadata.
    fn invoked(&self) -> Vec<(String, Value)> {
        self.events
            .iter()
            .filter(|event| ended(event, "invoke.run") || ended(event, "invoke.tool"))
            .map(|event| {
                let name = event["name"].as_str().unwrap_or_default().to_owned();
                (name, event["metadata"].clone())
            })
            .collect()
    }
}

/// Whether `line` is the event of a call of `name` (`invoke.run` or
/// `invoke.tool`) that ended.
fn ended(line: &Value, name: &str) -> bool {
    line["name"] == name
}

/// The calls of `op` the attempt `job` made.
fn calls(service: &Service, op: &str, job: &Job) -> Vec<support::Call> {
    service
        .calls_of(op)
        .into_iter()
        .filter(|call| call.attempt == job.attempt)
        .collect()
}

/// Whether nothing of `job`'s attempt reached CYFR.
fn ran_nothing(service: &Service, job: &Job) -> bool {
    service
        .calls
        .lock()
        .expect("the calls")
        .iter()
        .all(|call| call.attempt != job.attempt)
}

/// `job`'s output, as its one close recorded it.
fn output(service: &Service, job: &Job) -> Value {
    let close = calls(service, "complete", job);
    assert_eq!(
        close.len(),
        1,
        "one close of {}: {:?}; {:?}; stderr: {}",
        job.execution_id,
        service.ops(),
        calls(service, "fail", job)
            .first()
            .map(|fail| fail.args.clone()),
        service.errors()
    );
    close[0].args["outcome"]["output"].clone()
}

/// What each of the probe's calls answered, in order.
fn results(service: &Service, job: &Job) -> Vec<Value> {
    output(service, job)["results"]
        .as_array()
        .expect("the probe's results")
        .clone()
}

/// The document a call answered `ok`: its text, read.
fn answered(result: &Value) -> Value {
    let text = result["ok"]["text"]
        .as_str()
        .unwrap_or_else(|| panic!("an ok text: {result}"));
    serde_json::from_str(text).unwrap_or_else(|_| panic!("JSON: {text}"))
}

/// An op's result: refused before anything was done.
fn refused(kind: &str, message: &str) -> Value {
    json!({"err": {"refused": {"kind": kind, "message": message, "remediation": null}}})
}

/// An op's result: done or begun, and failed.
fn failed(kind: &str, message: &str) -> Value {
    json!({"err": {"failed": {"kind": kind, "message": message, "remediation": null}}})
}

/// An op's result: its effect not known.
fn uncertain(what: &str) -> Value {
    json!({"err": {"uncertain": what}})
}

/// The child key an `admit_child` named, taken out of its args: what is
/// left is the rest of what the parent asked (wire-dependent).
fn keyed(admit: &support::Call) -> (String, Value) {
    let mut args = admit.args.clone();
    let key = args
        .as_object_mut()
        .expect("args")
        .remove("child_key")
        .and_then(|key| key.as_str().map(str::to_owned))
        .expect("a child key");
    (key, args)
}

/// What `found` finds within `within`, polled; none when it finds nothing
/// in that time.
fn waited<T>(within: Duration, mut found: impl FnMut() -> Option<T>) -> Option<T> {
    let until = Instant::now() + within;
    loop {
        if let Some(found) = found() {
            return Some(found);
        }
        if Instant::now() >= until {
            return None;
        }
        std::thread::sleep(Duration::from_millis(20)); // sleep-ok: polls what the runner reaches, bounded by `within`
    }
}

/// The `cancel_child` line the keeper sends for `child`, which CYFR's
/// script does not hold fenced (unlike `Job::cancel`).
fn cancel_line(child: &Job) -> Vec<u8> {
    control::encode(&control::Message::CancelChild {
        execution_id: child.execution_id.clone(),
    })
    .expect("a cancel_child frame")
}

// ============================================================================
// A child's run
// ============================================================================

#[test]
fn a_child_runs_in_its_parents_runner_announced_and_answers_its_results_json_form() {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "hi"}))]}),
    );
    let child = child(&job, "echo", json!({"text": "hi"}));
    service.assign(&job, admitting(vec![child.clone()]));
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(true), "{last}");
    assert_eq!(
        seen.children,
        [
            json!({"v": 1, "type": "child", "execution_id": child.execution_id,
                "attempt": child.attempt})
        ]
    );
    assert_eq!(results(&service, &job), [json!({"ok": {"text": "\"hi\""}})]);
    // The child is claimed at its admission: it does not attach, runs on
    // its parent's compile of the same digest, and closes under its own
    // keys with its function's result.
    assert!(calls(&service, "attach", &child).is_empty());
    assert!(calls(&service, "fetch_artifact", &child).is_empty());
    assert_eq!(output(&service, &child), json!("hi"));
    // Wire-dependent: the admission's args, its key the runner's own.
    let admit = calls(&service, "admit_child", &job);
    assert_eq!(admit.len(), 1, "{:?}", service.ops());
    let (key, asked) = keyed(&admit[0]);
    assert_eq!(
        key.len(),
        24,
        "18 random bytes in unpadded base64url: {key}"
    );
    assert_eq!(
        asked,
        json!({"args": {"text": "hi"}, "function": function("echo"), "need": null,
               "reference": REFERENCE})
    );
    assert_eq!(
        seen.invoked(),
        [(
            "invoke.run".to_owned(),
            json!({"parent_execution_id": job.execution_id})
        )]
    );
}

#[test]
fn a_child_runs_whose_input_doubles_as_its_admission_carries_it() {
    // Each backslash is two bytes of the call and four of what admits the
    // child, whose sealed text is past a host call's own bound: it comes in
    // pieces and the child runs with every one of them.
    const SLASHES: usize = 300_000;
    let text = json!({"text": "\\".repeat(SLASHES)});
    let job = probe("sizes", json!({"ops": [run("echo", &text)]}));
    let child = child(&job, "echo", text.clone());
    let admission = serde_json::to_string(&job.admitted(&child)).expect("JSON");
    let sealed = admission.len().div_ceil(3) * 4;
    assert!(sealed > prima::locus::envelope::MAX_BODY_BYTES, "{sealed}");
    let room = budget::child_room(cyfr_runner::wire::embedded_len(&text.to_string()) as u64);
    assert!(room >= sealed as u64, "{room} of {sealed}");
    let mut service = Service::start();
    service.assign(&job, admitting(vec![child]));
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    // What it echoes, as JSON text: each backslash two bytes, and the quotes.
    assert_eq!(output(&service, &job), json!([{"ok": 2 * SLASHES + 2}]));
}

#[test]
fn a_childs_result_answers_its_parent_ok_whatever_its_case_and_a_broken_run_answers_failed() {
    // C5: what a child's function returned completes its run, an `err`
    // within it or CYFR's record of an `err` case included; only a run
    // that broke is CYFR's error, `failed`.
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [
            run("in-turn", &json!({"ops": [{"secret": "NONE"}]})),
            run("echo", &json!({"text": "x"})),
            run("trap", &json!({})),
        ]}),
    );
    let refusing = child(&job, "in-turn", json!({"ops": [{"secret": "NONE"}]}));
    let declined = child(&job, "echo", json!({"text": "x"}));
    let trapping = child(&job, "trap", json!({}));
    let mut admitted = admitting(vec![refusing.clone(), declined.clone(), trapping.clone()]);
    let recorded = declined.attempt.clone();
    service.assign(
        &job,
        Box::new(move |call, job| {
            // CYFR stores the value and hands it back as recorded.
            if call.op == "complete" && call.attempt == recorded {
                return Reply::Ok(json!({"err": "declined"}));
            }
            // CYFR refuses a field no declared need holds.
            if call.op == "secret_get" {
                return Reply::Error(
                    "guest_error",
                    json!({"type": "secret_denied", "message": "NONE"}),
                );
            }
            admitted(call, job)
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    let results = results(&service, &job);
    assert_eq!(
        answered(&results[0])["results"],
        json!([refused("secret_denied", "NONE")]),
        "{results:?}"
    );
    assert_eq!(answered(&results[1]), json!({"err": "declined"}));
    let trap = calls(&service, "fail", &trapping);
    assert_eq!(trap.len(), 1, "{:?}", service.ops());
    let sentence = trap[0].args["outcome"]["error"]
        .as_str()
        .expect("a sentence");
    assert!(
        sentence.starts_with(&format!("Reagent call failed for {}", function("trap"))),
        "{sentence}"
    );
    assert_eq!(results[2], failed(words::CHILD_KIND, sentence));
}

#[test]
fn a_child_runs_children_of_its_own_under_its_own_keys() {
    let mut service = Service::start();
    let inner = json!({"ops": [run("echo", &json!({"text": "deep"}))]});
    let job = probe("in-turn", json!({"ops": [run("in-turn", &inner)]}));
    let middle = child(&job, "in-turn", inner);
    let grandchild = child(&job, "echo", json!({"text": "deep"}));
    service.assign(&job, admitting(vec![middle.clone(), grandchild.clone()]));
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    let started: Vec<&Value> = seen
        .children
        .iter()
        .map(|frame| &frame["execution_id"])
        .collect();
    assert_eq!(
        started,
        [&json!(middle.execution_id), &json!(grandchild.execution_id)]
    );
    // The grandchild is the child's to admit, its keys sealed under the
    // child's.
    assert_eq!(calls(&service, "admit_child", &job).len(), 1);
    assert_eq!(calls(&service, "admit_child", &middle).len(), 1);
    assert_eq!(output(&service, &grandchild), json!("deep"));
    let results = results(&service, &job);
    assert_eq!(
        answered(&results[0])["results"],
        json!([{"ok": {"text": "\"deep\""}}])
    );
}

#[test]
fn an_admission_whose_answer_is_lost_is_asked_again_under_its_key_and_yields_one_child() {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    let child = child(&job, "echo", json!({"text": "x"}));
    let given = child.clone();
    let mut asked = 0;
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "admit_child" => {
                asked += 1;
                let answer = job.of(&call.attempt).admitted(&given);
                // CYFR admitted it the first time; its answer is lost on
                // the way.
                if asked == 1 {
                    Reply::Dropped
                } else {
                    Reply::Ok(answer)
                }
            }
            _ => standard(call, job),
        }),
    );
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    let admits = calls(&service, "admit_child", &job);
    assert_eq!(admits.len(), 2, "{:?}", service.ops());
    // Wire-dependent: the same args, its key among them, both times.
    assert_eq!(admits[0].args, admits[1].args);
    assert_eq!(seen.children.len(), 1, "{:?}", seen.children);
    assert_eq!(seen.children[0]["execution_id"], json!(child.execution_id));
    assert_eq!(results(&service, &job), [json!({"ok": {"text": "\"x\""}})]);
}

// ============================================================================
// An admission that does not run here
// ============================================================================

/// An admission of `child` whose answer `spoil` changes: the guest is
/// answered as a call that failed, the child is given back once by its
/// key, and nothing of it runs.
fn given_back(name: &str, child: Job, spoil: fn(&mut Value)) {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    let given = child.clone();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "admit_child" => {
                let mut answer = job.of(&call.attempt).admitted(&given);
                spoil(&mut answer);
                Reply::Ok(answer)
            }
            "release_child" => Reply::Ok(json!(true)),
            _ => standard(call, job),
        }),
    );
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["type"], "complete", "{name}: {last}");
    // CYFR confirmed the child given back: nothing of it is left.
    assert_eq!(last["clean"], json!(true), "{name}: {last}");
    assert_eq!(
        results(&service, &job),
        [failed(words::DISPATCH_KIND, words::CALL_FAILED)],
        "{name}"
    );
    let admitted = calls(&service, "admit_child", &job);
    let released = calls(&service, "release_child", &job);
    assert_eq!(released.len(), 1, "{name}: {:?}", service.ops());
    // Wire-dependent: a release names the child by its key alone.
    assert_eq!(
        released[0].args,
        json!({"child_key": admitted[0].args["child_key"]}),
        "{name}"
    );
    assert!(seen.children.is_empty(), "{name}: {:?}", seen.children);
    assert!(
        ran_nothing(&service, &child),
        "{name}: nothing of the child runs"
    );
}

/// A child of a parent of its own, which `given_back` admits under its
/// parent: the family a child joins is its admitter's.
fn echo_child() -> Job {
    let parent = probe("in-turn", json!({"ops": []}));
    child(&parent, "echo", json!({"text": "x"}))
}

/// A child whose keys name its attempt with `field` changed to `value`.
fn keys_naming(field: &str, value: Value) -> Job {
    let mut child = echo_child();
    let mut named = json!({
        "athanor_id": child.athanor, "execution_id": child.execution_id,
        "attempt": child.attempt, "fence": 2, "generation": 7, "service": child.service,
    });
    named[field] = value;
    let text = |name: &str| named[name].as_str().expect("a string").to_owned();
    child.keys_attempt = Some(Attempt {
        athanor_id: text("athanor_id"),
        execution_id: text("execution_id"),
        attempt: text("attempt"),
        fence: named["fence"].as_u64().expect("a fence"),
        generation: named["generation"].as_u64().expect("a generation"),
        service: text("service"),
    });
    child
}

#[test]
fn an_admission_whose_keys_do_not_open_is_given_back() {
    given_back("keys", echo_child(), |answer| {
        // Sealed under a key that is not the parent's.
        let keyed = Keyed {
            attempt: Attempt {
                athanor_id: support::ATHANOR.to_owned(),
                execution_id: "exec_test-sealed".to_owned(),
                attempt: "att_test-sealed".to_owned(),
                fence: 2,
                generation: 7,
                service: support::SERVICE.to_owned(),
            },
            keys: Arc::new(AttemptKeys {
                call: support::key(&support::random_key()),
                seal: support::key(&support::random_key()),
            }),
        };
        answer["attempt_keys"] =
            json!(support::sealed_attempt_keys(&support::random_key(), &keyed));
    });
}

#[test]
fn an_admission_whose_keys_name_another_attempt_fence_generation_athanor_execution_or_service_is_given_back()
 {
    let mut another = echo_child();
    let mut other = another.attempt();
    other.attempt = "att_test-another".to_owned();
    another.keys_attempt = Some(other);
    given_back("attempt", another, |_| {});
    given_back("fence", keys_naming("fence", json!(3)), |_| {});
    given_back("generation", keys_naming("generation", json!(8)), |_| {});
    given_back(
        "keys' athanor",
        keys_naming("athanor_id", json!("ath_test-keys")),
        |_| {},
    );
    given_back(
        "keys' execution",
        keys_naming("execution_id", json!("exec_test-keys")),
        |_| {},
    );
    given_back(
        "keys' service",
        keys_naming("service", json!("wrk_keysservice")),
        |_| {},
    );
}

#[test]
fn an_admission_for_another_runner_or_athanor_is_given_back() {
    let mut service = echo_child();
    service.service = "wrk_anotherservice".to_owned();
    given_back("service", service, |_| {});
    let mut boot = echo_child();
    boot.boot = "boot_test-another".to_owned();
    given_back("boot", boot, |_| {});
    let mut member = echo_child();
    member.member = "cyfr@127.0.0.2#boot_test-member".to_owned();
    given_back("member", member, |_| {});
    let mut athanor = echo_child();
    athanor.athanor = "ath_test-another".to_owned();
    given_back("athanor", athanor, |_| {});
}

#[test]
fn an_admission_whose_input_is_not_its_digests_or_no_object_is_given_back() {
    given_back("digest", echo_child(), |answer| {
        answer["input"] = json!(r#"{"other":true}"#);
    });
    // Its digest is the input's own: only its shape is refused.
    let parent = probe("in-turn", json!({"ops": []}));
    given_back("object", parent.child(PROBE, "[1]"), |_| {});
}

#[test]
fn an_admission_whose_answer_names_another_child_is_given_back() {
    // What admits a child is beside the answer, and the relay's service has
    // read that alone: the two are one child's or none.
    given_back("another", echo_child(), |answer| {
        answer["attempt"] = json!("att_another");
    });
}

#[test]
fn an_admission_without_its_keys_or_input_is_given_back() {
    for member in ["attempt_keys", "input", "attempt"] {
        let mut service = Service::start();
        let job = probe(
            "in-turn",
            json!({"ops": [run("echo", &json!({"text": "x"}))]}),
        );
        let child = child(&job, "echo", json!({"text": "x"}));
        let given = child.clone();
        service.assign(
            &job,
            Box::new(move |call, job| match call.op.as_str() {
                "admit_child" => {
                    let mut answer = job.of(&call.attempt).admitted(&given);
                    answer.as_object_mut().expect("an answer").remove(member);
                    Reply::Ok(answer)
                }
                "release_child" => Reply::Ok(json!(true)),
                _ => standard(call, job),
            }),
        );
        let last = Seen::default().last(&service);
        assert_eq!(last["clean"], json!(true), "{member}: {last}");
        assert_eq!(
            results(&service, &job),
            [failed(words::DISPATCH_KIND, words::CALL_FAILED)],
            "{member}"
        );
        assert_eq!(
            calls(&service, "release_child", &job).len(),
            1,
            "{member}: {:?}",
            service.ops()
        );
        assert!(ran_nothing(&service, &child), "{member}");
    }
}

#[test]
fn an_admission_whose_assignment_does_not_read_is_neither_started_nor_given_back() {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    let child = child(&job, "echo", json!({"text": "x"}));
    let given = child.clone();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "admit_child" => {
                let mut answer = job.of(&call.attempt).admitted(&given);
                answer["assignment"] = json!("not.a token");
                Reply::Ok(answer)
            }
            _ => standard(call, job),
        }),
    );
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(
        results(&service, &job),
        [failed(words::DISPATCH_KIND, words::CALL_FAILED)]
    );
    // It names no child to give back: it is left to its parent's close,
    // and the runner holds nothing of it.
    assert!(calls(&service, "release_child", &job).is_empty());
    assert!(seen.children.is_empty(), "{:?}", seen.children);
    assert!(ran_nothing(&service, &child));
    assert_eq!(last["clean"], json!(true), "{last}");
}

/// A parent whose one child CYFR admits with an input that is not its
/// digest's, and whose release CYFR answers as `release` says.
fn released_as(release: fn() -> Reply) -> (Service, Job, Value) {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    let child = child(&job, "echo", json!({"text": "x"}));
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "admit_child" => {
                let mut answer = job.of(&call.attempt).admitted(&child);
                answer["input"] = json!("null");
                Reply::Ok(answer)
            }
            "release_child" => release(),
            _ => standard(call, job),
        }),
    );
    let last = Seen::default().last(&service);
    (service, job, last)
}

#[test]
fn a_release_cyfr_refuses_is_asked_once_and_leaves_the_child_to_its_parents_close() {
    let (service, job, last) = released_as(|| Reply::Error("unavailable", json!({})));
    assert_eq!(calls(&service, "release_child", &job).len(), 1);
    assert_eq!(
        results(&service, &job),
        [failed(words::DISPATCH_KIND, words::CALL_FAILED)]
    );
    // CYFR's answer decides nothing here: nothing of the child is the
    // runner's.
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(true), "{last}");
}

#[test]
fn a_release_whose_answer_is_lost_is_asked_again_and_leaves_the_runner_not_clean() {
    let (service, job, last) = released_as(|| Reply::Dropped);
    assert_eq!(calls(&service, "release_child", &job).len(), 2);
    assert_eq!(
        results(&service, &job),
        [failed(words::DISPATCH_KIND, words::CALL_FAILED)]
    );
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
}

#[test]
fn a_release_answered_past_the_depth_bound_ends_its_parents_run_and_leaves_the_runner_not_clean() {
    let (service, job, last) = released_as(|| {
        Reply::Plain(
            format!(
                r#"{{"v":5,"ok":{}}}"#,
                support::nested(prima::json::MAX_DEPTH)
            )
            .into_bytes(),
        )
    });
    assert_eq!(calls(&service, "release_child", &job).len(), 1);
    assert_eq!(
        calls(&service, "fail", &job)[0].args["outcome"]["error"],
        words::answer_too_deep(Callback::ReleaseChild)
    );
    assert_eq!(last["clean"], json!(false), "{last}");
}

#[test]
fn a_tool_answer_past_the_depth_bound_ends_the_run_asked_once_and_leaves_the_runner_not_clean() {
    // A tool's answer is read as raw text, never as a tree: one nested
    // past the bound a document is read to ends the run in the runner's
    // words, and what CYFR did for the call is not known.
    let deep = format!(
        r#"{{"v":5,"ok":{}}}"#,
        support::nested(prima::json::MAX_DEPTH)
    );
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [tool("entry", "search", &json!({}))]}),
    );
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "tool_call" => Reply::Plain(deep.clone().into_bytes()),
            _ => standard(call, job),
        }),
    );
    let last = service.frame(SOON);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
    assert_eq!(calls(&service, "tool_call", &job).len(), 1);
    assert_eq!(
        calls(&service, "fail", &job)[0].args["outcome"]["error"],
        words::answer_too_deep(Callback::ToolCall)
    );
}

// ============================================================================
// What CYFR refuses
// ============================================================================

#[test]
fn a_child_asks_cyfr_for_the_account_and_need_it_names_and_is_answered_cyfrs_refusal_as_it_is() {
    // CYFR refuses each as host_api.json's `named` connection case.
    let v = support::fixture("host_api.json");
    let named = v["connection_cases"]
        .as_array()
        .expect("the connection cases")
        .iter()
        .find(|case| case["name"] == "named")
        .expect("the named case");
    let answer = named["answer"].as_str().expect("an answer").to_owned();
    let refusal: Value = serde_json::from_str(&answer).expect("JSON");
    let echo = |need: Option<&str>, connection: Option<&str>| {
        let mut op = run("echo", &json!({"text": "x"}));
        if let Some(need) = need {
            op["child"]["need"] = json!(need);
        }
        if let Some(connection) = connection {
            op["child"]["connection"] = json!(connection);
        }
        op
    };
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [echo(Some("api_key"), Some("Work")), echo(None, Some("Home")),
                       echo(None, None)]}),
    );
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "admit_child" => Reply::Plain(answer.clone().into_bytes()),
            _ => standard(call, job),
        }),
    );
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    let denied = refused(
        "connection_not_granted",
        refusal["message"].as_str().expect("a sentence"),
    );
    assert_eq!(results(&service, &job), vec![denied; 3]);
    assert!(seen.children.is_empty());
    // Wire-dependent: each admission's args whole but its child key, the
    // need and connection as named, a connection left out when none is.
    let sent: Vec<Value> = calls(&service, "admit_child", &job)
        .iter()
        .map(|admit| keyed(admit).1)
        .collect();
    let asked = |need: Value, connection: Option<&str>| {
        let mut args = json!({"args": {"text": "x"}, "function": function("echo"),
                              "need": need, "reference": REFERENCE});
        if let Some(connection) = connection {
            args["connection"] = json!(connection);
        }
        args
    };
    assert_eq!(
        sent,
        [
            asked(json!("api_key"), Some("Work")),
            asked(Value::Null, Some("Home")),
            asked(Value::Null, None),
        ]
    );
}

#[test]
fn tool_calls_answer_cyfrs_results_and_refusals_as_they_are() {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [
            tool("entry", "search", &json!({"query": "vector"})),
            tool("entry", "denied", &json!({})),
            tool("entry", "busy", &json!({})),
            tool("entry", "lost", &json!({})),
        ]}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "tool_call" => match call.args["action"].as_str() {
                Some("search") => Reply::Ok(json!({"hits": [{"n": 1}]})),
                Some("denied") => Reply::Error(
                    "guest_error",
                    json!({"type": "tool_denied", "message": "Not granted"}),
                ),
                Some("busy") => Reply::Error("unavailable", json!({})),
                _ => Reply::Dropped,
            },
            _ => standard(call, job),
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    let results = results(&service, &job);
    assert_eq!(answered(&results[0]), json!({"hits": [{"n": 1}]}));
    assert_eq!(
        results[1..],
        [
            refused("tool_denied", "Not granted"),
            failed(words::DISPATCH_KIND, words::CALL_FAILED),
            // A tool call is never asked again: one whose answer is lost
            // may have had its effect.
            uncertain("tool_call"),
        ]
    );
    let tools = calls(&service, "tool_call", &job);
    assert_eq!(tools.len(), 4, "{:?}", service.ops());
    // The body the invocation posted is the shared vector's, byte for byte
    // and in the order the runner writes its members (contracts/vectors/
    // host_api.json, which CYFR's host test answers): the tool's name and
    // action beside its args, which are as the guest gave them.
    let vector = support::fixture("host_api.json")["calls"]
        .as_array()
        .expect("the vector's calls")
        .iter()
        .find(|call| call["callback"] == "tool_call")
        .expect("the tool_call vector")["body"]
        .clone();
    assert_eq!(
        String::from_utf8_lossy(&tools[0].body),
        vector.as_str().expect("the vector's body")
    );
    // The lost answer leaves what the run did unknown.
    assert_eq!(last["clean"], json!(false), "{last}");
}

#[test]
fn a_tool_calls_action_is_sent_beside_its_args_and_an_action_among_them_is_left_to_cyfr() {
    // The runner reads none of a tool's args: an "action" the guest put
    // among them reaches CYFR as given, which refuses it as a second
    // action, and the guest reads CYFR's type and sentence as they are.
    let second = "An operation's arguments name no action: its name does.";
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [tool("entry", "search", &json!({"action": "create", "q": 1}))]}),
    );
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "tool_call" if call.args["args"].get("action").is_some() => Reply::Error(
                "guest_error",
                json!({"type": "invalid_argument", "message": second}),
            ),
            "tool_call" => Reply::Ok(json!({"hits": []})),
            _ => standard(call, job),
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(
        results(&service, &job),
        [refused("invalid_argument", second)]
    );
    let tools = calls(&service, "tool_call", &job);
    assert_eq!(
        tools[0].args,
        json!({"action": "search", "args": {"action": "create", "q": 1}, "name": "entry"})
    );
}

#[test]
fn a_tool_call_its_guest_drops_whose_answer_comes_after_its_run_leaves_the_runner_not_clean() {
    let mut service = Service::start();
    let job = probe(
        "dropping",
        json!({"ops": [tool("entry", "work", &json!({}))], "after": 100,
               "then": [tool("entry", "after", &json!({}))]}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "tool_call" if call.args["action"] == "work" => {
                Reply::Later(Duration::from_secs(3), json!(true))
            }
            "tool_call" => Reply::Ok(json!(true)),
            _ => standard(call, job),
        }),
    );
    let last = Seen::default().last(&service);
    // The dropped call was out: it may have had its effect, and its answer
    // came after the run closed.
    support::eventually(|| service.ops().iter().any(|op| op == "answered:tool_call"));
    let posted = service.ops();
    let at = |op: &str| posted.iter().position(|posted| posted == op);
    assert!(
        at("complete") < at("answered:tool_call"),
        "the answer came before the close: {posted:?}"
    );
    assert_eq!(
        output(&service, &job)["results"],
        json!([{"ok": {"text": "true"}}])
    );
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
}

#[test]
fn each_child_and_tool_call_is_an_event_under_the_run_that_made_it_whatever_it_answered() {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [
            run("echo", &json!({"text": "x"})),
            run("echo", &json!({"text": "x"})),
            tool("entry", "search", &json!({})),
            tool("entry", "denied", &json!({})),
            tool("mcp:github", "list", &json!({})),
        ]}),
    );
    // CYFR admits the first child and refuses the second.
    let mut admissions = VecDeque::from([Some(child(&job, "echo", json!({"text": "x"}))), None]);
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "admit_child" => match admissions.pop_front().flatten() {
                Some(child) => Reply::Ok(job.of(&call.attempt).admitted(&child)),
                None => Reply::Error(
                    "guest_error",
                    json!({"type": "tool_denied", "message": "Denied by edge_only"}),
                ),
            },
            "tool_call" => match call.args["action"].as_str() {
                Some("denied") => Reply::Error(
                    "guest_error",
                    json!({"type": "tool_denied", "message": "Not granted"}),
                ),
                _ => Reply::Ok(json!({"hits": []})),
            },
            _ => standard(call, job),
        }),
    );
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(
        results(&service, &job)[1],
        refused("tool_denied", "Denied by edge_only")
    );
    // Each call's end is an event under the execution that made it,
    // whatever it answered.
    let event = |name: &str| {
        (
            name.to_owned(),
            json!({"parent_execution_id": job.execution_id}),
        )
    };
    assert_eq!(
        seen.invoked(),
        [
            event("invoke.run"),
            event("invoke.run"),
            event("invoke.tool"),
            event("invoke.tool"),
            event("invoke.tool"),
        ]
    );
    for event in seen
        .events
        .iter()
        .filter(|event| ended(event, "invoke.run") || ended(event, "invoke.tool"))
    {
        assert!(event["measurements"]["duration_ms"].is_u64(), "{event}");
    }
}

// ============================================================================
// What the runner refuses before CYFR is asked
// ============================================================================

#[test]
fn whatever_args_the_runner_sends_cyfr_reads() {
    // At each bound the call reaches CYFR, whose own reader takes its body.
    // One past it, which that reader would take for no call at all, the guest
    // is told so and nobody is asked.
    let deep = |levels: usize| format!(r#"{{"a":{}}}"#, support::nested(levels - 1));
    let many = |values: usize| format!(r#"{{"a":[{}]}}"#, vec!["0"; values - 2].join(","));
    let job = probe(
        "in-turn",
        json!({"ops": [
            tool_text("entry", "search", &deep(MAX_ARGUMENT_DEPTH)),
            tool_text("entry", "search", &deep(MAX_ARGUMENT_DEPTH + 1)),
            run_text(REFERENCE, &deep(MAX_ARGUMENT_DEPTH + 1)),
            tool_text("entry", "search", &many(MAX_ARGUMENT_VALUES)),
            tool_text("entry", "search", &many(MAX_ARGUMENT_VALUES + 1)),
            run_text(REFERENCE, &many(MAX_ARGUMENT_VALUES + 1)),
        ]}),
    );
    let mut service = Service::start();
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "tool_call" => Reply::Ok(json!(true)),
            _ => standard(call, job),
        }),
    );
    let last = service.frame(SOON);
    assert_eq!(last["clean"], json!(true), "{last}");
    let too_deep = refused(words::INVALID_KIND, &words::request_too_deep());
    let too_many = refused(words::INVALID_KIND, &words::request_too_many());
    let done = json!({"ok": {"text": "true"}});
    assert_eq!(
        results(&service, &job),
        [
            done.clone(),
            too_deep.clone(),
            too_deep,
            done,
            too_many.clone(),
            too_many
        ]
    );
    let sent = calls(&service, "tool_call", &job);
    assert_eq!(sent.len(), 2);
    for call in sent {
        let args = call.args.as_object().expect("the args");
        let body = cyfr_runner::wire::request_body("tool_call", args);
        let read = envelope::read_request(body.as_bytes());
        assert_eq!(read.map(|(op, _)| op).as_deref(), Ok("tool_call"));
    }
}

#[test]
fn args_that_do_not_read_or_a_child_naming_no_reagent_are_refused_and_reach_nobody() {
    let bound = 10_000;
    let deep = support::nested(MAX_ARGUMENT_DEPTH + 1);
    assert!(
        deep.len() <= bound,
        "the deep args are within the size bound"
    );
    let large = format!(r#"{{"a":"{}"}}"#, "x".repeat(bound - 7));
    assert_eq!(large.len(), bound + 1);
    let longest = prima::json::MAX_INTEGER_CHARS;
    let integer = |digits: usize| format!(r#"{{"n":{}}}"#, "9".repeat(digits));
    let job = Job::new(
        PROBE,
        &call(
            &function("in-turn"),
            json!({"ops": [
                run_text(REFERENCE, "not json"),
                run_text(REFERENCE, "[1]"),
                run_text(REFERENCE, &deep),
                run_text(REFERENCE, &large),
                run_text(REFERENCE, &integer(longest + 1)),
                run_text("", "{}"),
                tool_text("entry", "search", "not json"),
                tool_text("entry", "search", "[1]"),
                tool_text("entry", "search", &deep),
                tool_text("entry", "search", &large),
                tool_text("entry", "search", &integer(longest + 1)),
                // CYFR reads an integer of at most `max_integer_chars`
                // characters (`contracts/vectors/wire_json.json`): this one
                // reaches it whole.
                tool_text("entry", "search", &integer(longest)),
            ]}),
        ),
    )
    .bound(json!({"max_request_size": bound}));
    let mut service = Service::start();
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "tool_call" => Reply::Ok(json!(true)),
            _ => standard(call, job),
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    let not_json = refused(words::INVALID_KIND, &words::not_json("args"));
    let not_object = refused(words::INVALID_KIND, &words::not_object("args"));
    let too_deep = refused(words::INVALID_KIND, &words::request_too_deep());
    let too_large = refused(words::TOO_LARGE_KIND, words::INVOKE_TOO_LARGE);
    let refusals = [
        not_json.clone(),
        not_object.clone(),
        too_deep.clone(),
        too_large.clone(),
        not_json.clone(),
    ];
    let mut expected: Vec<Value> = refusals.to_vec();
    expected.push(refused(words::INVALID_KIND, words::NO_REFERENCE));
    expected.extend(refusals);
    expected.push(json!({"ok": {"text": "true"}}));
    assert_eq!(results(&service, &job), expected);
    // Only the tool call within every bound reached CYFR, its integer whole.
    assert_eq!(
        service.ops(),
        ["attach", "fetch_artifact", "tool_call", "complete"]
    );
    assert_eq!(
        calls(&service, "tool_call", &job)[0].args["args"]["n"].to_string(),
        "9".repeat(longest)
    );
}

#[test]
fn args_of_exactly_the_nodes_max_request_size_are_sent_and_one_byte_more_refused() {
    let bound = 64;
    let padded = |bytes: usize| format!(r#"{{"pad":"{}"}}"#, "a".repeat(bytes - 10));
    assert_eq!(padded(bound).len(), bound);
    let job = Job::new(
        PROBE,
        &call(
            &function("in-turn"),
            json!({"ops": [
                tool_text("entry", "search", &padded(bound)),
                tool_text("entry", "search", &padded(bound + 1)),
                run_text(REFERENCE, &padded(bound)),
                run_text(REFERENCE, &padded(bound + 1)),
            ]}),
        ),
    )
    .bound(json!({"max_request_size": bound}));
    let mut service = Service::start();
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "tool_call" => Reply::Ok(json!({"hits": []})),
            "admit_child" => Reply::Error(
                "guest_error",
                json!({"type": "tool_denied", "message": "Not granted"}),
            ),
            _ => standard(call, job),
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    let too_large = refused(words::TOO_LARGE_KIND, words::INVOKE_TOO_LARGE);
    assert_eq!(
        results(&service, &job),
        [
            json!({"ok": {"text": r#"{"hits":[]}"#}}),
            too_large.clone(),
            refused("tool_denied", "Not granted"),
            too_large,
        ]
    );
    assert_eq!(calls(&service, "tool_call", &job).len(), 1);
    assert_eq!(calls(&service, "admit_child", &job).len(), 1);
}

/// The largest run of `A`s, as the args `{"a":"AAA…"}`, that `op`'s call
/// made of `call` carries within the host's bound on a call's body.
fn largest_args(op: Callback, call: impl Fn(Value) -> cyfr_runner::wire::Json) -> usize {
    let sealed = |length: usize| {
        let args = cyfr_runner::imports::object([("a", Value::String("A".repeat(length)))]);
        cyfr_runner::host::sealed_len(op, &call(args))
    };
    let (mut low, mut high) = (0, prima::locus::envelope::MAX_BODY_BYTES);
    while low < high {
        let middle = (low + high).div_ceil(2);
        if sealed(middle) <= prima::locus::envelope::MAX_BODY_BYTES {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    low
}

#[test]
fn args_on_each_side_of_one_host_calls_room_are_sent_or_refused_at_the_import() {
    // Whatever the node's max_request_size says, a child's or a tool's
    // call is at most one host call's body: the largest args that seal
    // within it are sent, one byte more refused before anything is posted.
    let tool_fits = largest_args(Callback::ToolCall, |args| {
        cyfr_runner::imports::args([
            ("action", json!("search")),
            ("args", args),
            ("name", json!("entry")),
        ])
    });
    let child_fits = largest_args(Callback::AdmitChild, |args| {
        cyfr_runner::imports::args([
            ("args", args),
            // A child key's length: 18 bytes in unpadded base64url.
            ("child_key", json!("k".repeat(24))),
            ("function", json!(function("echo"))),
            ("need", Value::Null),
            ("reference", json!(REFERENCE)),
        ])
    });
    let text = |length: usize| format!(r#"{{"a":"{}"}}"#, "A".repeat(length));
    let too_large = refused(words::TOO_LARGE_KIND, words::INVOKE_TOO_LARGE);
    // Each on a run of its own: the call document holds the args of both
    // its calls while it runs, and one call at the bound holds most of
    // what the run's posts may reserve.
    let sides: [(&str, Value, Value, Value); 2] = [
        (
            "tool_call",
            tool_text("entry", "search", &text(tool_fits)),
            tool_text("entry", "search", &text(tool_fits + 1)),
            json!({"ok": {"text": "true"}}),
        ),
        (
            "admit_child",
            run_text(REFERENCE, &text(child_fits)),
            run_text(REFERENCE, &text(child_fits + 1)),
            refused("tool_denied", "Not granted"),
        ),
    ];
    for (op, fits, past, answer) in sides {
        let job = Job::new(
            PROBE,
            &call(&function("in-turn"), json!({"ops": [fits, past]})),
        )
        .bound(json!({"max_request_size": 10_485_760}));
        let mut service = Service::start();
        service.assign(
            &job,
            Box::new(|call, job| match call.op.as_str() {
                "tool_call" => Reply::Ok(json!(true)),
                "admit_child" => Reply::Error(
                    "guest_error",
                    json!({"type": "tool_denied", "message": "Not granted"}),
                ),
                _ => standard(call, job),
            }),
        );
        let last = Seen::default().last(&service);
        assert_eq!(last["type"], "complete", "{op}: {last}");
        assert_eq!(results(&service, &job), [answer, too_large.clone()], "{op}");
        assert_eq!(calls(&service, op, &job).len(), 1, "{op}");
    }
    eprintln!(
        "one host call carries {tool_fits} bytes of a tool's args, {child_fits} of a child's"
    );
    for fits in [tool_fits, child_fits] {
        assert!((760 * 1024..=768 * 1024).contains(&fits), "{fits}");
    }
}

// ============================================================================
// A child stopped
// ============================================================================

#[test]
fn a_call_its_guest_drops_stops_its_child_which_closes_abandoned_before_its_parent_closes() {
    let mut service = Service::start();
    let job = probe(
        "dropping",
        json!({"ops": [run("spin", &json!({}))], "after": 3_000, "then": []}),
    );
    let child = child(&job, "spin", json!({}));
    service.assign(&job, admitting(vec![child.clone()]));
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
    assert_eq!(seen.children.len(), 1, "the child started before its drop");
    let fail = calls(&service, "fail", &child);
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    assert_eq!(fail[0].args["outcome"]["abandoned"], json!(true));
    assert_eq!(fail[0].args["outcome"]["error"], words::CANCELLED);
    // The parent's run goes on past the drop, and its close waits for the
    // child's.
    assert_eq!(output(&service, &job)["results"], json!([]));
    let posted = service.ops();
    let at = |op: &str, job: &Job| {
        service
            .calls
            .lock()
            .expect("the calls")
            .iter()
            .position(|call| call.op == op && call.attempt == job.attempt)
            .expect("a close")
    };
    assert!(
        at("fail", &child) < at("complete", &job),
        "the parent closed before its child: {posted:?}"
    );
}

#[test]
fn a_child_is_over_with_the_time_of_its_parent_and_failed_for_that() {
    let mut service = Service::start();
    let mut job = probe("in-turn", json!({"ops": [run("spin", &json!({}))]}));
    job.timeout_ms = 8_000;
    let mut child = child(&job, "spin", json!({}));
    child.timeout_ms = 120_000;
    // A budget counts its reagent's fetch and compile, which a loaded host
    // can stretch past the parent's: the runner keeps the probe's compile
    // from a run before, so the parent's budget is its run's alone and
    // ends while its child runs.
    let warm = job
        .child(PROBE, &call(&function("echo"), json!({"text": ""})))
        .bound(json!({}));
    service.assign(&warm, admitting(vec![child.clone()]));
    assert_eq!(service.frame(SOON)["clean"], json!(true));
    support::assign_next(&mut service, &warm, &job);
    let stopped = waited(Duration::from_secs(40), || {
        calls(&service, "fail", &child).first().cloned()
    });
    assert!(
        stopped.is_some(),
        "the child ran on past its parent: {:?}",
        service.ops()
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
    assert_eq!(
        calls(&service, "fail", &job)[0].args["outcome"]["error"],
        words::timeout(Over::Own, 8_000)
    );
    // Neither asked for anything, so nothing is in doubt of either.
    assert_eq!(
        calls(&service, "fail", &job)[0].args["outcome"]["abandoned"],
        json!(false)
    );
    let fail = calls(&service, "fail", &child);
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    let outcome = &fail[0].args["outcome"];
    assert_eq!(outcome["abandoned"], json!(false));
    assert_eq!(outcome["error"], words::timeout(Over::Caller, 120_000));
}

#[test]
fn a_parent_stands_still_while_its_child_waits_for_their_person() {
    // Both have two seconds of their own, and their person takes three.
    let ask = json!({"ops": [{"ask": {"action": "send_it", "summary": "Send it",
                                      "operation": "{}"}}]});
    let mut service = Service::start();
    let mut job = probe("in-turn", json!({"ops": [run("in-turn", &ask)]}));
    job.timeout_ms = 2_000;
    let mut child = child(&job, "in-turn", ask);
    child.timeout_ms = 2_000;
    let warm = job
        .child(PROBE, &call(&function("echo"), json!({"text": ""})))
        .bound(json!({}));
    let mut admitted = admitting(vec![child.clone()]);
    service.assign(
        &warm,
        Box::new(move |call, job| match call.op.as_str() {
            "question_ask" => Reply::Ok(json!({"pending": true})),
            "question_wait" => Reply::Later(Duration::from_secs(3), json!({"answer": "allowed"})),
            _ => admitted(call, job),
        }),
    );
    assert_eq!(service.frame(SOON)["clean"], json!(true));
    support::assign_next(&mut service, &warm, &job);
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(true), "{last}");
    for of in [&child, &job] {
        assert_eq!(
            calls(&service, "complete", of).len(),
            1,
            "{:?}",
            service.ops()
        );
    }
}

/// Has `job` run once its probe's compile is kept, where each question is
/// answered yes after `answered`, and answers its last line.
fn asks_for_a_while(
    service: &mut Service,
    job: &Job,
    child: Option<&Job>,
    answered: Duration,
) -> Value {
    let warm = job
        .child(PROBE, &call(&function("echo"), json!({"text": ""})))
        .bound(json!({}));
    let mut admitted = admitting(child.into_iter().cloned().collect());
    service.assign(
        &warm,
        Box::new(move |call, job| match call.op.as_str() {
            "question_ask" => Reply::Ok(json!({"pending": true})),
            "question_wait" => Reply::Later(answered, json!({"answer": "allowed"})),
            _ => admitted(call, job),
        }),
    );
    assert_eq!(service.frame(SOON)["clean"], json!(true));
    support::assign_next(service, &warm, job);
    Seen::default().last(service)
}

fn sends_it() -> Value {
    json!({"ask": {"action": "send_it", "summary": "Send it", "operation": "{}"}})
}

#[test]
fn a_deadline_that_a_reagent_sets_itself_does_not_give_up_on_a_person() {
    // It gives its child a second and a half, and their person takes three.
    let ask = json!({"ops": [sends_it()]});
    let mut service = Service::start();
    let job = probe(
        "dropping",
        json!({"ops": [run("in-turn", &ask)], "after": 1_500, "then": []}),
    );
    let child = child(&job, "in-turn", ask);
    let last = asks_for_a_while(&mut service, &job, Some(&child), Duration::from_secs(3));
    assert_eq!(last["clean"], json!(true), "{last}");
    assert!(
        calls(&service, "fail", &child).is_empty(),
        "{:?}",
        service.ops()
    );
    assert_eq!(calls(&service, "complete", &child).len(), 1);
    assert_eq!(calls(&service, "complete", &job).len(), 1);
}

#[test]
fn a_guest_measures_and_sleeps_by_its_runs_own_time() {
    // It sleeps for a second beside a question that waits for three: by its own
    // clock no more than that second went by, all of which it slept.
    let mut service = Service::start();
    let ops = json!({"ops": [sends_it(), {"sleep": 1_000}]});
    let job = probe("together", ops);
    asks_for_a_while(&mut service, &job, None, Duration::from_secs(3));
    let millis = output(&service, &job)["millis"].as_u64().expect("its time");
    assert!((1_000..2_500).contains(&millis), "{millis}");
    // One that is longer than its own time is not cut short: the run is over
    // first, once that time is.
    let mut service = Service::start();
    let ops = json!({"ops": [sends_it(), {"sleep": 60_000}]});
    let mut job =
        Job::new(PROBE, &call(&function("together"), ops)).bound(json!({"timeout": "2s"}));
    job.timeout_ms = 2_000;
    asks_for_a_while(&mut service, &job, None, Duration::from_secs(3));
    let fail = calls(&service, "fail", &job);
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    let error = words::timeout(Over::Own, 2_000);
    assert_eq!(fail[0].args["outcome"]["error"], error);
}

#[test]
fn a_child_out_of_time_is_told_to_its_parent_as_it_is_closed() {
    // One that only computes failed, and its parent is told so in its
    // sentence; one that leaves a write unanswered is uncertain to both.
    let write = json!({"ops": [{"write": ["notes/a.txt", "aGVsbG8="]}]});
    for (function, args, unknown) in [("spin", json!({}), false), ("in-turn", write, true)] {
        let mut service = Service::start();
        let mut job = probe("in-turn", json!({"ops": [run(function, &args)]}));
        job.timeout_ms = 60_000;
        let mut child = child(&job, function, args);
        child.timeout_ms = 3_000;
        let mut admitted = admitting(vec![child.clone()]);
        let warm = job
            .child(PROBE, &call(&self::function("echo"), json!({"text": ""})))
            .bound(json!({}));
        service.assign(
            &warm,
            Box::new(move |call, job| match call.op.as_str() {
                "storage" => Reply::Silent,
                _ => admitted(call, job),
            }),
        );
        assert_eq!(service.frame(SOON)["clean"], json!(true), "{function}");
        support::assign_next(&mut service, &warm, &job);
        let last = Seen::default().last(&service);
        assert_eq!(last["type"], "complete", "{function}: {last}");
        let closed = calls(&service, "fail", &child);
        assert_eq!(closed.len(), 1, "{function}: {:?}", service.ops());
        let outcome = &closed[0].args["outcome"];
        assert_eq!(
            outcome["error"],
            words::timeout(Over::Own, 3_000),
            "{function}"
        );
        assert_eq!(outcome["abandoned"], json!(unknown), "{function}");
        let told =
            calls(&service, "complete", &job)[0].args["outcome"]["output"]["results"][0].clone();
        let expected = if unknown {
            uncertain("admit_child")
        } else {
            failed("child_failed", &words::timeout(Over::Own, 3_000))
        };
        assert_eq!(told, expected, "{function}");
    }
}

#[test]
fn what_a_child_leaves_in_doubt_is_in_doubt_of_its_parent() {
    // The child's write is lost, or answered, and it returns either way: its
    // own close names the write, and the parent then runs out of its time.
    for lost in [true, false] {
        let mut service = Service::start();
        let writes = json!({"ops": [{"write": ["notes/a.txt", "aGVsbG8="]}]});
        let ops = json!({"ops": [run("in-turn", &writes), {"sleep": 60_000}]});
        let mut job = probe("in-turn", ops);
        job.timeout_ms = 4_000;
        let child = child(&job, "in-turn", writes);
        let mut admitted = admitting(vec![child.clone()]);
        let warm = job
            .child(PROBE, &call(&function("echo"), json!({"text": ""})))
            .bound(json!({}));
        service.assign(
            &warm,
            Box::new(move |call, job| match call.op.as_str() {
                "storage" if lost => Reply::Dropped,
                "storage" => Reply::Ok(json!({"path": "notes/a.txt", "written": true, "size": 5})),
                _ => admitted(call, job),
            }),
        );
        assert_eq!(service.frame(SOON)["clean"], json!(true), "{lost}");
        support::assign_next(&mut service, &warm, &job);
        let last = Seen::default().last(&service);
        assert_eq!(last["type"], "complete", "{lost}: {last}");
        let closed = calls(&service, "complete", &child);
        assert_eq!(closed.len(), 1, "{lost}: {:?}", service.ops());
        let named = closed[0].args["outcome"]["uncertain"]
            .as_array()
            .map(Vec::len);
        assert_eq!(named, Some(usize::from(lost)));
        let fail = calls(&service, "fail", &job);
        assert_eq!(fail.len(), 1, "{lost}: {:?}", service.ops());
        let outcome = &fail[0].args["outcome"];
        assert_eq!(outcome["error"], words::timeout(Over::Own, 4_000), "{lost}");
        assert_eq!(outcome["uncertain"], json!([]), "{lost}");
        assert_eq!(outcome["abandoned"], json!(lost));
    }
}

#[test]
fn a_renewal_answered_lost_for_a_child_stops_it_and_its_children_and_its_parent_runs_on() {
    // The one case here that waits a whole lease tick (60 s): no setting
    // exists to shorten it. CYFR answers the middle child's renewal `lost`
    // and every other attempt's with a lease: that child's run stops, and
    // its own child with it, each closing abandoned; the root is answered
    // a call that did not succeed, makes its next call and completes.
    let mut service = Service::start();
    let inner = json!({"ops": [{"sleep": 110_000}]});
    let middle_ops = json!({"ops": [run("in-turn", &inner)]});
    // Each on a node whose timeout outlasts a lease tick, since a sleep
    // waits at most its node's timeout.
    let node = json!({"timeout": "2m"});
    let mut job = probe(
        "in-turn",
        json!({"ops": [run("in-turn", &middle_ops), {"sleep": 1}]}),
    )
    .bound(node.clone());
    job.timeout_ms = 120_000;
    let mut middle = child(&job, "in-turn", middle_ops).bound(node.clone());
    middle.timeout_ms = 120_000;
    let mut grandchild = child(&job, "in-turn", inner).bound(node);
    grandchild.timeout_ms = 120_000;
    let lost = middle.attempt.clone();
    let mut admit = admitting(vec![middle.clone(), grandchild.clone()]);
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "renew" if call.args["attempts"] == json!([lost]) => {
                let mut renewals = serde_json::Map::new();
                renewals.insert(lost.clone(), json!("lost"));
                Reply::Ok(Value::Object(renewals))
            }
            _ => admit(call, job),
        }),
    );
    let completed = waited(Duration::from_secs(100), || {
        calls(&service, "complete", &job).first().cloned()
    });
    assert!(
        completed.is_some(),
        "the root did not complete: {:?}",
        service.ops()
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
    for (stopped, sentence) in [
        (&middle, words::LEASE_LOST),
        (&grandchild, words::CANCELLED),
    ] {
        let fail = calls(&service, "fail", stopped);
        assert_eq!(fail.len(), 1, "{:?}", service.ops());
        assert_eq!(fail[0].args["outcome"]["abandoned"], json!(true));
        assert_eq!(fail[0].args["outcome"]["error"], sentence);
    }
    assert!(!calls(&service, "renew", &job).is_empty());
    assert!(calls(&service, "fail", &job).is_empty());
    let results = results(&service, &job);
    assert!(results[0].get("err").is_some(), "{results:?}");
    assert_eq!(results[1], json!({"ok": "nothing"}));
}

#[test]
fn a_fetch_waits_for_its_connections_places_before_its_pin_is_asked_for() {
    // Two children ask for four addresses each over https at once, and the
    // runner has places for six. Each answer takes longer than a pin is good
    // for here, so the last two are made only if their pins were asked for
    // once they had their places.
    const GOOD_FOR: Duration = Duration::from_millis(700);
    const TAKES: Duration = Duration::from_millis(1_500);
    let get = |at: usize| {
        json!({"fetch": {"method": "get", "url": format!("https://n{at}.example.test/"),
            "headers": [], "body": "", "fill": 0, "end": true}})
    };
    let fetching = |from: usize| json!({"ops": (from..from + 4).map(get).collect::<Vec<_>>()});
    let ops: Vec<Value> = [0, 4].map(|at| run("together", &fetching(at))).into();
    let job = probe("together", json!({"ops": ops}));
    let children: Vec<Job> = [0, 4]
        .map(|at| child(&job, "together", fetching(at)))
        .into();
    let given = Arc::new(Mutex::new(Vec::<Instant>::new()));
    let (pins, began) = (given.clone(), Instant::now());
    let mut admitted = admitting(children.clone());
    let mut service = Service::start();
    service.assign_fetching(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "egress_pin" => {
                let url = call.args["url"].as_str().expect("a url");
                let host = &url["https://".len()..url.len() - 1];
                let mut given = given.lock().expect("the pins");
                given.push(Instant::now());
                pin(&format!("pin_{}", given.len() - 1), "https", host)
            }
            _ => admitted(call, job),
        }),
        Box::new(move |fetch, _job| {
            let id = fetch["pin"].as_str().expect("a pin");
            let at: usize = id["pin_".len()..].parse().expect("its number");
            if pins.lock().expect("the pins")[at].elapsed() > GOOD_FOR {
                return vec![Upstream::End(Some("pin_denied"))];
            }
            vec![
                Upstream::Head(200, vec![], b"ok".to_vec()),
                Upstream::Later(TAKES),
                Upstream::End(None),
            ]
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    assert!(began.elapsed() >= 2 * TAKES, "{:?}", began.elapsed());
    let fetched: Vec<Value> = results(&service, &job)
        .iter()
        .flat_map(|child| answered(child)["results"].as_array().expect("four").clone())
        .collect();
    assert_eq!(fetched.len(), 8, "{fetched:?}");
    for one in &fetched {
        assert_eq!(one["ok"]["fetched"]["status"], json!(200), "{fetched:?}");
    }
    assert_eq!(service.calls_of("egress_pin").len(), 8);
}

#[test]
fn a_run_past_its_budget_says_that_a_request_waited_for_a_connection() {
    // Two children keep three answers over https open each, which is all the
    // runner has places for, and one of them asks for one more. A third asks
    // for nothing and only computes, past a budget of its own.
    let get = |at: usize| {
        json!({"fetch": {"method": "get", "url": format!("https://n{at}.example.test/"),
            "headers": [], "body": "", "fill": 0, "end": true}})
    };
    let asks = [(0..3), (3..7)].map(|all| json!({"ops": all.map(get).collect::<Vec<_>>()}));
    let mut ops: Vec<Value> = asks.iter().map(|ops| run("together", ops)).collect();
    ops.push(run("spin", &json!({})));
    let mut job = probe("together", json!({"ops": ops}));
    job.timeout_ms = 12_000;
    let mut computes = child(&job, "spin", json!({}));
    computes.timeout_ms = 6_000;
    let mut children = asks.map(|ops| child(&job, "together", ops)).to_vec();
    children.push(computes.clone());
    let mut admitted = admitting(children);
    let mut service = Service::start();
    // The runner keeps the probe's compile from a run before, so that the
    // budget is its run's alone, however loaded the host.
    let warm = job
        .child(PROBE, &call(&function("echo"), json!({"text": ""})))
        .bound(json!({}));
    service.assign_fetching(
        &warm,
        Box::new(move |call, job| match call.op.as_str() {
            "egress_pin" => {
                let url = call.args["url"].as_str().expect("a url");
                pin("pin_1", "https", &url["https://".len()..url.len() - 1])
            }
            _ => admitted(call, job),
        }),
        // Its head, and its end never.
        Box::new(|_fetch, _job| vec![Upstream::Head(200, vec![], b"some".to_vec())]),
    );
    assert_eq!(service.frame(SOON)["clean"], json!(true));
    support::assign_next(&mut service, &warm, &job);
    let last = Seen::default().last(&service);
    assert_eq!(last["execution_id"], json!(job.execution_id), "{last}");
    assert_eq!(service.calls_of("egress_pin").len(), 6);
    let told = |job: &Job| calls(&service, "fail", job)[0].args["outcome"]["error"].clone();
    // The one that called the one that waits is told, and its sibling is not.
    assert_eq!(
        told(&job),
        json!(words::unconnected(&words::timeout(Over::Own, 12_000)))
    );
    assert_eq!(told(&computes), json!(words::timeout(Over::Own, 6_000)));
}

#[test]
fn a_cancelled_child_with_a_fetch_outstanding_closes_abandoned_and_its_sibling_completes() {
    let mut service = Service::start();
    let fetching = json!({"ops": [{"fetch": {"method": "get",
        "url": "https://api.example.test/slow", "headers": [], "body": "", "fill": 0,
        "end": true}}]});
    let job = probe(
        "together",
        json!({"ops": [run("in-turn", &fetching), run("echo", &json!({"text": "sibling"}))]}),
    );
    let fetcher = child(&job, "in-turn", fetching);
    let sibling = child(&job, "echo", json!({"text": "sibling"}));
    let piece = 64 * 1024;
    let (fetched_tx, fetched) = std::sync::mpsc::channel::<()>();
    let fetched_tx = Mutex::new(fetched_tx);
    let mut admitted = admitting(vec![fetcher.clone(), sibling.clone()]);
    service.assign_fetching(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "egress_pin" => pin("pin_1", "https", "api.example.test"),
            _ => admitted(call, job),
        }),
        Box::new(move |_fetch, _job| {
            let _ = fetched_tx.lock().expect("the signal").send(());
            // Part of the answer, and its end never: the fetch stays open.
            vec![Upstream::Head(200, Vec::new(), vec![b'a'; piece])]
        }),
    );
    fetched.recv_timeout(SOON).expect("the child's fetch");
    // A cancel naming the root is ignored; one naming the child stops it.
    service.send_line(&cancel_line(&job));
    service.send_line(&job.cancel(&fetcher));
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["execution_id"], json!(job.execution_id));
    assert_eq!(last["clean"], json!(false), "{last}");
    let fail = calls(&service, "fail", &fetcher);
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    assert_eq!(fail[0].args["outcome"]["abandoned"], json!(true));
    assert_eq!(fail[0].args["outcome"]["error"], words::CANCELLED);
    // The cancel fenced it: CYFR refused its close, which ends nothing,
    // and its parent is answered that its effect is not known.
    assert_eq!(
        results(&service, &job),
        [
            uncertain("admit_child"),
            json!({"ok": {"text": "\"sibling\""}})
        ]
    );
    // The fetch is the relay's until its end, and what it received is
    // granted back as the runner drains it.
    support::eventually(|| {
        service
            .frames_of("credit")
            .iter()
            .map(|frame| frame["bytes"].as_u64().expect("bytes"))
            .sum::<u64>()
            == piece as u64
    });
    // Nothing of the subtree is used again: its runner takes no other.
    let next = job.child(PROBE, &call(&function("echo"), json!({"text": "next"})));
    job.family.lock().expect("the family").push(next.clone());
    service.send_line(&control::encode(&next.assign()).expect("an assign"));
    assert_eq!(service.exit(SOON).code(), Some(1));
    let said: Vec<Value> = service
        .rest(Duration::from_secs(5))
        .into_iter()
        .filter(|line| line["type"] != "event")
        .collect();
    assert_eq!(
        said,
        [json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": []})],
        "the runner refused the next subtree in its exit"
    );
    assert!(calls(&service, "attach", &next).is_empty());
    assert!(
        service
            .errors()
            .contains("after a subtree completed not clean")
    );
    // The guest was told only the operation it asked; CYFR's sentence for
    // the stopped child is the runner's log's, once for the attempt.
    let log = service.errors();
    let stopped: Vec<&str> = log
        .lines()
        .filter(|line| line.contains("'s child was stopped"))
        .collect();
    assert_eq!(
        stopped,
        [format!(
            "cyfr-runner: {}'s child was stopped, its effect not known: {}",
            job.execution_id,
            words::CANCELLED
        )],
        "{log}"
    );
}

#[test]
fn a_cancel_naming_the_root_or_no_child_of_the_subtree_is_ignored_and_it_completes_clean() {
    let mut service = Service::start();
    let root = probe("echo", json!({"text": "n"}));
    let go = Arc::new(Mutex::new(false));
    let held = go.clone();
    service.assign(
        &root,
        Box::new(move |call, job| match call.op.as_str() {
            // The root's bytes are held until both cancels are sent: the
            // subtree runs as they arrive.
            "fetch_artifact" => {
                let held = held.clone();
                Reply::When(
                    Box::new(move || *held.lock().expect("go")),
                    Value::String(prima::b64::encode(&job.reagent)),
                )
            }
            _ => standard(call, job),
        }),
    );
    support::eventually(|| !service.calls_of("fetch_artifact").is_empty());
    let elsewhere = "exec_test-elsewhere";
    for execution_id in [elsewhere, root.execution_id.as_str()] {
        let cancel = control::Message::CancelChild {
            execution_id: execution_id.to_owned(),
        };
        service.send_line(&control::encode(&cancel).expect("a cancel_child frame"));
    }
    *go.lock().expect("go") = true;
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": root.execution_id, "clean": true})
    );
    assert_eq!(output(&service, &root), json!("n"));
    assert_eq!(service.exit_after_close(SOON).code(), Some(0));
    // The root's cancel was read while the subtree ran, so the one before
    // it on the channel was too.
    let log = service.errors();
    assert!(
        log.contains(&format!(
            "cancel_child names the subtree's root {}; ignored",
            root.execution_id
        )),
        "{log}"
    );
    assert!(
        log.contains(&format!(
            "cancel_child names no child here ({elsewhere}); ignored"
        )),
        "{log}"
    );
}

#[test]
fn a_cancelled_childs_close_cyfr_refuses_as_lost_ends_nothing() {
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [run("spin", &json!({}))]}));
    let child = child(&job, "spin", json!({}));
    service.assign(&job, admitting(vec![child.clone()]));
    let mut seen = Seen::default();
    // It is at work: one that is cancelled before that has done nothing.
    seen.until(&service, |line| {
        line["name"] == "engine.authority_entered"
            && line["metadata"]["execution_id"] == json!(child.execution_id)
    });
    service.send_line(&job.cancel(&child));
    let last = seen.last(&service);
    // The cancel fenced it: its refused close is the service's to report.
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
    assert_eq!(calls(&service, "fail", &child).len(), 1);
    assert_eq!(results(&service, &job), [uncertain("admit_child")]);
}

#[test]
fn a_cancel_that_races_a_childs_close_leaves_the_runner_not_clean() {
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    let child = child(&job, "echo", json!({"text": "x"}));
    let closing = child.attempt.clone();
    let (complete_tx, complete_seen) = std::sync::mpsc::channel::<()>();
    let complete_tx = Mutex::new(complete_tx);
    let mut admitted = admitting(vec![child.clone()]);
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.op == "complete" && call.attempt == closing {
                let _ = complete_tx.lock().expect("the signal").send(());
                // The child's close is in flight while the cancel arrives.
                return Reply::Later(
                    Duration::from_secs(1),
                    call.args["outcome"]["output"].clone(),
                );
            }
            admitted(call, job)
        }),
    );
    complete_seen.recv_timeout(SOON).expect("the child's close");
    // Not `job.cancel`: CYFR still takes this close, which raced the cancel.
    service.send_line(&cancel_line(&child));
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(results(&service, &job), [json!({"ok": {"text": "\"x\""}})]);
    // The child closed as it ran; only the cancel keeps the runner from
    // reuse.
    assert_eq!(last["clean"], json!(false), "{last}");
}

// A close CYFR refuses as `ended` (#4048): the child's row was ended by
// another's write (its cancel, a lapse, its parent's close), which recorded
// its end. That write closed the child: its subtree goes on, its parent's
// call answered failed, and the root completes, whichever of the refusal
// and the keeper's cancel the runner reads first.

#[test]
fn a_childs_close_cyfr_refuses_as_ended_before_any_cancel_fences_it_closed_and_the_root_completes()
{
    let mut service = Service::start();
    let job = probe(
        "together",
        json!({"ops": [run("echo", &json!({"text": "x"})),
                       tool("entry", "wait", &json!({}))]}),
    );
    let child = child(&job, "echo", json!({"text": "x"}));
    let ending = child.attempt.clone();
    let go = Arc::new(Mutex::new(false));
    let held = go.clone();
    let mut admitted = admitting(vec![child.clone()]);
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.attempt == ending && call.op == "complete" {
                return Reply::Error("ended", json!({}));
            }
            if call.op == "tool_call" {
                // The parent runs on until the child's answer is read and
                // the keeper's cancel after it.
                let held = held.clone();
                return Reply::When(Box::new(move || *held.lock().expect("go")), json!(true));
            }
            admitted(call, job)
        }),
    );
    let mut seen = Seen::default();
    let answered = seen.until(&service, |line| {
        ended(line, "invoke.run") || line["type"] == "exit"
    });
    // An open close would have ended the subtree here.
    assert_eq!(answered["type"], "event", "{answered}");
    // The keeper's cancel comes after the refusal.
    service.send_line(&cancel_line(&child));
    *go.lock().expect("go") = true;
    let last = seen.last(&service);
    assert_eq!(
        last,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": false})
    );
    assert_eq!(
        results(&service, &job),
        [
            failed(words::CHILD_KIND, words::ENDED_ELSEWHERE),
            json!({"ok": {"text": "true"}})
        ]
    );
    // Its close was asked once and not again: the refusal is final.
    assert_eq!(calls(&service, "complete", &child).len(), 1);
    assert!(calls(&service, "fail", &child).is_empty());
    assert_eq!(service.exit_after_close(SOON).code(), Some(0));
}

#[test]
fn a_childs_close_cyfr_refuses_as_ended_after_its_cancel_fences_it_closed_and_the_root_completes() {
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [run("spin", &json!({}))]}));
    let child = child(&job, "spin", json!({}));
    let ending = child.attempt.clone();
    let mut admitted = admitting(vec![child.clone()]);
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.attempt == ending && call.op == "fail" {
                return Reply::Error("ended", json!({}));
            }
            admitted(call, job)
        }),
    );
    let mut seen = Seen::default();
    // Once the child is at work: one that is cancelled before that runs
    // nothing, and closes saying so.
    seen.until(&service, |line| {
        line["name"] == "engine.authority_entered"
            && line["metadata"]["execution_id"] == child.execution_id
    });
    // The keeper's cancel comes first; the refusal of the close it causes
    // after it.
    service.send_line(&cancel_line(&child));
    let last = seen.last(&service);
    assert_eq!(
        last,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": false})
    );
    let fail = calls(&service, "fail", &child);
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    assert_eq!(fail[0].args["outcome"]["abandoned"], json!(true));
    assert_eq!(fail[0].args["outcome"]["error"], words::CANCELLED);
    assert_eq!(
        results(&service, &job),
        [failed(words::CHILD_KIND, words::ENDED_ELSEWHERE)]
    );
}

#[test]
fn a_child_left_open_ends_the_subtree_with_an_exit_naming_every_open_attempt() {
    let mut service = Service::start();
    let job = probe(
        "together",
        json!({"ops": [run("spin", &json!({})), run("echo", &json!({"text": "x"}))]}),
    );
    let mut spinner = child(&job, "spin", json!({}));
    spinner.timeout_ms = 60_000;
    let refused = child(&job, "echo", json!({"text": "x"}));
    let mut admitted = admitting(vec![spinner.clone(), refused.clone()]);
    let refused_attempt = refused.attempt.clone();
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.op == "complete" && call.attempt == refused_attempt {
                return Reply::Error("lost", json!({}));
            }
            admitted(call, job)
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "exit", "{last}");
    let mut open: Vec<String> = last["open"]
        .as_array()
        .expect("open")
        .iter()
        .map(|attempt| attempt.as_str().expect("an attempt").to_owned())
        .collect();
    open.sort();
    let mut expected = vec![
        job.attempt.clone(),
        spinner.attempt.clone(),
        refused.attempt.clone(),
    ];
    expected.sort();
    assert_eq!(open, expected);
    assert_eq!(service.exit(SOON).code(), Some(1));
}

#[test]
fn a_child_admitted_again_while_it_runs_is_left_as_it_is_and_the_runner_not_clean() {
    let mut service = Service::start();
    let job = probe(
        "together",
        json!({"ops": [run("spin", &json!({})), run("spin", &json!({}))]}),
    );
    let child = child(&job, "spin", json!({}));
    let twice = child.clone();
    let mut first = true;
    let at_work = Arc::new(Mutex::new(false));
    let runs = at_work.clone();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            // CYFR answers the second admission with the child it admitted
            // first, once that one is at work.
            "admit_child" => {
                let answer = job.of(&call.attempt).admitted(&twice);
                if std::mem::take(&mut first) {
                    return Reply::Ok(answer);
                }
                let runs = runs.clone();
                Reply::When(Box::new(move || *runs.lock().expect("at work")), answer)
            }
            "release_child" => Reply::Ok(json!(true)),
            _ => standard(call, job),
        }),
    );
    let mut seen = Seen::default();
    seen.until(&service, |line| {
        line["name"] == "engine.authority_entered"
            && line["metadata"]["execution_id"] == child.execution_id
    });
    *at_work.lock().expect("at work") = true;
    seen.until(&service, |line| ended(line, "invoke.run"));
    service.send_line(&job.cancel(&child));
    let last = seen.last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    assert_eq!(last["clean"], json!(false), "{last}");
    assert_eq!(seen.children.len(), 1, "{:?}", seen.children);
    let mut results = results(&service, &job);
    results.sort_by_key(Value::to_string);
    let mut expected = vec![
        failed(words::DISPATCH_KIND, words::CALL_FAILED),
        uncertain("admit_child"),
    ];
    expected.sort_by_key(Value::to_string);
    assert_eq!(results, expected);
    // The running child is not given back nor failed for the second
    // answer: it closes once, at its own cancel.
    assert!(calls(&service, "release_child", &job).is_empty());
    let fail = calls(&service, "fail", &child);
    assert_eq!(fail.len(), 1, "{:?}", service.ops());
    assert_eq!(fail[0].args["outcome"]["error"], words::CANCELLED);
}

#[test]
fn a_child_past_the_attempts_one_exit_names_is_not_started_and_is_given_back() {
    // A subtree runs at most `control::MAX_OPEN` attempts at once. A run
    // holds twelve children at once (their answers' rooms), so the subtree
    // fills in three levels below its root: eleven children of twelve
    // children each, sleeping leaves under those, and beside them a late
    // child, which asks for one child more once the rest run. CYFR's
    // answer decides each child's input, by the function its parent named.
    const LEVEL: usize = 12;
    let big = LEVEL - 1;
    let leaves = control::MAX_OPEN - 2 - big - big * LEVEL;
    let (wide, narrow) = (leaves % (big * LEVEL), leaves / (big * LEVEL));
    let ops =
        |count: usize, name: &str| -> Value { json!({"ops": vec![run(name, &json!({})); count]}) };
    let mut root_ops = vec![run("together", &json!({})); big];
    root_ops.push(run("in-turn", &json!({})));
    let mut job = probe("together", json!({"ops": root_ops}));
    job.timeout_ms = 300_000;
    let mut levels = std::collections::BTreeMap::from([(job.attempt.clone(), 0usize)]);
    let mut grown = 0;
    let go = Arc::new(Mutex::new(false));
    let held = go.clone();
    let late = Arc::new(Mutex::new(None::<Job>));
    let late_child = late.clone();
    let mut service = Service::start();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "admit_child" => {
                let level = levels[&call.attempt] + 1;
                let named = call.args["function"].as_str().expect("a function");
                let (name, args) = match named.strip_prefix(&format!("{API}#")) {
                    Some("together") if level == 1 => ("together", ops(LEVEL, "together")),
                    Some("together") => {
                        grown += 1;
                        let count = narrow + usize::from(grown <= wide);
                        ("together", ops(count, "in-turn"))
                    }
                    Some("in-turn") if level == 1 => (
                        "in-turn",
                        json!({"ops": [tool("entry", "wait", &json!({})),
                                       run("echo", &json!({"text": "x"}))]}),
                    ),
                    Some("in-turn") => ("in-turn", json!({"ops": [{"sleep": 600_000}]})),
                    _ => ("echo", json!({"text": "x"})),
                };
                let mut child = child(job, name, args);
                child.timeout_ms = 300_000;
                levels.insert(child.attempt.clone(), level);
                if level == 1 && name == "in-turn" {
                    *late_child.lock().expect("the late child") = Some(child.clone());
                }
                Reply::Ok(job.of(&call.attempt).admitted(&child))
            }
            "release_child" => Reply::Ok(json!(true)),
            "tool_call" => {
                let held = held.clone();
                Reply::When(Box::new(move || *held.lock().expect("go")), json!(true))
            }
            _ => standard(call, job),
        }),
    );
    // Every attempt but the one past them runs: the late child asks for it.
    let mut seen = Seen::default();
    while seen.children.len() < control::MAX_OPEN - 1 {
        seen.until(&service, |line| line["type"] == "child");
    }
    eprintln!(
        "{} children started, the runner peaking at {} KiB",
        seen.children.len(),
        support::peak_kib(service.pid())
    );
    *go.lock().expect("go") = true;
    let late = late
        .lock()
        .expect("the late child")
        .clone()
        .expect("the late child");
    support::eventually(|| !calls(&service, "complete", &late).is_empty());
    assert_eq!(
        results(&service, &late),
        [
            json!({"ok": {"text": "true"}}),
            failed(words::DISPATCH_KIND, words::CALL_FAILED)
        ]
    );
    // It was given back by its key, and ran nothing.
    let asked = calls(&service, "admit_child", &late);
    let released = service.calls_of("release_child");
    assert_eq!(released.len(), 1, "{:?}", service.ops());
    assert_eq!(released[0].attempt, late.attempt);
    // Wire-dependent: a release names the child by its key alone.
    assert_eq!(
        released[0].args,
        json!({"child_key": asked[0].args["child_key"]})
    );
    let family = job.family.lock().expect("the family");
    let past = family.last().expect("the child past them");
    assert!(ran_nothing(&service, past));
    assert!(
        seen.children
            .iter()
            .all(|frame| frame["attempt"] != json!(past.attempt))
    );
}

/// A runner served in this process on `parent`'s relay, as the loop hands
/// it a launch, its relay's calls answered by `script` and recorded in
/// `calls`, the probe's compile kept: the runner, its relay and the reading
/// end of its control channel, which ends once every runner is dropped.
pub async fn here(
    parent: &Job,
    script: support::Script,
    calls: Arc<Mutex<Vec<support::Call>>>,
) -> (
    cyfr_runner::attempt::Runner,
    cyfr_runner::relay::Relay,
    tokio::io::DuplexStream,
) {
    here_fetching(parent, script, support::silent_fetches(), calls).await
}

/// The same, its requests answered by `fetches`.
pub async fn here_fetching(
    parent: &Job,
    script: support::Script,
    fetches: support::Fetches,
    calls: Arc<Mutex<Vec<support::Call>>>,
) -> (
    cyfr_runner::attempt::Runner,
    cyfr_runner::relay::Relay,
    tokio::io::DuplexStream,
) {
    let engine = cyfr_runner::engine::Engine::new().expect("an engine");
    engine
        .compile(Digest::of(&parent.reagent), parent.reagent.clone())
        .await
        .expect("the probe compiles");
    let (up, down) = std::os::unix::net::UnixStream::pair().expect("a pair");
    down.set_nonblocking(true).expect("nonblocking");
    let (from, to) = tokio::net::UnixStream::from_std(down)
        .expect("a stream")
        .into_split();
    let relay = cyfr_runner::relay::Relay::start(from, to);
    let served = parent.clone();
    std::thread::Builder::new()
        .stack_size(64 * 1024 * 1024)
        .spawn(move || {
            support::relay_fetching(up, served, script, fetches, calls, Arc::default());
        })
        .expect("the service end");
    relay
        .bind(&parent.attempt)
        .await
        .expect("the parent's attempt");
    let (write, read) = tokio::io::duplex(1 << 22);
    let runner = cyfr_runner::attempt::Runner {
        engine,
        relay: relay.clone(),
        control: control::Writer::start(write),
        runner_id: support::RUNNER.into(),
        boot: support::BOOT.into(),
        tree: cyfr_runner::subtree::Tree::unserved(&parent.athanor, &parent.execution_id),
    };
    (runner, relay, read)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_child_whose_stop_is_given_before_it_starts_runs_nothing_and_closes_cancelled() {
    // Its parent stopped after its admission handed it to the loop and
    // before the loop launched it: nothing of the child reaches CYFR or
    // the service but its close, which says it was cancelled. Its guest
    // would call a tool at once, its compile kept.
    use tokio::io::AsyncReadExt as _;
    let parent = Job::new(PROBE, "{}");
    let kid = child(
        &parent,
        "in-turn",
        json!({"ops": [tool("entry", "search", &json!({}))]}),
    );
    let calls = Arc::new(Mutex::new(Vec::new()));
    let (runner, relay, mut read) = here(&parent, Box::new(standard), calls.clone()).await;
    let token = Token::from_wire(kid.token());
    let mut assignment = Assignment::read(&token).expect("an assignment");
    assignment.parent_execution_id = Some(parent.execution_id.clone());
    assignment.root_execution_id = parent.execution_id.clone();
    let start = cyfr_runner::attempt::Start {
        token,
        assignment: assignment.into(),
        input: kid.input.clone().into(),
        keyed: kid.keyed(),
        child: true,
        unconnected: Arc::default(),
        time: Arc::default(),
    };
    parent.family.lock().expect("the family").push(kid.clone());
    assert!(relay.admit(&kid.attempt).await);
    let stop = cyfr_runner::subtree::Stop::new();
    stop.stop();
    let (ended, told) = cyfr_runner::attempt::run(start, runner, stop).await;
    assert!(ended.closed);
    // Nothing of it ran, and its parent is told of nothing in doubt.
    assert!(!told.in_doubt);
    // Every control line the attempt wrote, once its runner is dropped.
    let mut lines = String::new();
    read.read_to_string(&mut lines)
        .await
        .expect("the control lines");
    let named: Vec<&str> = lines
        .lines()
        .filter(|line| line.contains(&kid.execution_id))
        .collect();
    assert!(named.is_empty(), "the child announced itself: {named:?}");
    // Its close is answered after every call it posted before it.
    let calls = calls.lock().expect("the calls").clone();
    let of_kid: Vec<&support::Call> = calls
        .iter()
        .filter(|call| call.attempt == kid.attempt)
        .collect();
    let ops: Vec<&str> = of_kid.iter().map(|call| call.op.as_str()).collect();
    assert_eq!(ops, ["fail"], "the child reached CYFR");
    assert_eq!(of_kid[0].args["outcome"]["error"], words::CANCELLED);
    assert_eq!(of_kid[0].args["outcome"]["abandoned"], json!(false));
}

#[tokio::test]
async fn a_call_its_guest_posts_once_its_attempts_stop_is_given_is_not_sent() {
    // A stop given while the guest runs: its next call is answered as
    // stopped, which ends its run, and never reaches CYFR; the runner's
    // own calls, its close among them, still go.
    let parent = Job::new(PROBE, "{}");
    let calls = Arc::new(Mutex::new(Vec::new()));
    let (runner, _relay, _read) = here(&parent, Box::new(standard), calls.clone()).await;
    let stop = cyfr_runner::subtree::Stop::new();
    let host = cyfr_runner::attempt::Host::new(
        cyfr_runner::host::Caller {
            keyed: parent.keyed(),
            boot: support::BOOT.to_owned(),
            runner: support::RUNNER.to_owned(),
            member: parent.member.clone(),
            recipient: cyfr_runner::recipient::Recipient::default(),
        },
        runner.relay.clone(),
        runner.control.clone(),
        stop.clone(),
        Arc::default(),
        Arc::default(),
    );
    let budget = cyfr_runner::budget::Budget::new();
    let ticket = || cyfr_runner::imports::Ticket {
        permit: budget.permit(false).expect("a permit"),
        room: budget.room(0).expect("a room"),
        opening: Arc::new(tokio::sync::Mutex::new(())),
    };
    let tool = |text: &str| {
        cyfr_runner::imports::args([
            ("action", json!("search")),
            ("args", json!({"text": text})),
            ("name", json!("entry")),
        ])
    };
    let (before, _opening) = host
        .post(Callback::ToolCall, tool("before"), &ticket())
        .await;
    assert_ne!(before, cyfr_runner::host::Outcome::Stopped);
    stop.stop();
    let (after, _opening) = host
        .post(Callback::ToolCall, tool("after"), &ticket())
        .await;
    assert_eq!(after, cyfr_runner::host::Outcome::Stopped);
    assert!(
        cyfr_runner::imports::ended(Callback::ToolCall, &after)
            .expect_err("the run ends")
            .is::<cyfr_runner::imports::Stopped>()
    );
    // The runner's own call after it is answered, so CYFR has read every
    // call posted before it; the stopped one is not named uncertain.
    let renewed = host
        .call(
            Callback::Renew,
            cyfr_runner::imports::args([("attempts", json!([parent.attempt]))]),
        )
        .await;
    assert!(
        matches!(renewed, cyfr_runner::host::Outcome::Answered(_)),
        "{renewed:?}"
    );
    let ops: Vec<String> = calls
        .lock()
        .expect("the calls")
        .iter()
        .map(|call| {
            format!(
                "{} {}",
                call.op,
                call.args["args"]["text"].as_str().unwrap_or("")
            )
        })
        .collect();
    assert_eq!(ops, ["tool_call before", "renew "], "{ops:?}");
    assert_eq!(host.uncertain().await, json!([]));
}

// ============================================================================
// A child's frame
// ============================================================================

/// Serve `job`'s assign in this process, its control lines written to
/// `writer` and its relay's calls answered by `script` on a thread of the
/// service end's, each recorded in `calls`: the runner's exit status.
async fn serve_here<W>(
    engine: Arc<cyfr_runner::engine::Engine>,
    job: &Job,
    script: support::Script,
    calls: Arc<Mutex<Vec<support::Call>>>,
    writer: W,
) -> u8
where
    W: tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    use cyfr_runner::control::{Environment, Lines, Writer};
    use tokio::io::AsyncWriteExt as _;
    let (up, down) = std::os::unix::net::UnixStream::pair().expect("a pair");
    down.set_nonblocking(true).expect("nonblocking");
    let relay = tokio::net::UnixStream::from_std(down).expect("a stream");
    let served = job.clone();
    std::thread::Builder::new()
        .stack_size(64 * 1024 * 1024)
        .spawn(move || support::relay(up, served, script, calls))
        .expect("the service end");
    let (mut lines, read) = tokio::io::duplex(1 << 20);
    lines
        .write_all(&control::encode(&job.assign()).expect("an assign"))
        .await
        .expect("written");
    drop(lines);
    let environment = Environment {
        runner_id: support::RUNNER.to_owned(),
        service_id: support::SERVICE.to_owned(),
        boot: support::BOOT.to_owned(),
        control_fd: 0,
        relay: control::Relay::Fd(4),
    };
    cyfr_runner::subtree::serve(
        environment,
        engine,
        Lines::new(read),
        Writer::start(writer),
        Some(relay),
    )
    .await
}

#[tokio::test]
async fn a_child_whose_frame_is_not_written_runs_nothing_and_is_given_back() {
    // A control channel that takes every line but a child's.
    struct RejectChild;
    impl tokio::io::AsyncWrite for RejectChild {
        fn poll_write(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
            bytes: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            let line: Value = serde_json::from_slice(bytes).expect("a line");
            std::task::Poll::Ready(if line["type"] == "child" {
                Err(std::io::ErrorKind::BrokenPipe.into())
            } else {
                Ok(bytes.len())
            })
        }
        fn poll_flush(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn poll_shutdown(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
    }

    let parent = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    let child = child(&parent, "echo", json!({"text": "x"}));
    let calls = Arc::new(Mutex::new(Vec::new()));
    let status = serve_here(
        cyfr_runner::engine::Engine::new().expect("an engine"),
        &parent,
        admitting(vec![child.clone()]),
        calls.clone(),
        RejectChild,
    )
    .await;
    // The channel that took no child frame takes no complete either.
    assert_eq!(status, 1);
    let calls = calls.lock().expect("the calls").clone();
    let of_child: Vec<&str> = calls
        .iter()
        .filter(|call| call.attempt == child.attempt)
        .map(|call| call.op.as_str())
        .collect();
    assert!(of_child.is_empty(), "the child ran: {of_child:?}");
    let released: Vec<&support::Call> = calls
        .iter()
        .filter(|call| call.op == "release_child")
        .collect();
    assert_eq!(released.len(), 1, "{calls:?}");
    let admitted: Vec<&support::Call> = calls
        .iter()
        .filter(|call| call.op == "admit_child")
        .collect();
    // Wire-dependent: a release names the child by its key alone.
    assert_eq!(
        released[0].args,
        json!({"child_key": admitted[0].args["child_key"]})
    );
    let results = calls
        .iter()
        .find(|call| call.op == "complete" && call.attempt == parent.attempt)
        .expect("the parent's close")
        .args["outcome"]["output"]["results"]
        .clone();
    assert_eq!(
        results,
        json!([failed(words::DISPATCH_KIND, words::CALL_FAILED)])
    );
}

#[tokio::test]
async fn a_parent_stopped_while_its_childs_frame_is_written_runs_nothing_of_the_child_and_leaves_it_to_its_close()
 {
    use std::future::Future as _;

    // A control channel that holds a child's line unwritten until the
    // parent's close is posted (or, at the latest, for `HELD`), and
    // records every line it takes.
    const HELD: Duration = Duration::from_secs(60);
    struct HoldChild {
        closed: Arc<dyn Fn() -> bool + Send + Sync>,
        since: Option<Instant>,
        retry: std::pin::Pin<Box<tokio::time::Sleep>>,
        lines: Arc<Mutex<Vec<Value>>>,
    }
    impl tokio::io::AsyncWrite for HoldChild {
        fn poll_write(
            mut self: std::pin::Pin<&mut Self>,
            context: &mut std::task::Context<'_>,
            bytes: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            let line: Value = serde_json::from_slice(bytes).expect("a line");
            if line["type"] == "child" {
                let since = *self.since.get_or_insert_with(Instant::now);
                if !(self.closed)() && since.elapsed() < HELD {
                    // Polled again soon: the hold ends on what the service
                    // end records.
                    let retry = tokio::time::Instant::now() + Duration::from_millis(20);
                    self.retry.as_mut().reset(retry);
                    let _ = self.retry.as_mut().poll(context);
                    return std::task::Poll::Pending;
                }
            }
            self.lines.lock().expect("the lines").push(line);
            std::task::Poll::Ready(Ok(bytes.len()))
        }
        fn poll_flush(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn poll_shutdown(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
    }

    // The parent's budget ends while its child's frame is held.
    let mut parent = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    parent.timeout_ms = 8_000;
    let child = child(&parent, "echo", json!({"text": "x"}));
    // A budget counts its reagent's fetch and compile, which a loaded host
    // can stretch past the parent's: the probe's compile is kept before
    // the parent starts, so its budget is its run's alone and ends while
    // its child's frame is held.
    let engine = cyfr_runner::engine::Engine::new().expect("an engine");
    engine
        .compile(Digest::of(&parent.reagent), parent.reagent.clone())
        .await
        .expect("the probe compiles");
    let calls = Arc::new(Mutex::new(Vec::new()));
    let written = Arc::new(Mutex::new(Vec::new()));
    let watched = calls.clone();
    let parent_attempt = parent.attempt.clone();
    let closed = move || {
        watched
            .lock()
            .expect("the calls")
            .iter()
            .any(|call: &support::Call| call.attempt == parent_attempt && call.op == "fail")
    };
    let status = serve_here(
        engine,
        &parent,
        admitting(vec![child.clone()]),
        calls.clone(),
        HoldChild {
            closed: Arc::new(closed),
            since: None,
            retry: Box::pin(tokio::time::sleep(Duration::ZERO)),
            lines: written.clone(),
        },
    )
    .await;
    let calls = calls.lock().expect("the calls").clone();
    let lines = written.lock().expect("the lines").clone();
    let ops: Vec<&str> = calls.iter().map(|call| call.op.as_str()).collect();
    assert!(
        ops.contains(&"admit_child"),
        "the parent never asked for its child: {ops:?}; the parent's fail: {:?}",
        calls
            .iter()
            .filter(|call| call.attempt == parent.attempt && call.op == "fail")
            .map(|call| &call.args)
            .collect::<Vec<_>>()
    );
    // The parent's stop ends only its own work: it closes, the subtree
    // completes, not clean for the stop, and the child, which ran nothing,
    // is left to the parent's close, which settles what CYFR admitted.
    assert_eq!(status, 0, "{lines:?}; {ops:?}");
    assert_eq!(
        *lines.last().expect("a line"),
        json!({"v": 1, "type": "complete", "execution_id": parent.execution_id, "clean": false})
    );
    let fail: Vec<&support::Call> = calls
        .iter()
        .filter(|call| call.attempt == parent.attempt && call.op == "fail")
        .collect();
    assert_eq!(fail.len(), 1, "{ops:?}");
    // Nothing ran that it asked for.
    assert_eq!(fail[0].args["outcome"]["abandoned"], false);
    assert_eq!(
        fail[0].args["outcome"]["error"],
        words::timeout(Over::Own, 8_000)
    );
    assert!(!ops.contains(&"release_child"), "{ops:?}");
    let of_child: Vec<&str> = calls
        .iter()
        .filter(|call| call.attempt == child.attempt)
        .map(|call| call.op.as_str())
        .collect();
    assert!(of_child.is_empty(), "the child ran: {of_child:?}");
}

// ============================================================================
// What a child holds
// ============================================================================

#[test]
fn a_childs_recorded_failure_is_printed_by_no_debug() {
    let marker = "review-only-recorded-message";
    let answer = cyfr_runner::attempt::Answer::Failed(zeroize::Zeroizing::new(marker.to_owned()));
    assert!(!format!("{answer:?}").contains(marker));
}

#[test]
fn a_child_is_admitted_with_no_secrets_never_attaches_and_asks_for_each_one_itself() {
    // A child's admission answers no secrets, and a child does not attach:
    // each get of its own is a `secret_get` under its own attempt and
    // number, answered what CYFR answers that call; an answer the parent's
    // attempt was given is no child's, and no value reaches the log.
    let mut service = Service::start();
    let reads = json!({"ops": [{"secret": "PROBE_KEY"}]});
    let job = probe("in-turn", json!({"ops": [run("in-turn", &reads)]}));
    let value = "the-childs-value-7c1d0e";
    let given = child(&job, "in-turn", reads);
    let of_child = given.attempt.clone();
    let mut admitted = admitting(vec![given.clone()]);
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "secret_get" if call.attempt == of_child => Reply::Ok(json!(value)),
            "secret_get" => Reply::Ok(json!("the-parents")),
            _ => admitted(call, job),
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["type"], "complete", "{last}");
    let results = results(&service, &job);
    assert_eq!(
        answered(&results[0])["results"],
        json!([{"ok": {"text": value}}])
    );
    assert_eq!(service.exit_after_close(SOON).code(), Some(0));
    let calls = service.calls.lock().expect("the calls").clone();
    let of = |attempt: &str, op: &str| -> Vec<Value> {
        calls
            .iter()
            .filter(|call| call.attempt == attempt && call.op == op)
            .map(|call| call.args.clone())
            .collect()
    };
    assert_eq!(of(&job.attempt, "attach").len(), 1);
    assert!(of(&given.attempt, "attach").is_empty());
    assert!(of(&job.attempt, "secret_get").is_empty());
    assert_eq!(
        of(&given.attempt, "secret_get"),
        [json!({"ask_no": 1, "field": "PROBE_KEY"})]
    );
    let log = service.errors();
    assert!(
        !log.contains(value),
        "the child's value is in the log: {log}"
    );
}

#[test]
fn nothing_of_a_childs_token_or_keys_is_left_in_the_runners_memory_after_its_subtree() {
    // On descriptor 3, as the keeper hands it: standard input is read
    // through a buffer of Tokio's own, which keeps the root's assign, and
    // every token's first bytes are alike.
    let mut service = Service::start_on(support::Control::Descriptor3, &[]);
    let job = probe(
        "in-turn",
        json!({"ops": [run("echo", &json!({"text": "x"}))]}),
    );
    let child = child(&job, "echo", json!({"text": "x"}));
    let token = Arc::new(Mutex::new(String::new()));
    let kept = token.clone();
    let mut admitted = admitting(vec![child.clone()]);
    service.assign(
        &job,
        Box::new(move |call, job| {
            let reply = admitted(call, job);
            if call.op == "admit_child"
                && let Reply::Ok(answer) = &reply
            {
                *kept.lock().expect("the token") =
                    answer["assignment"].as_str().expect("a token").to_owned();
            }
            reply
        }),
    );
    let last = Seen::default().last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    let token = token.lock().expect("the token").clone();
    let call_hex = prima::digest::encode_hex(&child.call_key);
    let seal_hex = prima::digest::encode_hex(&child.seal_key);
    let [inner, outer] = support::padded(&child.call_key);
    let needles: [&[u8]; 8] = [
        support::RUNNER.as_bytes(),
        &token.as_bytes()[..64],
        call_hex.as_bytes(),
        seal_hex.as_bytes(),
        &child.call_key,
        &child.seal_key,
        &inner,
        &outer,
    ];
    // Each AES-GCM call expands a seal key into its schedule on the stack:
    // each round key of the child's and the parent's is looked for, two
    // consecutive ones giving the key back.
    let schedules = [
        support::round_keys(&child.seal_key),
        support::round_keys(&job.seal_key),
    ];
    let rounds = schedules.iter().flatten().map(|round| &round[..]);
    let found = support::scan(
        service.pid(),
        &needles.into_iter().chain(rounds).collect::<Vec<_>>(),
    );
    // The scan finds what is there: the runner's own id.
    assert!(found[0] > 0, "the scan read the runner's memory: {found:?}");
    assert_eq!(
        &found[1..8],
        &[0; 7],
        "token, keys' hex, keys' bytes, the call key padded"
    );
    assert_eq!(
        (&found[8..36], &found[36..]),
        (&[0; 28][..], &[0; 28][..]),
        "the child's and the parent's seal keys' round keys"
    );
}

#[test]
fn a_subtree_of_many_children_one_after_another_holds_what_one_holds() {
    let mut service = Service::start();
    let ops: Vec<Value> = (0..60)
        .map(|_| run("echo", &json!({"text": "x"})))
        .collect();
    let job = probe("in-turn", json!({"ops": ops}));
    let children: Vec<Job> = (0..60)
        .map(|_| child(&job, "echo", json!({"text": "x"})))
        .collect();
    service.assign(&job, admitting(children));
    let mut seen = Seen::default();
    let last = seen.last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    assert_eq!(seen.children.len(), 60);
    assert_eq!(service.exit_after_close(SOON).code(), Some(0));
    let errors = service.errors();
    let line = format!(
        "{} completed, holding 0 attempt records, its relay carrying 1 attempts",
        job.execution_id
    );
    assert!(errors.contains(&line), "{errors}");
}

#[test]
fn children_of_one_new_digest_fetch_and_compile_it_once() {
    let mut service = Service::start();
    let echo = format!("{TEST_WASM}/echo.wasm");
    let compute = json!({"child": {"reference": "r:local.echo:0.1.0", "function": "compute",
                                   "args": r#"{"input":"x"}"#}});
    let job = probe("together", json!({"ops": vec![compute; 4]}));
    let children: Vec<Job> = (0..4)
        .map(|_| job.child(&echo, &call("compute", json!({"input": "x"}))))
        .collect();
    service.assign(&job, admitting(children.clone()));
    let last = Seen::default().last(&service);
    assert_eq!(last["clean"], json!(true), "{last}");
    assert_eq!(
        results(&service, &job),
        vec![json!({"ok": {"text": "\"x\""}}); 4]
    );
    let fetched: usize = children
        .iter()
        .map(|child| calls(&service, "fetch_artifact", child).len())
        .sum();
    assert_eq!(fetched, 1, "{:?}", service.ops());
}

// ============================================================================
// A child's time beside its siblings
// ============================================================================

#[test]
fn a_childs_tool_calls_keep_their_pace_beside_a_computing_sibling_on_one_processor() {
    // A worker serving its timers and I/O only every 61st poll took 17.5 s
    // for 40 such calls (about 0.6 s a call); serving them at every poll,
    // about 0.6 s for all 40.
    const CALLS: usize = 40;
    let mut service = Service::start_held(1);
    let searches: Vec<Value> = (0..CALLS)
        .map(|_| tool("entry", "search", &json!({})))
        .collect();
    let calling = json!({"ops": searches});
    let mut job = probe(
        "together",
        json!({"ops": [run("spin", &json!({})), run("in-turn", &calling)]}),
    );
    job.timeout_ms = 120_000;
    let mut spinner = child(&job, "spin", json!({}));
    spinner.timeout_ms = 120_000;
    let mut caller = child(&job, "in-turn", calling);
    caller.timeout_ms = 120_000;
    let times = Arc::new(Mutex::new(Vec::<Instant>::new()));
    let seen = times.clone();
    let mut admitted = admitting(vec![spinner, caller]);
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.op == "tool_call" {
                seen.lock().expect("the times").push(Instant::now());
                return Reply::Ok(json!({"hits": []}));
            }
            admitted(call, job)
        }),
    );
    let took = waited(Duration::from_secs(60), || {
        let times = times.lock().expect("the times");
        (times.len() == CALLS).then(|| times[CALLS - 1] - times[0])
    })
    .unwrap_or_else(|| panic!("the {CALLS} calls did not all come within a minute"));
    eprintln!("{CALLS} tool calls beside one computing sibling, on one processor: {took:?}");
    assert!(
        took < Duration::from_secs(8),
        "{CALLS} calls took {took:?} beside a computing sibling"
    );
}

#[test]
fn a_childs_budget_keeps_its_time_beside_a_computing_sibling_on_one_processor() {
    let mut service = Service::start_held(1);
    let mut job = probe(
        "together",
        json!({"ops": [run("spin", &json!({})), run("spin", &json!({}))]}),
    );
    job.timeout_ms = 60_000;
    // The first child admitted has a budget of one second; the other
    // computes on.
    let mut timed = child(&job, "spin", json!({}));
    timed.timeout_ms = 1_000;
    let mut other = child(&job, "spin", json!({}));
    other.timeout_ms = 60_000;
    let at = Arc::new(Mutex::new((None::<Instant>, None::<Instant>)));
    let seen = at.clone();
    let watched = timed.attempt.clone();
    let mut admitted = admitting(vec![timed, other]);
    service.assign(
        &job,
        Box::new(move |call, job| {
            let reply = admitted(call, job);
            let mut at = seen.lock().expect("the times");
            if call.op == "admit_child" && at.0.is_none() {
                // Its admission answered: its start follows.
                at.0 = Some(Instant::now());
            }
            if call.op == "fail" && call.attempt == watched {
                at.1 = Some(Instant::now());
            }
            reply
        }),
    );
    let closed = waited(Duration::from_secs(30), || {
        let at = at.lock().expect("the times");
        match *at {
            (Some(admitted), Some(failed)) => Some(failed - admitted),
            _ => None,
        }
    })
    .expect("the timed child closed within 30 s");
    eprintln!(
        "a 1000 ms budget beside a computing sibling, on one processor: closed {closed:?} after its admission"
    );
    // Its budget counts from its start: the close comes within a few ticks
    // of it, not 0.5 s late as when timers waited 61 polls.
    assert!(
        closed < Duration::from_millis(1_400),
        "a 1000 ms budget closed {closed:?} after its admission"
    );
}

#[test]
fn guests_held_calls_never_keep_a_siblings_close_from_the_relay() {
    // Three children each hold their sixteen posts unanswered, token
    // calls whose small answers let a run have all sixteen out at once:
    // all the places the relay gives guests' calls. A sibling's close is
    // the runner's own, and takes a place of its own at once.
    let flooders = cyfr_runner::relay::MAX_GUEST_CALLS / cyfr_runner::budget::POSTS;
    let holds: Vec<Value> = (0..cyfr_runner::budget::POSTS)
        .map(|at| json!({"token": format!("provider_{at}")}))
        .collect();
    let flood = json!({"ops": holds});
    let mut ops = vec![run("spin", &json!({}))];
    ops.extend((0..flooders).map(|_| run("together", &flood)));
    let mut job = probe("together", json!({"ops": ops}));
    job.timeout_ms = 120_000;
    let mut spinner = child(&job, "spin", json!({}));
    spinner.timeout_ms = 3_000;
    let mut children = vec![spinner.clone()];
    children.extend((0..flooders).map(|_| child(&job, "together", flood.clone())));
    let held = Arc::new(Mutex::new(0usize));
    let counted = held.clone();
    let failed_at = Arc::new(Mutex::new(None::<Instant>));
    let closed = failed_at.clone();
    let spinning = spinner.attempt.clone();
    let mut admitted = admitting(children);
    let mut service = Service::start();
    let started = Instant::now();
    service.assign(
        &job,
        Box::new(move |call, job| {
            if call.op == "oauth_token" {
                *counted.lock().expect("held") += 1;
                return Reply::Silent;
            }
            if call.op == "fail" && call.attempt == spinning {
                *closed.lock().expect("closed") = Some(Instant::now());
            }
            admitted(call, job)
        }),
    );
    let at = waited(Duration::from_secs(40), || {
        *failed_at.lock().expect("closed")
    });
    let held = *held.lock().expect("held");
    let at = at.unwrap_or_else(|| {
        panic!(
            "the sibling's close never came beside {held} held calls: {:?}",
            service.ops()
        )
    });
    eprintln!(
        "{held} guests' calls held: the sibling's close came {:?} after the assign",
        at - started
    );
    // Its 3 s budget and its start: far short of the 60 s two lost tries
    // of its close would take.
    assert!(
        at - started < Duration::from_secs(25),
        "the sibling's close came {:?} after the assign",
        at - started
    );
    assert_eq!(held, cyfr_runner::relay::MAX_GUEST_CALLS, "the calls held");
}

// ============================================================================
// The runner's reuse
// ============================================================================

#[test]
fn a_second_subtree_for_the_same_athanor_reuses_the_runner_and_its_compile() {
    let mut service = Service::start();
    let first = probe("echo", json!({"text": "1"}));
    service.assign(&first, Box::new(standard));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": first.execution_id, "clean": true})
    );
    let second = first
        .child(PROBE, &call(&function("echo"), json!({"text": "2"})))
        .bound(json!({}));
    first
        .family
        .lock()
        .expect("the family")
        .push(second.clone());
    service.send_line(&control::encode(&second.assign()).expect("an assign"));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": second.execution_id, "clean": true})
    );
    assert_eq!(calls(&service, "attach", &second).len(), 1);
    assert_eq!(output(&service, &second), json!("2"));
    // The compile of the first subtree's reagent is the second's.
    assert_eq!(
        service.calls_of("fetch_artifact").len(),
        1,
        "{:?}",
        service.ops()
    );
}

#[test]
fn an_assign_for_another_athanor_than_the_runners_first_runs_nothing() {
    let mut service = Service::start();
    let first = probe("echo", json!({"text": "1"}));
    service.assign(&first, Box::new(standard));
    assert_eq!(service.frame(SOON)["clean"], json!(true));
    let mut other = probe("echo", json!({"text": "2"}));
    other.athanor = "ath_test-another".to_owned();
    first.family.lock().expect("the family").push(other.clone());
    service.send_line(&control::encode(&other.assign()).expect("an assign"));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": []})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
    assert!(calls(&service, "attach", &other).is_empty());
    assert!(
        service
            .errors()
            .contains("for another athanor than its first subtree's")
    );
}

#[test]
fn an_assign_after_a_subtree_completed_not_clean_runs_nothing() {
    let mut service = Service::start();
    let mut first = probe("spin", json!({}));
    first.timeout_ms = 1_000;
    service.assign(&first, Box::new(standard));
    assert_eq!(service.frame(SOON)["clean"], json!(false));
    let next = first
        .child(PROBE, &call(&function("echo"), json!({"text": "x"})))
        .bound(json!({}));
    first.family.lock().expect("the family").push(next.clone());
    service.send_line(&control::encode(&next.assign()).expect("an assign"));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": []})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
    assert!(calls(&service, "attach", &next).is_empty());
}
