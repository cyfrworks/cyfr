// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The real binary against a scripted service end (`support`): a reagent
//! from `assign` to `complete`, called through its call document, the
//! runner's identity taken from its environment, and each way a runner's
//! subtree or the runner itself ends.
//!
//! The engine-bound guests (`tests/wasm/hostile`, `echo` and `spin`)
//! export one root `compute: func(input: string) -> string`, so a run's
//! output is the JSON string it answers; what a run asks of its imports is
//! asked by the test reagent (`tests/wasm/probe`).

// A test prints its own diagnostics to the test harness's standard error
// (`clippy.toml` refuses `eprintln!` in the runner).
#![allow(clippy::disallowed_macros)]

use std::time::Duration;

use prima::locus::host_api::Callback;
use serde_json::{Value, json};

use crate::support::{
    self, HOSTILE, Job, PROBE, Reply, Service, TEST_WASM, assign_next, call, standard, warmed,
};
use cyfr_runner::control::Message;

const SOON: Duration = Duration::from_secs(60);

/// The call document of an engine-bound guest's `compute` on `input`.
fn compute(input: &str) -> String {
    call("compute", json!({"input": input}))
}

/// A job running the engine-bound guest at `path` on `input`.
fn guest(path: &str, input: &str) -> Job {
    Job::new(path, &compute(input))
}

/// The hostile guest `name`'s path.
fn hostile(name: &str) -> String {
    format!("{HOSTILE}/{name}.wasm")
}

/// `tests/wasm`'s guest `name`'s path.
fn test_wasm(name: &str) -> String {
    format!("{TEST_WASM}/{name}.wasm")
}

/// The test reagent's function `function` with `args`.
fn probe(function: &str, args: Value) -> Job {
    Job::new(
        PROBE,
        &call(&format!("test:probe/api@0.1.0#{function}"), args),
    )
}

/// The output the run's `complete` recorded.
fn output(service: &Service) -> Value {
    let complete = service.calls_of("complete");
    assert_eq!(
        complete.len(),
        1,
        "{:?}; {:?}; stderr: {}",
        service.ops(),
        service
            .calls_of("fail")
            .first()
            .map(|fail| fail.args.clone()),
        service.errors()
    );
    complete[0].args["outcome"]["output"].clone()
}

/// The JSON an engine-bound guest's text output spells.
fn spelled(service: &Service) -> Value {
    let output = output(service);
    let text = output
        .as_str()
        .unwrap_or_else(|| panic!("a text: {output}"));
    serde_json::from_str(text).unwrap_or_else(|error| panic!("{text:?}: {error}"))
}

/// A refusal of an op's result in the probe's answer: its whole refusal.
fn refusal(result: &Value) -> &Value {
    &result["err"]["refused"]
}

#[test]
fn a_reagent_runs_from_assign_to_complete() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), r#"{"a":1,"b":[2,3]}"#);
    service.assign(&job, Box::new(standard));
    let complete = service.frame(SOON);
    assert_eq!(
        complete,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true})
    );
    assert_eq!(service.ops(), ["attach", "fetch_artifact", "complete"]);
    let complete = &service.calls_of("complete")[0];
    // The output is the text compute answered, as the JSON string it is.
    assert_eq!(
        complete.args,
        json!({"outcome": {"attempt": job.attempt, "execution_id": job.execution_id, "fence": 2,
                           "output": r#"{"a":1,"b":[2,3]}"#, "status": "completed",
                           "uncertain": []}})
    );
    // Every call presents the runner and the boot its environment names.
    assert_eq!(complete.attempt, job.attempt);
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
}

#[test]
fn an_unusable_reagent_call_closes_with_its_boundary_reason() {
    for (input, reason) in [
        (
            call("summarize", json!({"input": "x"})),
            "call_unknown_function",
        ),
        (call("compute", json!({})), "call_missing_argument"),
        (
            call("compute", json!({"input": 7})),
            "call_invalid_arguments",
        ),
    ] {
        let job = Job::new(&test_wasm("echo"), &input);
        let (service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{input}");
        assert_eq!(
            service.ops(),
            ["attach", "fetch_artifact", "fail"],
            "{input}"
        );
        let fail = fail.expect("a fail");
        assert_eq!(fail["status"], "refused", "{input}");
        assert_eq!(fail["reason"], reason, "{input}");
        assert!(fail.get("error").is_none(), "{input}");
    }
}

/// CYFR's answers to a run's secret gets: `value` for `PROBE_KEY`, and a
/// field no declared need holds refused as CYFR refuses one.
fn disclosing(value: &'static str) -> support::Script {
    Box::new(move |call, job| match call.op.as_str() {
        "secret_get" if call.args["field"] == "PROBE_KEY" => Reply::Ok(json!(value)),
        "secret_get" => Reply::Error(
            "guest_error",
            json!({"type": "secret_denied", "message": call.args["field"]}),
        ),
        _ => standard(call, job),
    })
}

#[test]
fn a_reagent_asks_for_each_secret_and_names_the_contract_bounds_out_are_refused_unasked() {
    let mut service = Service::start();
    let long = "N".repeat(257);
    let job = probe(
        "in-turn",
        json!({"ops": [{"secret": "PROBE_KEY"}, {"secret": "PROBE_HIDDEN"}, {"secret": long},
                       {"secret": "PROBE\nKEY"}]}),
    );
    service.assign(&job, disclosing("the-value"));
    let complete = service.frame(SOON);
    assert_eq!(complete["clean"], Value::Bool(true), "{complete}");
    let output = output(&service);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(results[0], json!({"ok": {"text": "the-value"}}), "{output}");
    assert_eq!(
        refusal(&results[1]),
        &json!({"kind": "secret_denied", "remediation": null, "message": "PROBE_HIDDEN"}),
        "{output}"
    );
    for result in &results[2..] {
        assert_eq!(refusal(result)["kind"], "invalid_request", "{output}");
    }
    // Each field the contract takes is asked for; the overlong and the
    // control-byte names are refused unasked, and the runner reports none.
    let gets: Vec<Value> = service
        .calls_of("secret_get")
        .into_iter()
        .map(|call| call.args)
        .collect();
    assert_eq!(
        gets,
        [
            json!({"ask_no": 1, "field": "PROBE_KEY"}),
            json!({"ask_no": 2, "field": "PROBE_HIDDEN"}),
        ]
    );
    assert!(service.calls_of("record_denial").is_empty());
}

#[test]
fn a_secret_value_and_the_names_the_contract_bounds_out_are_in_nothing_the_runner_sends() {
    // Every call the service end opened (its op, signed header and opened
    // body), every relay frame and every control line, the events the
    // service forwards to CYFR among them. The output the complete carries
    // is the reagent's own words, which hold what its reads were answered,
    // the value and each refusal's sentence: it is checked for that, and
    // left out of the scan.
    let value = "sk-probe-7c1d0e";
    let long = "N".repeat(257);
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [{"secret": "PROBE_KEY"}, {"secret": "PROBE_HIDDEN"}, {"secret": long},
                       {"secret": "PROBE\nKEY"}]}),
    );
    service.assign(&job, disclosing(value));
    let mut lines = Vec::new();
    loop {
        let line = service.line(SOON);
        let last = line["type"] != "event";
        lines.push(line);
        if last {
            break;
        }
    }
    assert_eq!(lines.last().expect("a close")["clean"], true, "{lines:?}");
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
    lines.extend(service.rest(Duration::from_secs(1)));
    // The service end's thread records the relay's frames: it has recorded
    // the last of them once it has read the relay's end.
    support::eventually(|| {
        service
            .relay_ended
            .load(std::sync::atomic::Ordering::SeqCst)
    });
    // The reagent was handed the value: CYFR answered its get of the field.
    let output = output(&service);
    assert_eq!(
        output["results"][0],
        json!({"ok": {"text": value}}),
        "{output}"
    );
    let mut sent: Vec<String> = service
        .calls
        .lock()
        .expect("the calls")
        .iter()
        .map(|call| {
            let mut args = call.args.clone();
            if call.op == "complete" {
                args["outcome"]["output"] = Value::Null;
            }
            format!("{} {} {}", call.op, call.header, args)
        })
        .collect();
    sent.extend(
        service
            .frames
            .lock()
            .expect("the frames")
            .iter()
            .map(Value::to_string),
    );
    sent.extend(lines.iter().map(Value::to_string));
    sent.push(service.errors());
    // The scan finds what was sent: a name the runner asked for.
    assert!(
        sent.iter().any(|text| text.contains("PROBE_HIDDEN")),
        "{sent:?}"
    );
    // An event's string is cut to 256 bytes, so the overlong name is looked
    // for cut so, which the whole name holds too.
    for needle in [value, &long[..256], "PROBE\nKEY", "PROBE\\nKEY"] {
        assert!(
            sent.iter().all(|text| !text.contains(needle)),
            "{needle:?} was sent: {sent:?}"
        );
    }
}

/// Run `job` to its close under `standard`, answering the `fail` CYFR was
/// asked to record, or none for a completed run.
fn failed(job: &Job) -> (Service, Value, Option<Value>) {
    let mut service = Service::start();
    service.assign(job, Box::new(standard));
    let frame = service.frame(SOON);
    let fail = service
        .calls_of("fail")
        .first()
        .map(|call| call.args["outcome"].clone());
    (service, frame, fail)
}

/// A trap of `compute`, in its own words.
const TRAP: &str =
    "Reagent call failed for compute: wasm trap: wasm `unreachable` instruction executed";

#[test]
fn a_trap_closes_the_attempt_in_the_traps_own_words() {
    let job = guest(&hostile("trapper"), r#"{"trap":true}"#);
    let (_service, frame, fail) = failed(&job);
    assert_eq!(frame["clean"], true);
    let fail = fail.expect("a fail");
    assert_eq!(fail["error"], TRAP);
    assert_eq!(fail["abandoned"], false);
    assert_eq!(fail["status"], "failed");
    // Any other input runs to its answer.
    let job = guest(&hostile("trapper"), "{}");
    let (service, _frame, fail) = failed(&job);
    assert!(fail.is_none(), "{fail:?}");
    assert_eq!(spelled(&service), json!({"ran": true}));
}

#[test]
fn a_trap_after_the_store_refused_memory_at_the_nodes_limit_says_so() {
    // F4: a reagent that runs out of memory and one that crashes end in
    // the same trap; the store knows which was refused memory at the node's
    // consent, and the sentence says so with the limit, in MiB when whole.
    const MIB: u64 = 1024 * 1024;
    for (consent, limit) in [
        (64 * MIB, "64 MiB"),
        (8 * MIB, "8 MiB"),
        (70_000_000, "70000000 byte"),
    ] {
        let job = guest(&hostile("exhaust"), "{}").bound(json!({"max_memory_bytes": consent}));
        let (_service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{consent}");
        assert_eq!(
            fail.expect("a fail")["error"],
            format!(
                "{TRAP}. Before the trap, the reagent asked for more memory than its {limit} \
                 limit and was refused, so it most likely ran out of memory."
            ),
            "{consent}"
        );
    }
    // Refused by its memory's own declared maximum, below the node's
    // consent: the trap's words alone, as a crash's.
    let job = guest(&hostile("exhaust_declared"), "{}");
    let (_service, _frame, fail) = failed(&job);
    assert_eq!(fail.expect("a fail")["error"], TRAP);
}

#[test]
fn a_run_past_its_budget_is_stopped_and_its_runner_is_not_clean() {
    let mut job = guest(&test_wasm("spin"), "{}");
    job.timeout_ms = 1_000;
    let (_service, frame, fail) = failed(&job);
    assert_eq!(
        frame,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": false})
    );
    let fail = fail.expect("a fail");
    assert_eq!(fail["error"], "Execution timeout after 1000ms");
    // It asked for nothing, so what it did is known.
    assert_eq!(fail["abandoned"], false);
}

#[test]
fn a_second_memory_instantiation_would_make_is_refused_before_it_and_a_wide_table_by_the_store() {
    // D4 (b): the runner counts the memories the reagent's instantiation
    // would make, and refuses a second before instantiation, in its
    // sentence: one its bytes define beside the first, or the one memory
    // of a module its bytes define once and instantiate twice. A table
    // past its bound is the store's crossing, in the engine's words, which
    // name the size crossed and nothing of the guest's.
    for (name, error) in [
        (
            "extra_memory",
            "The reagent r:local.test:0.1.0 holds 2 memories, and the 0 libraries CYFR \
             verified in it allow at most 1.",
        ),
        (
            "memory_twice",
            "The reagent r:local.test:0.1.0 holds 2 memories, and the 0 libraries CYFR \
             verified in it allow at most 1.",
        ),
        (
            "wide_table",
            "Reagent instantiation failed: table minimum size of 20001 elements exceeds table \
             limits",
        ),
    ] {
        let job = guest(&hostile(name), "{}");
        let (_service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{name}");
        assert_eq!(fail.expect("a fail")["error"], error, "{name}");
    }
    // A refused growth answers the guest -1: it reaches the bounds exactly.
    let job = guest(&hostile("grower"), "{}");
    let (service, _frame, _fail) = failed(&job);
    assert_eq!(spelled(&service), json!({"pages": 1024, "table": 20000}));
}

#[test]
fn a_module_never_instantiated_makes_no_memory_and_an_imported_one_is_refused_uncounted() {
    // A module the reagent defines and never instantiates makes no memory:
    // the one its instantiation makes is what a reagent with no libraries
    // may hold, and it runs.
    let job = guest(&hostile("unused_module"), "{}");
    let (service, frame, fail) = failed(&job);
    assert_eq!(frame["clean"], true);
    assert!(fail.is_none(), "{fail:?}");
    assert_eq!(spelled(&service), json!({"ran": true}));
    // What a module it imports would make is not known before it is given
    // one: the runner refuses it before instantiation rather than guess.
    let job = guest(&hostile("imported_module"), "{}");
    let (service, frame, fail) = failed(&job);
    assert_eq!(frame["clean"], true);
    let fail = fail.expect("a fail");
    assert_eq!(
        fail["error"],
        "The reagent r:local.test:0.1.0 instantiates a module it imports, so the memories it \
         would hold cannot be counted before it runs; build it with every module it \
         instantiates inside it."
    );
    assert_eq!(fail["abandoned"], false);
    assert_eq!(service.ops(), ["attach", "fetch_artifact", "fail"]);
}

#[test]
fn a_memory_consent_below_the_default_or_above_it_bounds_growth_exactly_at_it() {
    // The node's max_memory_bytes, in 64 KiB pages, whatever it
    // is: below the default, the default, and above it.
    const MIB: u64 = 1024 * 1024;
    for consent in [8 * MIB, 64 * MIB, 128 * MIB] {
        let job = guest(&hostile("grower"), "{}").bound(json!({"max_memory_bytes": consent}));
        let (service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{consent}");
        assert!(fail.is_none(), "{consent}: {fail:?}");
        assert_eq!(
            spelled(&service),
            json!({"pages": consent / 65_536, "table": 20000}),
            "{consent}"
        );
    }
}

#[test]
fn the_store_holds_ten_tables_and_ten_instances_and_refuses_the_eleventh() {
    // Each guest makes its eleventh at its last core instance, the ten
    // before it held: the store refuses the first crossing, at the count
    // reached.
    for (name, words) in [
        (
            "many_tables",
            "resource limit exceeded: table count too high at 11",
        ),
        (
            "many_instances",
            "resource limit exceeded: instance count too high at 11",
        ),
    ] {
        let job = guest(&hostile(name), "{}");
        let (service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{name}");
        assert_eq!(
            fail.expect("a fail")["error"],
            format!("Reagent instantiation failed: {words}"),
            "{name}"
        );
        assert_eq!(
            service.ops(),
            ["attach", "fetch_artifact", "fail"],
            "{name}"
        );
    }
}

/// A job calling `function` of the reagent with two libraries composed
/// into it (`tests/wasm/embed`), its assignment saying `libraries`.
fn embedder(libraries: u64, function: &str, args: Value) -> Job {
    let mut job = Job::new(
        &format!("{TEST_WASM}/embed/embedder.wasm"),
        &call(&format!("api#{function}"), args),
    );
    job.libraries = libraries;
    job
}

#[test]
fn a_two_library_reagents_typed_call_into_each_library_answers() {
    // ema is the indicators library's, mean the stats library's, each
    // reached through the reagent's own typed export.
    for (function, args, answer) in [
        (
            "ema",
            json!({"series": [2.0, 4.0, 8.0], "period": 3}),
            json!([2.0, 3.0, 5.5]),
        ),
        ("mean", json!({"series": [1.0, 2.0, 3.0, 6.0]}), json!(3.0)),
    ] {
        let (service, frame, fail) = failed(&embedder(2, function, args));
        assert_eq!(frame["clean"], true, "{function}");
        assert!(fail.is_none(), "{function}: {fail:?}");
        assert_eq!(output(&service), answer, "{function}");
    }
}

#[test]
fn a_two_library_reagents_memories_hold_to_one_total_whichever_grows() {
    // Its three memories, each library's and its own, under one bound:
    // fill grows the indicators library's, then the stats library's, then
    // its own, a page at a time until refused. A refusal answers the guest
    // -1, so the run completes with the sizes reached, in pages.
    const BOUND: u64 = 8 * 1024 * 1024;
    let pages = BOUND / 65_536;
    let fill = |indicators: u32, stats: u32, own: u32| -> Vec<u64> {
        let job = embedder(
            2,
            "fill",
            json!({"indicators": indicators, "stats": stats, "embedder": own}),
        )
        .bound(json!({"max_memory_bytes": BOUND}));
        let (service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{indicators} {stats} {own}");
        assert!(fail.is_none(), "{indicators} {stats} {own}: {fail:?}");
        serde_json::from_value(output(&service)).expect("three sizes")
    };
    let initial = fill(0, 0, 0);
    assert!(initial.iter().sum::<u64>() < pages, "{initial:?}");
    // The indicators library grows first and reaches the bound exactly:
    // the others are left none.
    let first = fill(65_535, 65_535, 65_535);
    assert_eq!(
        first.iter().sum::<u64>(),
        pages,
        "{first:?} from {initial:?}"
    );
    assert_eq!(first[1..], initial[1..], "{first:?} from {initial:?}");
    // The stats library alone reaches the same total.
    let stats = fill(0, 65_535, 0);
    assert_eq!(
        stats.iter().sum::<u64>(),
        pages,
        "{stats:?} from {initial:?}"
    );
    assert_eq!(
        (stats[0], stats[2]),
        (initial[0], initial[2]),
        "{stats:?} from {initial:?}"
    );
}

#[test]
fn a_count_the_artifact_contradicts_is_refused_in_its_sentence() {
    // The reagent's bytes hold three memories: an assignment saying fewer
    // libraries than two is refused before anything of it is instantiated.
    for (libraries, words) in [
        (1, "the 1 library CYFR verified in it allows at most 2"),
        (0, "the 0 libraries CYFR verified in it allow at most 1"),
    ] {
        let job = embedder(libraries, "mean", json!({"series": [1.0]}));
        let (service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{libraries}");
        let fail = fail.expect("a fail");
        assert_eq!(
            fail["error"],
            format!("The reagent r:local.test:0.1.0 holds 3 memories, and {words}."),
            "{libraries}"
        );
        assert_eq!(fail["abandoned"], false, "{libraries}");
        assert_eq!(
            service.ops(),
            ["attach", "fetch_artifact", "fail"],
            "{libraries}"
        );
    }
    // The count is a ceiling: a reagent of one memory runs under two.
    let mut job = guest(&test_wasm("echo"), "{}");
    job.libraries = 2;
    let (service, _frame, fail) = failed(&job);
    assert!(fail.is_none(), "{fail:?}");
    assert_eq!(spelled(&service), json!({}));
}

#[test]
fn a_reagents_bytes_run_only_when_they_are_its_digest() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "fetch_artifact" => Reply::Ok(Value::String(prima::b64::encode(&support::bytes(
                &test_wasm("spin"),
            )))),
            _ => standard(call, job),
        }),
    );
    service.frame(SOON);
    assert_eq!(
        service.calls_of("fail")[0].args["outcome"]["error"],
        "Execution error: the reagent's bytes do not match its digest"
    );
}

#[test]
fn a_reagent_whose_bytes_are_not_answered_fails_to_fetch() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "fetch_artifact" => Reply::Error("not_found", json!({})),
            _ => standard(call, job),
        }),
    );
    service.frame(SOON);
    assert_eq!(
        service.calls_of("fail")[0].args["outcome"]["error"],
        "Execution error: the reagent's bytes could not be fetched"
    );
}

#[test]
fn a_close_cyfr_refuses_ends_the_runner_with_an_exit_naming_the_attempt() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "complete" => Reply::Error("lost", json!({})),
            _ => standard(call, job),
        }),
    );
    let exit = service.frame(SOON);
    assert_eq!(
        exit,
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
}

#[test]
fn an_attach_cyfr_refuses_leaves_the_attempt_open_and_ends_the_runner() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "attach" => Reply::Error("claim_expired", json!({})),
            _ => standard(call, job),
        }),
    );
    let exit = service.frame(SOON);
    assert_eq!(exit["type"], "exit");
    assert_eq!(exit["open"], json!([job.attempt]));
    assert_eq!(service.ops(), ["attach"]);
    assert_eq!(service.exit(SOON).code(), Some(1));
}

#[test]
fn an_attach_cyfr_answers_with_a_failure_has_closed_the_attempt() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "attach" => Reply::Error("failed", json!({"message": "the run was refused"})),
            _ => standard(call, job),
        }),
    );
    let complete = service.frame(SOON);
    assert_eq!(complete["type"], "complete");
    assert_eq!(complete["clean"], true);
    assert_eq!(service.ops(), ["attach"]);
}

#[test]
fn the_relays_end_ends_the_runner_with_an_exit_naming_what_it_held() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "fetch_artifact" => Reply::Close,
            _ => standard(call, job),
        }),
    );
    let exit = service.frame(SOON);
    assert_eq!(
        exit,
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
}

#[test]
fn a_runner_whose_standard_error_is_closed_ends_with_its_own_status_and_its_exit_frame() {
    // Its service has died: every log line's write fails. The runner logs
    // as each subtree completes and as its relay ends, and ends as it
    // would with its log read: 0 after a clean complete and its channel's
    // end, 1 with its exit frame after the relay's end.
    let mut service = Service::start_with_stderr_closed();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(&job, Box::new(standard));
    assert_eq!(service.frame(SOON)["type"], "complete");
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));

    let mut service = Service::start_with_stderr_closed();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "fetch_artifact" => Reply::Close,
            _ => standard(call, job),
        }),
    );
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
}

#[test]
fn the_relays_end_while_a_guest_runs_ends_the_runner_at_once() {
    // The guest spins and makes no call: only the relay's end tells the
    // runner it can reach nothing, well before the run's budget.
    let mut service = Service::start();
    let job = guest(&test_wasm("spin"), "{}");
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "fetch_artifact" => Reply::OkThenEnd(Value::String(prima::b64::encode(&job.reagent))),
            _ => standard(call, job),
        }),
    );
    let exit = service.frame(Duration::from_secs(10));
    assert_eq!(
        exit,
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
}

#[test]
fn a_relay_socket_the_runner_cannot_connect_to_ends_it_at_its_start_with_78() {
    // The runner connects before its filter, which allows no `connect`:
    // a socket nobody listens on ends it at once, before any assign.
    let dir = std::env::temp_dir().join(format!("cyfr-runner-unheard-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("a test folder");
    let socket = dir.join("nobody.sock");
    let mut service =
        Service::start_with(&[("RUNTIME_RELAY_SOCKET", socket.to_str().expect("a path"))]);
    assert_eq!(service.exit(SOON).code(), Some(78));
    assert!(
        service.errors().contains(&format!(
            "cyfr-runner: the relay socket {} cannot be connected",
            socket.display()
        )),
        "{}",
        service.errors()
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn the_runner_runs_under_its_own_two_filters() {
    // clone3's ENOSYS and the list (`cyfr_runner::filter`), on every thread,
    // above whatever filters this test itself runs under.
    let own = std::fs::read_to_string("/proc/self/status").expect("this test's status");
    let beneath: u32 = own
        .lines()
        .find_map(|line| line.strip_prefix("Seccomp_filters:"))
        .map_or(0, |count| count.trim().parse().expect("a count"));
    let service = Service::start();
    let pid = service.pid();
    support::eventually(|| {
        std::fs::read_dir(format!("/proc/{pid}/task")).map_or(0, Iterator::count) >= 4
    });
    for task in std::fs::read_dir(format!("/proc/{pid}/task")).expect("its threads") {
        let status = std::fs::read_to_string(task.expect("a thread").path().join("status"))
            .expect("its status");
        let field = |name: &str| {
            status
                .lines()
                .find_map(|line| line.strip_prefix(name).map(str::trim).map(str::to_owned))
        };
        assert_eq!(field("Seccomp:").as_deref(), Some("2"), "{status}");
        assert_eq!(
            field("Seccomp_filters:"),
            Some((beneath + 2).to_string()),
            "{status}"
        );
    }
}

#[test]
fn an_assignment_for_another_service_ends_the_runner_unread() {
    let mut service = Service::start_with(&[("RUNTIME_SERVICE_ID", "wrk_another")]);
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(&job, Box::new(standard));
    assert_eq!(service.exit(SOON).code(), Some(1));
    assert!(service.rest(Duration::from_millis(200)).is_empty());
    assert!(service.ops().is_empty());
}

#[test]
fn the_channels_end_while_a_subtree_runs_ends_the_runner_once_it_completes() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(&job, Box::new(standard));
    service.close_control();
    let complete = service.frame(SOON);
    assert_eq!(complete["type"], "complete");
    assert_eq!(service.exit(SOON).code(), Some(0));
}

#[test]
fn the_runner_sends_its_engine_event_and_its_storage_events_on_its_control_channel() {
    let mut service = Service::start();
    let job = probe("in-turn", json!({"ops": [{"exists": "notes/a.txt"}]}));
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "storage" => Reply::Ok(json!({"path": call.args["path"], "exists": true})),
            _ => standard(call, job),
        }),
    );
    let event = service.line(SOON);
    assert_eq!(
        event,
        json!({"v": 1, "type": "event", "name": "engine.authority_entered", "measurements": {},
               "metadata": {"execution_id": job.execution_id, "reference": job.reference}})
    );
    let mut storage = service.line(SOON);
    let duration = storage["measurements"]["duration_ms"].take();
    assert!(duration.is_u64(), "{duration}");
    assert_eq!(
        storage,
        json!({"v": 1, "type": "event", "name": "storage.call", "measurements": {"duration_ms": null},
               "metadata": {"entry_ref": job.reference, "action": "exists", "status": "ok"}})
    );
    assert_eq!(service.frame(SOON)["type"], "complete");
    assert_eq!(output(&service)["results"], json!([{"ok": {"flag": true}}]));
}

#[test]
fn a_guests_environment_is_the_defaults_its_call_came_with_and_nothing_else() {
    let given = r#"{"at":"https://gw.example","n":[1,"}"]}"#;
    for (defaults, held) in [
        (
            format!(r#","defaults":{given}"#),
            json!([format!("CYFR_DEFAULTS={given}")]),
        ),
        (String::new(), json!([])),
    ] {
        let call = format!(
            r#"{{"args":{{"ops":["environment"]}}{defaults},"function":"test:probe/api@0.1.0#in-turn"}}"#
        );
        let mut service = Service::start();
        service.assign(&Job::new(PROBE, &call), Box::new(standard));
        service.frame(SOON);
        let output = output(&service);
        assert_eq!(
            output["results"],
            json!([{"ok": {"paths": held}}]),
            "{output}"
        );
        service.close_control();
        let _ = service.exit(SOON);
    }
}

#[test]
fn a_denial_report_whose_answer_is_lost_is_sent_once_and_the_run_goes_on() {
    // record_denial is never asked again: its lost answer leaves it
    // uncertain, and the reagent is told it was refused all the same. The
    // runner reports its own refusal of a request's scheme.
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [{"secret": "PROBE_KEY"},
                       {"fetch": {"method": "get", "url": "ftp://api.example.test/a",
                                  "headers": [], "body": "", "fill": 0, "end": true}}]}),
    );
    service.assign(
        &job,
        Box::new(|call, job| match call.op.as_str() {
            "secret_get" => Reply::Ok(json!("the-value")),
            "record_denial" => Reply::Dropped,
            _ => standard(call, job),
        }),
    );
    let complete = service.frame(SOON);
    // What the report did is unknown, so the runner is not reused.
    assert_eq!(
        complete,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": false})
    );
    assert_eq!(service.calls_of("record_denial").len(), 1);
    let output = output(&service);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(results[0], json!({"ok": {"text": "the-value"}}), "{output}");
    assert_eq!(refusal(&results[1])["kind"], "scheme_blocked", "{output}");
    // Uncertain, never asked again: not lost after a second try.
    service.close_control();
    let _ = service.exit(SOON);
    assert!(
        service.errors().contains(&format!(
            "{}'s record_denial ended uncertain",
            job.execution_id
        )),
        "{}",
        service.errors()
    );
}

#[test]
fn a_renewal_whose_answer_is_lost_is_sent_again_and_the_run_goes_on() {
    // The one case that waits a whole lease tick (60 s): no setting exists
    // to shorten it.
    let mut service = Service::start();
    let mut job = guest(&test_wasm("spin"), "{}");
    job.timeout_ms = 62_000;
    let mut renewals = 0;
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "renew" => {
                renewals += 1;
                if renewals == 1 {
                    Reply::Dropped
                } else {
                    standard(call, job)
                }
            }
            _ => standard(call, job),
        }),
    );
    let complete = service.frame(Duration::from_secs(120));
    assert_eq!(complete["clean"], false);
    let renewals = service.calls_of("renew");
    assert_eq!(renewals.len(), 2);
    // Asked again under a fresh header: another nonce and signature, the
    // same body.
    assert_ne!(renewals[0].header, renewals[1].header);
    assert_eq!(renewals[0].args, renewals[1].args);
    let fail = &service.calls_of("fail")[0].args["outcome"];
    assert_eq!(fail["error"], "Execution timeout after 62000ms");
}

#[test]
fn a_reagent_importing_cyfr_host_interfaces_its_grant_lacks_runs_and_cyfr_refuses_each_call() {
    // Every reagent links every interface of cyfr:host: what its grant
    // reaches is CYFR's to decide, call by call. The probe imports them
    // all, instantiates and runs; CYFR refuses its storage, tool and token
    // calls, and each refusal reaches it in CYFR's own kind and words.
    let mut service = Service::start();
    let job = probe(
        "in-turn",
        json!({"ops": [{"exists": "notes/a.txt"}, {"tool": ["compendium", "search", "{}"]},
                       {"token": "github"}]}),
    );
    let refusals = [
        (
            "storage",
            "storage_path_denied",
            "Storage refused: notes/a.txt is outside the grant",
        ),
        (
            "tool_call",
            "tool_denied",
            "the tool is not among this node's tools",
        ),
        (
            "oauth_token",
            "connection_not_granted",
            "the named connection is none of the person's own vault entries",
        ),
    ];
    service.assign(
        &job,
        Box::new(
            move |call, job| match refusals.iter().find(|(op, _, _)| *op == call.op) {
                Some((_, kind, message)) => {
                    Reply::Error("guest_error", json!({"type": kind, "message": message}))
                }
                None => standard(call, job),
            },
        ),
    );
    let complete = service.frame(SOON);
    assert_eq!(
        complete,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true})
    );
    assert_eq!(
        service.ops(),
        [
            "attach",
            "fetch_artifact",
            "storage",
            "tool_call",
            "oauth_token",
            "complete"
        ]
    );
    let output = output(&service);
    let results = output["results"].as_array().expect("the results");
    assert_eq!(results.len(), refusals.len(), "{output}");
    for (result, (_, kind, message)) in results.iter().zip(refusals) {
        assert_eq!(
            refusal(result),
            &json!({"kind": kind, "message": message, "remediation": null}),
            "{output}"
        );
    }
}

// ============================================================================
// A document nested past the depth it is read to
// ============================================================================

use prima::json::MAX_DEPTH;
use prima::locus::envelope::MAX_ARGUMENT_VALUES;

#[test]
fn a_reagents_text_output_is_recorded_as_its_string_whatever_json_it_spells() {
    // nested_output answers its input's length in nested arrays, and
    // big_integer its input's length in nines: text spelling JSON nested
    // past the depth a guest's output is read to, and an integer past the
    // characters CYFR reads one to (`contracts/vectors/wire_json.json`). Each
    // is a reagent's `string`, written as one JSON string and recorded
    // whole, its text read for neither. A typed result nests no deeper
    // than the component model's types (100 levels), far under the bound,
    // and holds no integer past 20 digits, so no reagent's output meets
    // either bound.
    let past = |length: usize| format!("{:x<length$}", "");
    for (name, input, spelled) in [
        (
            "nested_output",
            past(MAX_DEPTH + 1),
            support::nested(MAX_DEPTH + 1),
        ),
        (
            "big_integer",
            past(prima::json::MAX_INTEGER_CHARS + 1),
            "9".repeat(prima::json::MAX_INTEGER_CHARS + 1),
        ),
    ] {
        let job = guest(&hostile(name), &input);
        let (service, frame, fail) = failed(&job);
        assert_eq!(
            frame,
            json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true}),
            "{name}: {}",
            service.errors()
        );
        assert!(fail.is_none(), "{name}: {fail:?}");
        assert_eq!(output(&service), Value::String(spelled), "{name}");
    }
}

#[test]
fn a_guests_output_past_the_room_its_close_carries_fails_its_attempt_in_its_sentence() {
    // The probe's echo answers its text. A complete's body, sealed, spans
    // at most `MAX_BODY_BYTES` (1 MiB of base64url, about 768 KiB of JSON):
    // an output of 700 KiB is recorded whole, and one of 800 KiB fails its
    // attempt, which CYFR records, its complete never posted.
    let run = |bytes: usize| {
        let job = probe("echo", json!({"text": "x".repeat(bytes)}));
        let mut service = Service::start();
        service.assign(&job, Box::new(standard));
        let frame = service.frame(SOON);
        (service, job, frame)
    };

    let (service, job, frame) = run(700 * 1024);
    assert_eq!(
        frame,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true})
    );
    assert!(service.calls_of("fail").is_empty(), "{:?}", service.ops());
    assert_eq!(
        output(&service).as_str().map(str::len),
        Some(700 * 1024),
        "{:?}",
        service.ops()
    );

    let (service, job, frame) = run(800 * 1024);
    assert_eq!(
        frame,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true})
    );
    assert!(
        service.calls_of("complete").is_empty(),
        "{:?}",
        service.ops()
    );
    assert_eq!(
        service.calls_of("fail")[0].args["outcome"],
        json!({"attempt": job.attempt, "execution_id": job.execution_id, "fence": 2,
               "abandoned": false, "status": "failed", "uncertain": [],
               "error": "Reagent returned output too large to record: its close is past the \
                         1048576 bytes a host call carries, about 768 KiB of JSON"})
    );
}

#[test]
fn an_output_of_more_values_than_cyfr_reads_fails_its_attempt_in_its_sentence() {
    let most = MAX_ARGUMENT_VALUES;
    let output = |values: usize| format!("[{}]", vec!["0"; values - 1].join(","));
    let fits = cyfr_runner::attempt::recorded(&output(most)).expect("an output");
    let fits = serde_json::to_value(fits).expect("JSON");
    assert_eq!(fits.as_array().map(Vec::len), Some(most - 1));
    assert_eq!(
        cyfr_runner::attempt::recorded(&output(most + 1)).unwrap_err(),
        format!("Reagent returned more to record than {most} values")
    );
}

#[test]
fn a_host_answer_at_the_depth_bound_is_read_and_one_past_it_ends_the_attempt() {
    // An answer nested past the bound ends its attempt in a sentence, and
    // the runner goes on: its fetch's answer here, `{"v":5,"ok":[...]}`.
    for (depth, error) in [
        (
            MAX_DEPTH,
            "Execution error: the reagent's bytes could not be fetched".to_owned(),
        ),
        (
            MAX_DEPTH + 1,
            format!(
                "Execution error: CYFR's answer to fetch_artifact is nested deeper than {MAX_DEPTH} levels"
            ),
        ),
    ] {
        let mut service = Service::start();
        let job = guest(&test_wasm("echo"), "{}");
        let answer = format!(r#"{{"v":5,"ok":{}}}"#, support::nested(depth - 1));
        service.assign(
            &job,
            Box::new(move |call, job| match call.op.as_str() {
                "fetch_artifact" => Reply::Plain(answer.clone().into_bytes()),
                _ => standard(call, job),
            }),
        );
        let frame = service.frame(SOON);
        assert_eq!(frame["type"], "complete", "{depth}");
        assert_eq!(
            service.calls_of("fetch_artifact").len(),
            1,
            "never asked again"
        );
        assert_eq!(
            service.calls_of("fail")[0].args["outcome"]["error"],
            error,
            "{depth}"
        );
        service.close_control();
        assert_eq!(service.exit(SOON).code(), Some(0), "{depth}");
    }
}

#[test]
fn a_control_line_nested_past_the_depth_bound_is_refused_and_the_runner_goes_on() {
    let mut service = Service::start();
    // Read at the bound (and refused for its missing version), refused
    // unread one past it; neither ends the runner.
    for depth in [MAX_DEPTH, MAX_DEPTH + 1] {
        let line = format!(r#"{{"x":{}}}"#, support::nested(depth - 1));
        service.send_line(format!("{line}\n").as_bytes());
    }
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(&job, Box::new(standard));
    assert_eq!(service.frame(SOON)["type"], "complete");
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
    let errors = service.errors();
    assert!(errors.contains("not a frame: BadVersion"), "{errors}");
    assert!(errors.contains("not a frame: Malformed"), "{errors}");
}

#[test]
fn a_relay_frame_nested_past_the_depth_bound_closes_the_relay_and_ends_the_runner_in_order() {
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    let frame = format!(r#"{{"v":1,"x":{}}}"#, support::nested(MAX_DEPTH));
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "fetch_artifact" => Reply::Frame(frame.clone().into_bytes()),
            _ => standard(call, job),
        }),
    );
    let exit = service.frame(SOON);
    assert_eq!(
        exit,
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
}

/// The vector's frames the runner refuses before it reads whose they are,
/// each with the code its `close` names.
fn refused_frames() -> Vec<(String, String)> {
    let v = support::fixture("runner_relay.json");
    let cases: Vec<(String, String)> = v["refusals"]
        .as_array()
        .expect("the refusals")
        .iter()
        .filter(|case| {
            case["receiver"] == "runner"
                && case.get("field").is_none()
                && ["malformed", "bad_version", "unknown_kind"]
                    .contains(&case["reason"].as_str().unwrap_or(""))
        })
        .filter_map(|case| {
            Some((
                case["json"].as_str()?.to_owned(),
                case["reason"].as_str()?.to_owned(),
            ))
        })
        .collect();
    assert!(cases.len() >= 5, "{cases:?}");
    cases
}

/// The vector's frame without its version, and the code it is refused
/// with.
fn without_version() -> (String, String) {
    refused_frames()
        .into_iter()
        .find(|(json, _code)| {
            serde_json::from_str::<Value>(json).is_ok_and(|frame| frame.get("v").is_none())
        })
        .expect("a frame without its version")
}

#[test]
fn a_frame_the_runner_refuses_is_answered_with_a_close_naming_its_code_and_nothing_after_it() {
    // The vectors' frames the runner refuses before it reads whose they
    // are: each is refused on any channel, this job's too.
    for (json, code) in refused_frames() {
        let mut service = Service::start();
        let job = guest(&test_wasm("echo"), "{}");
        let frame = json.clone().into_bytes();
        service.assign(
            &job,
            Box::new(move |call, job| match call.op.as_str() {
                "fetch_artifact" => Reply::Frame(frame.clone()),
                _ => standard(call, job),
            }),
        );
        assert_eq!(
            service.frame(SOON),
            json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]}),
            "{json}"
        );
        let status = service.exit(SOON);
        assert_eq!(
            status.code(),
            Some(1),
            "{json}: {status}; stderr: {}",
            service.errors()
        );
        support::eventually(|| {
            service
                .relay_ended
                .load(std::sync::atomic::Ordering::SeqCst)
        });
        let frames = service.frames.lock().expect("the frames").clone();
        let at = frames
            .iter()
            .position(|frame| frame["kind"] == "close")
            .unwrap_or_else(|| panic!("{json}: no close in {frames:?}"));
        assert_eq!(frames[at]["reason"], code.as_str(), "{json}");
        assert_eq!(
            at,
            frames.len() - 1,
            "{json}: sent after its close: {:?}",
            &frames[at + 1..]
        );
    }
}

#[tokio::test]
async fn a_refused_frames_close_is_written_before_anything_hears_the_relay_closed_however_late_the_service_reads()
 {
    // The runner ends on hearing its relay closed, through `closed` or a
    // call answered none: the close a refused frame is answered with is
    // written before either. The service reads nothing more until the
    // relay has closed its places, through a pipe of one byte, so the
    // relay's writer is held in its first frame, a call the service never
    // answers. Every place is held, so the relay closing its places is a
    // waiter's answer, none; the relay does that first as it closes, and
    // this runtime runs one task at a time.
    use cyfr_runner::host::Post as _;
    use cyfr_runner::relay::{MAX_CALLS, Relay};
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let attempt = "att_read-late";
    let (json, code) = without_version();
    let (ours, theirs) = tokio::io::duplex(1);
    let (reader, writer) = tokio::io::split(theirs);
    let relay = Relay::start(reader, writer);
    relay.bind(attempt).await.expect("bound");
    let (mut service_reads, mut service_writes) = tokio::io::split(ours);
    let op = Callback::Renew;
    let mut held = Vec::new();
    for _ in 1..MAX_CALLS {
        held.push(relay.poster(attempt).place(op).await.expect("a place"));
    }
    let mut poster = relay.poster(attempt);
    let place = poster.place(op).await.expect("a place");
    let mut call = Box::pin(poster.post(op, "v1 header".to_owned(), b"body".to_vec(), place));
    // The call's frame's first byte: the call is queued, its writer held.
    let mut wire = vec![0u8; 1];
    service_reads
        .read_exact(&mut wire)
        .await
        .expect("the call's first byte");
    let mut frame = u32::try_from(json.len())
        .expect("small")
        .to_be_bytes()
        .to_vec();
    frame.extend_from_slice(json.as_bytes());
    service_writes.write_all(&frame).await.expect("the frame");
    assert!(
        relay.poster(attempt).place(op).await.is_none(),
        "a place past every place held"
    );
    let answered = tokio::select! {
        biased;
        answer = &mut call => Some(answer),
        () = std::future::ready(()) => None,
    };
    assert_eq!(
        answered, None,
        "the call heard the relay closed before its close was written"
    );
    let said = tokio::select! {
        biased;
        () = relay.closed() => true,
        () = std::future::ready(()) => false,
    };
    assert!(
        !said,
        "the relay said it closed before its close was written"
    );
    // The service reads: the call, then the close; then the relay closes.
    let mut frames = Vec::new();
    loop {
        while wire.len() >= 4 {
            let length = u32::from_be_bytes(wire[..4].try_into().expect("four")) as usize;
            if wire.len() < 4 + length {
                break;
            }
            let frame: Value = serde_json::from_slice(&wire[4..4 + length]).expect("a frame");
            frames.push(frame);
            wire.drain(..4 + length);
        }
        if frames.len() == 2 {
            break;
        }
        let mut piece = [0u8; 256];
        let read = service_reads.read(&mut piece).await.expect("the wire");
        assert!(read > 0, "the wire ended after {frames:?}");
        wire.extend_from_slice(&piece[..read]);
    }
    relay.closed().await;
    assert_eq!(call.await, None);
    assert_eq!(frames[0]["kind"], "host_call", "{frames:?}");
    assert_eq!(
        frames[1],
        json!({"v": cyfr_runner::relay::VERSION, "attempt": attempt, "seq": 1, "kind": "close", "reason": code})
    );
    assert!(wire.is_empty(), "{} bytes after the close", wire.len());
    drop(held);
}

#[test]
fn a_service_that_sends_a_refused_frame_and_goes_away_unread_does_not_hold_the_runners_end() {
    // The runner's close is written to no one: the write fails, the relay
    // says it closed, and the runner ends as it does after a close
    // written.
    let (json, _code) = without_version();
    let mut service = Service::start();
    let job = guest(&test_wasm("echo"), "{}");
    let frame = json.into_bytes();
    service.assign(
        &job,
        Box::new(move |call, job| match call.op.as_str() {
            "fetch_artifact" => Reply::FrameThenGone(frame.clone()),
            _ => standard(call, job),
        }),
    );
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "exit", "runner": support::RUNNER, "open": [job.attempt]})
    );
    assert_eq!(service.exit(SOON).code(), Some(1));
}

#[test]
fn a_frame_of_the_runners_own_sent_to_it_is_logged_ignored_and_the_runner_goes_on() {
    let v = support::fixture("runner_control.json");
    let mut lines: Vec<String> = v["valid"]
        .as_array()
        .expect("the valid lines")
        .iter()
        .filter(|case| case["sender"] == "runner")
        .map(|case| case["line"].as_str().expect("a line").to_owned())
        .collect();
    assert!(lines.len() >= 5, "{lines:?}");
    lines.push(
        v["events"]["valid"][0]["line"]
            .as_str()
            .expect("an event line")
            .to_owned(),
    );
    let mut service = Service::start();
    for line in &lines {
        let line = if line.ends_with('\n') {
            line.clone()
        } else {
            format!("{line}\n")
        };
        service.send_line(line.as_bytes());
    }
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(&job, Box::new(standard));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true})
    );
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
    let errors = service.errors();
    let ignored: Vec<&str> = errors
        .lines()
        .filter(|line| line.starts_with("cyfr-runner: the service sent a "))
        .collect();
    // Each line names the frame's type as its line spells it, and nothing
    // of its members.
    let expected: Vec<String> = lines
        .iter()
        .map(|line| {
            let frame: Value = serde_json::from_str(line).expect("a JSON line");
            let kind = frame["type"].as_str().expect("a type");
            format!("cyfr-runner: the service sent a {kind} frame; ignored")
        })
        .collect();
    assert_eq!(ignored, expected, "{errors}");
}

#[test]
fn the_relays_reader_refuses_a_frame_past_the_depth_bound_unread() {
    // Read at the bound on the stack every reader of the runner has.
    support::deep_stack(relay_frames_at_the_bound);
}

fn relay_frames_at_the_bound() {
    use cyfr_runner::relay::{Channel, Refusal};
    for (depth, refusal) in [
        (MAX_DEPTH, Refusal::BadVersion),
        (MAX_DEPTH + 1, Refusal::Malformed),
    ] {
        let json = format!(r#"{{"x":{}}}"#, support::nested(depth - 1));
        let mut frame = u32::try_from(json.len())
            .expect("a frame")
            .to_be_bytes()
            .to_vec();
        frame.extend_from_slice(json.as_bytes());
        let mut channel = Channel::new("att_test").expect("a channel");
        assert_eq!(channel.decode(&frame), Err(refusal), "{depth}");
    }
}

// ============================================================================
// The lease watch
// ============================================================================

use crate::support::Scripted;
use cyfr_runner::attempt::{Renewal, renew, watch};

fn scripted(script: support::Script) -> Scripted {
    Scripted {
        job: guest(&test_wasm("echo"), "{}"),
        script,
        calls: Vec::new(),
    }
}

#[tokio::test(start_paused = true)]
async fn a_renewal_pushes_the_watch_out_to_the_lease_cyfr_answered() {
    let mut post = scripted(Box::new(|call, _job| {
        Reply::Ok(json!({ call.attempt.clone(): {"lease_until": 5_000} }))
    }));
    let caller = support::caller(&post.job);
    let attempt = post.job.attempt.clone();
    assert_eq!(
        renew(&mut post, &caller, &attempt, 1_000, 500).await,
        Renewal::Renewed(5_000)
    );
    assert_eq!(post.calls[0].args, json!({"attempts": [attempt]}));
}

#[tokio::test(start_paused = true)]
async fn a_renewal_cyfr_refuses_lapses_the_watch_at_once_inside_the_lease_last_held() {
    let mut post = scripted(Box::new(|call, _job| {
        Reply::Ok(json!({ call.attempt.clone(): "lost" }))
    }));
    let caller = support::caller(&post.job);
    let attempt = post.job.attempt.clone();
    assert_eq!(
        renew(&mut post, &caller, &attempt, 10_000, 500).await,
        Renewal::Lapsed
    );
    // The same job's keys, answered with CYFR's own refusal.
    let mut post = Scripted {
        job: post.job.clone(),
        script: Box::new(|_call, _job| Reply::Error("lost", json!({}))),
        calls: Vec::new(),
    };
    assert_eq!(
        renew(&mut post, &caller, &attempt, 10_000, 500).await,
        Renewal::Lapsed
    );
}

#[tokio::test(start_paused = true)]
async fn a_store_that_cannot_answer_is_tolerated_only_while_the_lease_last_held_holds() {
    let mut post = scripted(Box::new(|_call, _job| {
        Reply::Error("unavailable", json!({}))
    }));
    let caller = support::caller(&post.job);
    let attempt = post.job.attempt.clone();
    assert_eq!(
        renew(&mut post, &caller, &attempt, 1_000, 999).await,
        Renewal::Held
    );
    assert_eq!(
        renew(&mut post, &caller, &attempt, 1_000, 1_000).await,
        Renewal::Lapsed
    );
}

#[tokio::test(start_paused = true)]
async fn a_host_that_does_not_answer_lapses_the_watch_whatever_the_lease_last_held() {
    let mut post = scripted(Box::new(|_call, _job| Reply::Dropped));
    let caller = support::caller(&post.job);
    let attempt = post.job.attempt.clone();
    assert_eq!(
        renew(&mut post, &caller, &attempt, u64::MAX, 0).await,
        Renewal::Lapsed
    );
    // renew is asked once more after a lost answer, then lost.
    assert_eq!(post.calls.len(), 2);
}

#[tokio::test(start_paused = true)]
async fn a_renewal_answer_naming_no_lease_for_the_attempt_lapses_the_watch() {
    // No lease at all, another attempt's lease, and this attempt named
    // without one: each a refusal, inside the lease last held.
    for answer in [
        json!({}),
        json!({"att_another": {"lease_until": u64::MAX >> 12}}),
        json!({"att_test-attempt": {}}),
    ] {
        let given = answer.clone();
        let mut post = scripted(Box::new(move |call, _job| {
            let mut answer = given.clone();
            if let Some(named) = answer
                .as_object_mut()
                .and_then(|a| a.remove("att_test-attempt"))
            {
                answer[call.attempt.as_str()] = named;
            }
            Reply::Ok(answer)
        }));
        let caller = support::caller(&post.job);
        let attempt = post.job.attempt.clone();
        assert_eq!(
            renew(&mut post, &caller, &attempt, u64::MAX, 0).await,
            Renewal::Lapsed,
            "{answer}"
        );
        // The watch ends at its first renewal: asked once, a tick in.
        let started = tokio::time::Instant::now();
        watch(&mut post, &caller, &attempt, u64::MAX).await;
        assert_eq!(started.elapsed(), Duration::from_secs(60), "{answer}");
        assert_eq!(post.calls.len(), 2, "{answer}");
    }
}

#[tokio::test(start_paused = true)]
async fn the_watch_renews_every_minute_until_its_lease_lapses() {
    let mut renewals = 0;
    let mut post = scripted(Box::new(move |call, _job| {
        renewals += 1;
        if renewals < 3 {
            Reply::Ok(json!({ call.attempt.clone(): {"lease_until": u64::MAX >> 12} }))
        } else {
            Reply::Error("lost", json!({}))
        }
    }));
    let caller = support::caller(&post.job);
    let attempt = post.job.attempt.clone();
    let started = tokio::time::Instant::now();
    watch(&mut post, &caller, &attempt, 0).await;
    assert_eq!(started.elapsed(), Duration::from_secs(180));
    assert_eq!(post.calls.len(), 3);
}

// ============================================================================
// The classifier, through the binary
// ============================================================================

/// A feature vector case's bytes: its file's, or its `hex`.
fn case_bytes(case: &Value) -> Vec<u8> {
    match (case["path"].as_str(), case["hex"].as_str()) {
        (Some(path), None) => support::bytes(path),
        (None, Some(hex)) => (0..hex.len())
            .step_by(2)
            .map(|at| u8::from_str_radix(&hex[at..at + 2], 16).expect("hex"))
            .collect(),
        _ => panic!("a case names a path or hex bytes: {case}"),
    }
}

/// The feature vector's sentence `name` for the reagent of `digest`.
fn sentence(v: &Value, name: &str, digest: &str) -> String {
    v["sentences"][name]
        .as_str()
        .expect("a sentence")
        .replace("{digest}", digest)
}

#[test]
fn a_reagent_is_refused_for_a_feature_for_invalid_bytes_or_by_the_engines_compile() {
    let v = support::fixture("reagent_features.json");
    let refused: Vec<&str> = cyfr_runner::engine::REFUSED
        .iter()
        .map(|(name, _)| *name)
        .collect();
    // Policy-refused: valid only with a feature the runner's engine
    // refuses, each case of the vector's such feature, by its file or its
    // bytes.
    let cases: Vec<&Value> = v["cases"]
        .as_array()
        .expect("the cases")
        .iter()
        .filter(|case| {
            case["outcome"] == "reagent_feature_refused"
                && refused.contains(&case["feature"].as_str().unwrap_or(""))
        })
        .collect();
    assert!(cases.len() >= 8, "{cases:?}");
    for case in cases {
        let why = case["why"].as_str().expect("a why");
        let mut job = guest(&test_wasm("echo"), "{}");
        job.reagent = case_bytes(case);
        let (service, _frame, fail) = failed(&job);
        assert_eq!(
            fail.expect("a fail")["error"],
            sentence(&v, "reagent_feature_refused", &job.digest()),
            "{why}"
        );
        assert_eq!(service.ops(), ["attach", "fetch_artifact", "fail"], "{why}");
    }
    // Invalid: no WebAssembly with any feature.
    let mut job = guest(&test_wasm("echo"), "{}");
    job.reagent = b"not wasm".to_vec();
    let (_service, _frame, fail) = failed(&job);
    assert_eq!(
        fail.expect("a fail")["error"],
        sentence(&v, "reagent_invalid", &job.digest())
    );
    // Admitted, and not compiled: a core module is valid WebAssembly.
    let job = guest(&test_wasm("math"), "{}");
    let (_service, _frame, fail) = failed(&job);
    let error = fail.expect("a fail")["error"]
        .as_str()
        .expect("a sentence")
        .to_owned();
    assert!(error.starts_with("Reagent compilation failed: "), "{error}");
    assert!(
        error.ends_with(". Ensure the reagent is compiled as a WASI P2 Component Model binary."),
        "{error}"
    );
}

#[test]
fn a_reagent_using_threads_is_refused_in_prima_s_sentence() {
    // An atomic instruction and a shared memory, each the threads feature
    // (`contracts/vectors/reagent_features.json`), refused as Prima refuses
    // it at admission.
    let v = support::fixture("reagent_features.json");
    let mut refused = Vec::new();
    for case in v["cases"].as_array().expect("the cases") {
        if case["feature"] != "threads" {
            continue;
        }
        let path = case["path"]
            .as_str()
            .expect("a threads case names its file");
        refused.push(path.to_owned());
        let job = guest(path, "{}");
        let (_service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{path}");
        assert_eq!(
            fail.expect("a fail")["error"],
            sentence(&v, "reagent_feature_refused", &job.digest()),
            "{path}"
        );
    }
    assert_eq!(refused.len(), 2, "{refused:?}");
}

#[test]
fn every_admitted_case_of_the_feature_vector_compiles_and_runs_in_the_runners_engine() {
    // Every case the vector admits, each run: the engine refuses no more
    // than Prima admits. A component compiles and instantiates, and its
    // call returns or traps; a core module is admitted and is no component
    // to run, and the engine's compile refuses it in its own words. The
    // cases whose answers are known are checked for them. The embedding
    // fixture runs as its assignment would run it, under its two
    // libraries, and is called by a function of its own.
    let v = support::fixture("reagent_features.json");
    let mut admitted = Vec::new();
    for case in v["cases"].as_array().expect("the cases") {
        if case["outcome"] != "admitted" {
            continue;
        }
        let path = case["path"]
            .as_str()
            .expect("an admitted case names its file");
        let name = std::path::Path::new(path)
            .file_stem()
            .and_then(std::ffi::OsStr::to_str)
            .expect("a file name");
        admitted.push(name.to_owned());
        let job = if name == "embedder" {
            embedder(2, "mean", json!({"series": [2.0, 4.0]}))
        } else {
            guest(path, "{}")
        };
        let (service, frame, fail) = failed(&job);
        assert_eq!(frame["clean"], true, "{name}");
        if !wasmtime::wasmparser::Parser::is_component(&job.reagent) {
            let error = fail.expect("a fail")["error"].clone();
            assert!(
                error
                    .as_str()
                    .is_some_and(|error| error.starts_with("Reagent compilation failed: ")),
                "{name}: {error}"
            );
            continue;
        }
        if let Some(fail) = &fail {
            let error = fail["error"].as_str().expect("a sentence");
            assert!(
                error.starts_with("Reagent call failed for "),
                "{name} did not run: {error}"
            );
        }
        match name {
            "wide_arithmetic" => {
                assert!(fail.is_none(), "{fail:?}");
                assert_eq!(spelled(&service), json!({"carried": true}));
            }
            // It answers the empty text: the call returned from the guest,
            // and the runner wrote its answer.
            "sync_lift" => {
                assert!(fail.is_none(), "{fail:?}");
                assert_eq!(output(&service), json!(""));
            }
            "embedder" => {
                assert!(fail.is_none(), "{fail:?}");
                assert_eq!(output(&service), json!(3.0));
            }
            _ => {}
        }
    }
    for known in ["sync_lift", "wide_arithmetic", "math", "embedder"] {
        assert!(admitted.iter().any(|name| name == known), "{known}");
    }
}

#[test]
fn a_digest_whose_compile_failed_is_fetched_and_compiled_again_by_its_next_attempt() {
    // math.wasm is admitted and is no component, so its every compile
    // fails. A compile kept would spare the next attempt its fetch, as one
    // that compiled is.
    let mut service = Service::start();
    let first = guest(&test_wasm("math"), "{}");
    service.assign(&first, Box::new(standard));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": first.execution_id, "clean": true})
    );
    let second = first.child(&test_wasm("math"), &compute("{}"));
    first
        .family
        .lock()
        .expect("the family")
        .push(second.clone());
    service.send_line(&cyfr_runner::control::encode(&second.assign()).expect("an assign"));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": second.execution_id, "clean": true})
    );
    let attempts = |op: &str| -> Vec<String> {
        service
            .calls_of(op)
            .into_iter()
            .map(|call| call.attempt)
            .collect()
    };
    let both = [first.attempt.clone(), second.attempt.clone()];
    assert_eq!(attempts("fetch_artifact"), both);
    assert_eq!(attempts("fail"), both);
    let errors: Vec<Value> = service
        .calls_of("fail")
        .into_iter()
        .map(|call| call.args["outcome"]["error"].clone())
        .collect();
    assert_eq!(errors[0], errors[1]);
    assert!(
        errors[1]
            .as_str()
            .is_some_and(|error| error.starts_with("Reagent compilation failed: ")),
        "{errors:?}"
    );
}

// ============================================================================
// What a guest can make the runner hold or write
// ============================================================================

/// The most resident memory a runner (built for its tests) holds while a
/// guest floods it with events: what it holds running an ordinary reagent,
/// and room besides.
const FLOOD_RESIDENT_KIB: u64 = 192 * 1024;

#[test]
fn a_guest_flooding_its_events_is_paced_and_its_close_follows_its_fail() {
    // The probe writes forever on a node consenting no request bytes: each
    // write is refused in its first poll, before any host call, and is one
    // `storage.call` event.
    let mut service = Service::start();
    let first = warmed(&mut service, Box::new(standard));
    let mut job = first
        .child(
            PROBE,
            &call(
                "test:probe/api@0.1.0#repeat",
                json!({"op": {"write-filled": ["flood.bin", 1]}, "times": 1u64 << 50}),
            ),
        )
        .bound(json!({"max_request_size": 0}));
    job.timeout_ms = 3_000;
    assign_next(&mut service, &first, &job);
    let pid = service.pid();
    let mut highest = 0;
    let mut events = 0u64;
    let mut failed_at = None;
    let frame = loop {
        highest = highest.max(support::resident_kib(pid));
        if failed_at.is_none() && !service.calls_of("fail").is_empty() {
            failed_at = Some(std::time::Instant::now());
        }
        let line = service.line(SOON);
        if line["type"] != "event" {
            break line;
        }
        events += 1;
    };
    let closed = failed_at.map(|at| at.elapsed()).unwrap_or_default();
    eprintln!(
        "flood: {events} events, at most {highest} KiB resident, complete {closed:?} after fail"
    );
    assert_eq!(frame["type"], "complete", "{frame}");
    assert!(events > 1, "the guest's events reached the service");
    assert!(
        highest < FLOOD_RESIDENT_KIB,
        "the runner held {highest} KiB, past {FLOOD_RESIDENT_KIB}"
    );
    // The close waits behind at most the queue's lines.
    assert!(
        closed < Duration::from_secs(2),
        "complete came {closed:?} after fail"
    );
    assert_eq!(
        service.calls_of("fail")[0].args["outcome"]["error"],
        "Execution timeout after 3000ms"
    );
    assert_eq!(
        service.ops(),
        ["attach", "fetch_artifact", "complete", "attach", "fail"]
    );
    // Past the runner's events' budget an event is dropped and noted: the
    // first in a line of its own, the rest counted at the attempt's end.
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
    let errors = service.errors();
    let said: Vec<&str> = errors
        .lines()
        .filter(|line| line.contains("past the runner's budget"))
        .collect();
    assert_eq!(said.len(), 2, "{errors}");
    assert_eq!(
        said[0],
        format!(
            "cyfr-runner: {}'s events are past the runner's budget of {} at once and {} a \
             second; the event storage.call and the rest past it are not sent",
            job.execution_id,
            cyfr_runner::control::EVENT_BURST,
            cyfr_runner::control::EVENTS_PER_SECOND
        ),
        "{errors}"
    );
    let more: u64 = said[1]
        .strip_prefix(&format!(
            "cyfr-runner: {} logged an event past the runner's budget ",
            job.execution_id
        ))
        .and_then(|rest| rest.strip_suffix(" more times"))
        .and_then(|count| count.parse().ok())
        .unwrap_or_else(|| panic!("{errors}"));
    assert!(more > 0, "{errors}");
}

#[test]
fn a_guest_causing_one_log_line_after_another_is_logged_once_with_a_count() {
    // The probe asks forever for a secret by a name carrying a control
    // byte: each read is refused unreported, and is one line the runner
    // would log.
    let mut service = Service::start();
    let first = warmed(&mut service, Box::new(standard));
    let mut job = first.child(
        PROBE,
        &call(
            "test:probe/api@0.1.0#repeat",
            json!({"op": {"secret": "PROBE\nKEY"}, "times": 1u64 << 50}),
        ),
    );
    job.timeout_ms = 1_000;
    assign_next(&mut service, &first, &job);
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": false})
    );
    assert_eq!(
        service.calls_of("fail")[0].args["outcome"]["error"],
        "Execution timeout after 1000ms"
    );
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
    let errors = service.errors();
    let named: Vec<&str> = errors
        .lines()
        .filter(|line| line.contains("no field name"))
        .collect();
    assert_eq!(named.len(), 2, "{errors}");
    assert_eq!(
        named[0],
        format!(
            "cyfr-runner: {} asked for a secret by a name that is no field name",
            job.reference
        ),
        "{errors}"
    );
    assert!(
        named[1].starts_with(&format!(
            "cyfr-runner: {} logged a name that is no field name ",
            job.execution_id
        )) && named[1].ends_with(" more times"),
        "{errors}"
    );
    assert_eq!(
        service.ops(),
        ["attach", "fetch_artifact", "complete", "attach", "fail"]
    );
    assert!(errors.len() < 4096, "{} bytes of log", errors.len());
}

// ============================================================================
// Compiles, budgets and the engine's own refusals
// ============================================================================

#[test]
fn a_budget_ends_its_attempt_whatever_the_compile_thread_is_doing() {
    // slow_validate takes seconds to validate and compile; nothing of that
    // runs on the runner's own thread, so the budget ends the run on time
    // and the runner is not reused.
    let mut service = Service::start();
    let mut job = guest(&hostile("slow_validate"), "{}");
    job.timeout_ms = 300;
    let started = std::time::Instant::now();
    service.assign(&job, Box::new(standard));
    let complete = service.frame(SOON);
    let took = started.elapsed();
    eprintln!("slow_validate: closed {took:?} after its assign under a 300 ms budget");
    assert_eq!(
        complete,
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": false})
    );
    assert_eq!(
        service.calls_of("fail")[0].args["outcome"]["error"],
        "Execution timeout after 300ms"
    );
    assert!(
        took < Duration::from_secs(3),
        "the close came after {took:?}"
    );
}

#[test]
fn a_node_consenting_no_memory_runs_nothing_and_fetches_nothing() {
    let v = support::fixture("authority_wire.json");
    let zero = v["read"]
        .as_array()
        .expect("read")
        .iter()
        .find(|case| case["limits"]["max_memory_bytes"] == 0)
        .expect("a case consenting no memory");
    let mut job = guest(&test_wasm("echo"), "{}");
    job.authority = zero["authority"].clone();
    let (service, frame, fail) = failed(&job);
    assert_eq!(frame["type"], "complete");
    assert_eq!(service.ops(), ["attach", "fail"]);
    assert_eq!(
        fail.expect("a fail")["error"],
        "Execution error: the engine raised an internal error"
    );
}

// ============================================================================
// What a guest can reach
// ============================================================================

#[test]
fn sockets_are_refused_to_every_reagent() {
    let job = guest(&hostile("socket_probe"), "{}");
    let (service, frame, fail) = failed(&job);
    assert_eq!(frame["clean"], true);
    assert!(fail.is_none(), "{fail:?}");
    // "01" is wasi:sockets/network's access-denied.
    assert_eq!(spelled(&service), json!({"tcp": "01", "udp": "01"}));
}

#[test]
fn a_guest_reads_no_input_arguments_or_environment_and_its_writes_reach_no_channel_or_log() {
    // cli_probe writes its input and a newline to its standard output and
    // again to its standard error: here a close of its own attempt, marked
    // forged. In this build the runner's standard input and output are its
    // control channel, so a write that reached them would be read as the
    // attempt's close, and the runner's environment holds its RUNTIME_
    // variables. The same probe reads and writes what a context holds
    // (engine.rs's the_cli_probe_reads_and_writes_what_its_context_holds).
    let mut service = Service::start();
    let mut job = guest(&hostile("cli_probe"), "");
    let forged = json!({"v": 1, "type": "complete", "execution_id": job.execution_id,
                        "clean": false, "forged": true});
    job.input = compute(&forged.to_string()).into_bytes();
    service.assign(&job, Box::new(standard));
    assert_eq!(
        service.frame(SOON),
        json!({"v": 1, "type": "complete", "execution_id": job.execution_id, "clean": true})
    );
    assert_eq!(
        spelled(&service),
        json!({"stdin": "closed", "stdout": "ok", "stderr": "ok", "args": 0, "env": 0})
    );
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
    let rest = service.rest(SOON);
    assert!(
        rest.iter().all(|line| line.get("forged").is_none()),
        "{rest:?}"
    );
    assert!(!service.errors().contains("forged"), "{}", service.errors());
}

#[test]
fn a_reagent_importing_wasis_own_http_is_refused_at_instantiation() {
    let job = guest(&hostile("http_probe"), "{}");
    let (service, frame, fail) = failed(&job);
    assert_eq!(frame["clean"], true);
    // The engine's refusal of an import no linker defines: the import, and
    // the first of its exports it looked for and found missing.
    assert_eq!(
        fail.expect("a fail")["error"],
        "Reagent instantiation failed: component imports instance `wasi:http/types@0.2.0`, \
         but a matching implementation was not found in the linker: instance export \
         `outgoing-request` has the wrong type: resource implementation is missing"
    );
    assert_eq!(service.ops(), ["attach", "fetch_artifact", "fail"]);
}

// ============================================================================
// The runner's descriptors
// ============================================================================

#[test]
fn a_control_descriptor_equal_to_the_relays_is_refused_before_either_is_adopted() {
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_cyfr-runner"))
        .env_clear()
        .env("RUNTIME_RUNNER_ID", support::RUNNER)
        .env("RUNTIME_SERVICE_ID", support::SERVICE)
        .env("RUNTIME_BOOT_ID", support::BOOT)
        .env("RUNTIME_CONTROL_FD", "4")
        .output()
        .expect("the runner runs");
    assert_eq!(output.status.code(), Some(78));
    assert_eq!(
        String::from_utf8_lossy(&output.stderr),
        "cyfr-runner: the control descriptor 4 is the relay's\n"
    );
}

#[test]
fn every_name_the_service_writes_for_a_runner_is_one_the_runner_reads() {
    use cyfr_runner::control::{self, Environment};
    use std::ffi::OsString;
    let v = support::fixture("runner_control.json");
    let written = v["environment"]["written"]["environment"]
        .as_object()
        .expect("the written environment");
    assert!(!written.is_empty());
    let read = [
        control::RUNNER_ID,
        control::SERVICE_ID,
        control::BOOT_ID,
        control::CONTROL_FD,
        control::RELAY_SOCKET,
    ];
    let without = |left_out: &str| -> Vec<(OsString, OsString)> {
        written
            .iter()
            .filter(|(name, _)| name.as_str() != left_out)
            .map(|(name, value)| {
                (
                    OsString::from(name),
                    OsString::from(value.as_str().expect("a value")),
                )
            })
            .collect()
    };
    let whole = Environment::read(without("")).expect("the written environment reads");
    for name in written.keys() {
        assert!(
            read.contains(&name.as_str()),
            "{name} is written for a runner, which reads no such name"
        );
        // Each is read: without it the runner reads another runner, or none.
        assert_ne!(
            Environment::read(without(name)).ok(),
            Some(whole.clone()),
            "{name}"
        );
    }
}

#[test]
fn every_environment_the_vectors_refuse_ends_the_binary_before_it_reads_or_writes_a_line() {
    use cyfr_runner::control::{self, EnvironmentRefusal};
    let v = support::fixture("runner_control.json");
    let invalid = v["environment"]["invalid"].as_array().expect("invalid");
    assert!(!invalid.is_empty());
    let names = [
        control::RUNNER_ID,
        control::SERVICE_ID,
        control::BOOT_ID,
        control::CONTROL_FD,
        control::RELAY_SOCKET,
    ];
    for case in invalid {
        let why = case["why"].as_str().expect("a why");
        let name = names
            .into_iter()
            .find(|name| *name == case["name"])
            .unwrap_or_else(|| panic!("{why}: no variable {}", case["name"]));
        let refusal = match case["reason"].as_str() {
            Some("missing") => EnvironmentRefusal::Missing(name),
            Some("malformed") => EnvironmentRefusal::Malformed(name),
            other => panic!("{why}: no reason {other:?}"),
        };
        let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_cyfr-runner"));
        command.env_clear();
        for (variable, value) in case["environment"].as_object().expect("an environment") {
            command.env(variable, value.as_str().expect("a value"));
        }
        // An assign waits on its input: a runner that started would read it.
        let mut child = command
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("the runner runs");
        let job = guest(&test_wasm("echo"), "{}");
        let line = cyfr_runner::control::encode(&job.assign()).expect("an assign");
        let _ = std::io::Write::write_all(child.stdin.as_mut().expect("its input"), &line);
        let output = child.wait_with_output().expect("the runner ends");
        assert_eq!(output.status.code(), Some(78), "{why}");
        assert!(output.stdout.is_empty(), "{why}");
        assert_eq!(
            String::from_utf8_lossy(&output.stderr),
            format!("cyfr-runner: {refusal}\n"),
            "{why}"
        );
        assert!(refusal.to_string().contains(name), "{why}");
    }
}

#[test]
fn the_runner_adopts_descriptor_3_as_its_control_channel() {
    let mut service = Service::start_on(support::Control::Descriptor3, &[]);
    let job = guest(&test_wasm("echo"), r#"{"a":1}"#);
    service.assign(&job, Box::new(standard));
    assert_eq!(service.frame(SOON)["clean"], true);
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
}

#[test]
fn nothing_of_the_token_the_keys_the_input_or_an_unread_secret_is_left_in_the_runners_memory() {
    // P6's heap scan, after the attempt's close.
    let mut service = Service::start_on(support::Control::Descriptor3, &[]);
    // The input carries what a reagent might fetch with, in a string
    // argument past the first 32 bytes of the text it is written to, which
    // an allocator overwrites once that text is freed. The probe takes the
    // op and never makes it: whatever holds the text after the close is
    // the runner's own.
    let input = "INPUTNEEDLEsk-live-0123456789abcdef";
    let job = probe(
        "repeat",
        json!({"op": {"exists": format!("0123456789abcdef0123456789abcdef{input}")},
               "times": 0}),
    );
    // A secret attach answers that the reagent never reads: the runner
    // holds it in the run's fields, cleared before the store goes. Looked
    // for past its first 16 bytes too. A value a reagent reads crosses to
    // it as the plain `String` the generated binding takes, which this
    // scan neither holds the runner to nor looks for (`imports/mod.rs`).
    let unread = "vault-value-head-VAULTNEEDLEsk-live-fedcba9876543210";
    let token = job.token();
    let sent = Message::Assign {
        assignment: prima::locus::worker::Token::from_wire(token.clone()),
        input: zeroize::Zeroizing::new(job.input.clone()),
        keyed: job.keyed(),
    };
    let line = cyfr_runner::control::encode(&sent).expect("an assign line");
    service.send_line(&line);
    // While the runner waits on the attach, the run holds the input: the
    // scan then finds its string, so the needle is one the scan can find.
    let pid = service.pid();
    let held = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let held_at_attach = std::sync::Arc::clone(&held);
    service.serve(
        job.clone(),
        Box::new(move |call, job| match call.op.as_str() {
            "attach" => {
                let found = support::scan(pid, &[input.as_bytes()])[0];
                held_at_attach.store(found, std::sync::atomic::Ordering::SeqCst);
                Reply::Ok(json!({"PROBE_KEY": "the-value", "PROBE_UNREAD": unread}))
            }
            _ => standard(call, job),
        }),
    );
    assert_eq!(service.frame(SOON)["clean"], true);
    assert_eq!(output(&service), json!(0));
    assert_eq!(service.ops(), ["attach", "fetch_artifact", "complete"]);
    let call_hex = prima::digest::encode_hex(&job.call_key);
    let seal_hex = prima::digest::encode_hex(&job.seal_key);
    // A key is looked for past its first 16 bytes: its box is 32 bytes,
    // and an allocator writes its free list's pointers over the first 16
    // of a block that small once it is freed, so a key freed unwiped keeps
    // its last 16 alone.
    // Signing a host call pads its key on the stack, for each of two hashes.
    let [inner, outer] = support::padded(&job.call_key);
    let needles: [&[u8]; 10] = [
        support::RUNNER.as_bytes(),
        &token.as_bytes()[..64],
        call_hex.as_bytes(),
        seal_hex.as_bytes(),
        &job.call_key[16..],
        &job.seal_key[16..],
        &inner[16..],
        &outer[16..],
        &unread.as_bytes()[16..],
        input.as_bytes(),
    ];
    // Each AES-GCM call expands the seal key into its schedule on the
    // stack: two consecutive round keys give the key back, so each is
    // looked for.
    let schedule = support::round_keys(&job.seal_key);
    let rounds = schedule.iter().map(|round| &round[..]);
    let found = support::scan(
        service.pid(),
        &needles.into_iter().chain(rounds).collect::<Vec<_>>(),
    );
    // The scan finds what is there: the runner's own id.
    assert!(found[0] > 0, "the scan read the runner's memory: {found:?}");
    assert_eq!(
        &found[1..9],
        &[0; 8],
        "token, keys' hex, keys' bytes, the call key padded, unread secret"
    );
    assert_eq!(&found[10..], &[0; 28][..], "the seal key's round keys");
    // The input's string argument: the call document and the runner's own
    // values built from it are wiped; what may be left is Wasmtime's own
    // copy, which it makes of the values at the call and frees unwiped, the
    // limit `crate::imports` documents beside a lowered vault value's. Freed,
    // it stands only until the allocator reuses its memory: at most one.
    assert!(
        held.load(std::sync::atomic::Ordering::SeqCst) > 0,
        "the scan found the input's string while the run held it"
    );
    assert!(
        found[9] <= 1,
        "the input's string, Wasmtime's copy alone: {found:?}"
    );
}

// ============================================================================
// One over-long control line, however it arrives
// ============================================================================

#[test]
fn a_control_line_past_its_bound_ends_the_runner_however_it_arrives() {
    use cyfr_runner::control::MAX_LINE_BYTES;
    // One byte past the bound, whose newline arrives in the read that
    // crosses it; and one far past it, whose newline arrives later.
    for length in [MAX_LINE_BYTES + 1, MAX_LINE_BYTES + 512 * 1024] {
        let mut service = Service::start();
        let mut line = vec![b'x'; length];
        line.push(b'\n');
        // The runner may end before it has read the whole line.
        let _ = service.try_send_line(&line);
        assert_eq!(service.exit(SOON).code(), Some(1), "{length}");
        assert!(
            service.errors().contains("past the protocol's bound"),
            "{length}: {}",
            service.errors()
        );
    }
}

#[test]
fn a_partial_control_line_of_exactly_the_bound_waits_for_its_newline_and_one_byte_more_ends_the_runner()
 {
    let v = support::fixture("runner_control.json");
    let bound = usize::try_from(v["max_line_bytes"].as_u64().expect("the bound")).expect("a size");
    // Exactly the bound, then its newline: a line that is no frame, refused,
    // and the runner goes on to run what it is assigned.
    let mut service = Service::start();
    service.send_line(&vec![b'x'; bound]);
    service.send_line(b"\n");
    let job = guest(&test_wasm("echo"), "{}");
    service.assign(&job, Box::new(standard));
    assert_eq!(service.frame(SOON)["clean"], true);
    service.close_control();
    assert_eq!(service.exit(SOON).code(), Some(0));
    assert!(
        service.errors().contains("not a frame: Malformed"),
        "{}",
        service.errors()
    );
    // Exactly the bound, then one byte more and no newline: the runner ends.
    let mut service = Service::start();
    service.send_line(&vec![b'x'; bound]);
    let _ = service.try_send_line(b"x");
    assert_eq!(service.exit(SOON).code(), Some(1));
    assert!(
        service.errors().contains("past the protocol's bound"),
        "{}",
        service.errors()
    );
}

// ============================================================================
// A control write that fails
// ============================================================================

/// A control channel that takes every line but `complete`, whose write
/// fails: the service went away as the runner closed its subtree.
struct BrokenPipe;

impl tokio::io::AsyncWrite for BrokenPipe {
    fn poll_write(
        self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
        bytes: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        if bytes
            .windows(17)
            .any(|window| window == b"\"type\":\"complete\"")
        {
            std::task::Poll::Ready(Err(std::io::ErrorKind::BrokenPipe.into()))
        } else {
            std::task::Poll::Ready(Ok(bytes.len()))
        }
    }

    fn poll_flush(
        self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::task::Poll::Ready(Ok(()))
    }

    fn poll_shutdown(
        self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::task::Poll::Ready(Ok(()))
    }
}

#[tokio::test]
async fn a_complete_the_control_channel_does_not_take_ends_the_runner_unsent() {
    use cyfr_runner::control::{Environment, Lines, Writer};
    use cyfr_runner::subtree::serve;
    let dir = std::env::temp_dir().join(format!("cyfr-runner-broken-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("a test folder");
    let socket = dir.join("relay.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).expect("the relay socket");
    let job = guest(&test_wasm("echo"), "{}");
    let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let (served, recorded) = (job.clone(), calls.clone());
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().expect("the relay");
        support::relay(stream, served, Box::new(standard), recorded);
    });
    let (mut service_end, runner_end) = tokio::io::duplex(1 << 20);
    let line = cyfr_runner::control::encode(&job.assign()).expect("an assign line");
    tokio::io::AsyncWriteExt::write_all(&mut service_end, &line)
        .await
        .expect("the line is written");
    // The channel ends after the assign: a runner whose complete was
    // written ends with 0 once it completes, one whose complete was not
    // with 1.
    drop(service_end);
    let environment = Environment {
        runner_id: support::RUNNER.to_owned(),
        service_id: support::SERVICE.to_owned(),
        boot: support::BOOT.to_owned(),
        control_fd: 0,
        relay: cyfr_runner::control::Relay::Socket(socket.display().to_string()),
    };
    let engine = cyfr_runner::engine::Engine::new().expect("the engine");
    let status = serve(
        environment,
        engine,
        Lines::new(runner_end),
        Writer::start(BrokenPipe),
        Some(
            tokio::net::UnixStream::connect(&socket)
                .await
                .expect("the relay socket"),
        ),
    )
    .await;
    // The attempt closed with CYFR; its complete reached no service, so
    // the runner ends with 1, not with the 0 of a complete that was sent.
    assert_eq!(status, 1);
    let ops: Vec<String> = calls
        .lock()
        .expect("calls")
        .iter()
        .map(|call| call.op.clone())
        .collect();
    assert_eq!(ops, ["attach", "fetch_artifact", "complete"]);
    let _ = std::fs::remove_dir_all(&dir);
}
