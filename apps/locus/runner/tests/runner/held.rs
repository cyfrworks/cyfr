// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a guest's call is really held in: while it carries a document, which
//! the run's budget counts by its text (`cyfr_runner::budget::call_room`)
//! whatever a tree of it would take, and while its end's event waits for the
//! control channel. And what is left of it where that is given back.

#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::collections::VecDeque;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::Duration;

use cyfr_runner::attempt::Host;
use cyfr_runner::boundary;
use cyfr_runner::budget::{Budget, call_room};
use cyfr_runner::control::{Event, Meta, QUEUED_LINES, Writer};
use cyfr_runner::imports::bindings::cyfr::host::invoke::Child;
use cyfr_runner::imports::http::Url;
use cyfr_runner::imports::{Run, events, invoke, storage};
use cyfr_runner::wire::{Document, read, request_body};
use prima::digest::Digest;
use prima::locus::authority::Limits;
use serde_json::json;
use wasmtime::component::Val;

use crate::boundary::export;
use crate::invoke::{here, here_fetching};
use crate::support::{self, Job, PROBE, Reply, call};

/// A key a reagent hands over, and the same in the base64 that bytes go to
/// CYFR in.
const KEY: &str = "sk-live-0123456789abcdef";
const KEY_IN_BASE64: &str = "c2stbGl2ZS0wMTIzNDU2Nzg5YWJjZGVm";

/// The system's allocator, which counts what each thread has of it, and how
/// often the key was in what the thread gave back. Every block is blank as it is
/// handed out: what another test gave back with the key in it comes to this one
/// again, and is not written whole by everyone who has it. So a key that is in
/// what is given back was put there by who had it.
struct Counting;

thread_local! {
    /// The bytes the thread has, and the most it had.
    static HELD: Cell<(usize, usize)> = const { Cell::new((0, 0)) };
    /// How many blocks it gave back with the key in them, a block that a text
    /// outgrew among them. None where nobody asks.
    static LEFT: Cell<Option<usize>> = const { Cell::new(None) };
}

/// Whether the key is in the `size` bytes at `at`.
///
/// # Safety
/// The bytes are the caller's to read.
unsafe fn has_key(at: *const u8, size: usize) -> bool {
    [KEY, KEY_IN_BASE64].iter().any(|key| {
        // SAFETY: both are as long as is said, the first by the caller's promise.
        let found = unsafe { libc::memmem(at.cast(), size, key.as_ptr().cast(), key.len()) };
        !found.is_null()
    })
}

// SAFETY: every call goes to the system's allocator as it came.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let _ = HELD.try_with(|held| {
            let now = held.get().0 + layout.size();
            held.set((now, held.get().1.max(now)));
        });
        // SAFETY: the caller's own promise.
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller's own promise.
        unsafe { self.alloc(layout) }
    }

    unsafe fn dealloc(&self, at: *mut u8, layout: Layout) {
        let _ = HELD.try_with(|held| {
            let (now, most) = held.get();
            held.set((now.saturating_sub(layout.size()), most));
        });
        let _ = LEFT.try_with(|left| {
            if let Some(times) = left.get() {
                // SAFETY: the block is the caller's until it is given back.
                let has_key = unsafe { has_key(at, layout.size()) };
                left.set(Some(times + usize::from(has_key)));
            }
        });
        // SAFETY: the caller's own promise.
        unsafe { System.dealloc(at, layout) }
    }
}

#[global_allocator]
static COUNTING: Counting = Counting;

/// What `makes` leaves held, and the most that was held as it did.
fn held<T>(makes: impl FnOnce() -> T) -> (T, usize, usize) {
    let before = HELD.get().0;
    HELD.set((before, before));
    let made = makes();
    let (after, most) = HELD.get();
    (made, after - before, most - before)
}

#[test]
fn a_calls_arguments_are_held_in_what_they_are_counted_by() {
    let numbers = |many: usize| format!(r#"{{"samples":[{}]}}"#, vec!["1"; many].join(","));
    let rows = format!(r#"{{"rows":[{}]}}"#, vec![r#"{"a":1}"#; 32_768].join(", "));
    for text in [numbers(32_768), numbers(190_000), rows] {
        let ((), _, tree) = held(|| drop(read(text.as_bytes()).expect("a document")));
        let (body, left, most) = held(|| {
            let document = Document::of(&text).expect("a document");
            request_body("tool_call", &document)
        });
        // The text the guest gave is held beside it.
        let lifted = text.len();
        let room = usize::try_from(call_room(lifted as u64, text.len() as u64)).unwrap();
        assert_eq!(left, body.len());
        assert!(lifted + most <= room, "{most} beside {lifted}, for {room}");
        assert!(tree > room, "a tree of it takes {tree}, more than {room}");
    }
}

/// How often the key was given back since this was asked last.
fn left() -> usize {
    LEFT.replace(Some(0)).unwrap_or(0)
}

/// What is counted was left by who gave it back, and not by who had it before.
#[test]
fn a_block_that_was_given_back_with_the_key_is_handed_out_without_it() {
    left();
    let mut text = String::with_capacity(128);
    text.push_str("https://api.example.test/bot");
    text.push_str(KEY);
    drop(text);
    assert_eq!(left(), 1, "as it was");
    drop(String::with_capacity(128));
    assert_eq!(left(), 0, "with nothing written there");
}

/// A key may stand in the path that a relative `Location` is joined to. A text
/// that grows leaves what it held where it was, which is seen here as well as
/// what is dropped as it is.
#[test]
fn a_redirect_leaves_nothing_of_the_request_it_is_joined_to() {
    left();
    let mut text = KEY.to_owned();
    text.push_str("/getFile");
    assert_eq!(left(), 1, "what it outgrew");
    drop(text);
    assert_eq!(left(), 1, "and it, as it was");

    let url = |text: &str| Url::parse(text).expect("a URL");
    let asked = url(&format!(
        "https://api.example.test/bot{KEY}/getFile?key={KEY}"
    ));
    for leads in [
        "next/one-that-is-longer-than-what-stood-there-before",
        "./next",
        "../next",
        "/next",
        "?page=2",
        "//other.example.test/next",
        "https://other.example.test/next",
    ] {
        let leads_to = url(leads);
        left();
        drop(asked.merge(&leads_to).canonical());
        assert_eq!(left(), 0, "{leads}");
    }
}

/// An answer that passes its room is cleared as far as it was written.
#[test]
fn nothing_of_an_answer_is_left_whether_or_not_it_has_room() {
    let names = export("t14");
    let answer = [Val::List(vec![Val::String(KEY.to_owned()); 9])];
    for (room, fits) in [(usize::MAX, true), (5 * KEY.len(), false)] {
        left();
        let text = boundary::result(&names, &answer, room);
        assert_eq!(text.is_ok(), fits);
        drop(text);
        assert_eq!(left(), 0, "{room}");
    }
}

/// Whatever a reagent hands over, and the arguments its run was called with,
/// are cleared wherever the runner gives them back, also where the run is
/// stopped, at whichever step it stands. What Wasmtime has of the arguments it
/// frees before the guest begins.
#[tokio::test]
async fn nothing_a_run_was_given_is_given_back_as_it_was() {
    let text = json!({ "key": KEY }).to_string();
    let request = |members: serde_json::Value| {
        let mut request = json!({
            "method": "post", "url": format!("https://api.example.test/bot{KEY}/getFile"),
            "headers": [["x-note", KEY]], "body": KEY_IN_BASE64, "fill": 0, "end": true,
        });
        let members = members.as_object().expect("members").clone();
        request.as_object_mut().expect("a request").extend(members);
        json!({ "fetch": request })
    };
    let child = json!({
        "reference": "r:local.probe:0.1.0", "function": "f", "args": text,
    });
    let ops = [
        // It has begun, and goes on once it is looked at.
        json!({ "tool": ["begins", "a", "{}"] }),
        json!({ "write": ["a.txt", KEY_IN_BASE64] }),
        json!({ "emit": text }),
        json!({ "tool": ["t", "a", text] }),
        json!({ "child": child }),
        json!({ "ask": { "action": "a", "summary": KEY, "operation": "o" } }),
        request(json!({})),
        // The service never answers this one.
        request(json!({ "connection": "api_key" })),
    ];
    let job = Job::new(
        PROBE,
        &call("test:probe/api@0.1.0#in-turn", json!({ "ops": ops })),
    );
    let (goes_on, waits) = std::sync::mpsc::channel();
    let is_sent = Arc::new(AtomicBool::default());
    let (calls, sent) = (Arc::new(Mutex::new(Vec::new())), is_sent.clone());
    let (runner, _relay, _control) = here_fetching(
        &job,
        Box::new(move |call, _| match call.op.as_str() {
            "tool_call" if call.args["name"] == "begins" => {
                waits.recv().expect("it is looked at");
                Reply::Ok(json!(""))
            }
            "storage" => Reply::Ok(json!({ "path": "a.txt", "written": true, "size": 24 })),
            "push_deltas" => Reply::Ok(json!([r#"{"ok":true,"sequence":"1.0"}"#])),
            _ => Reply::Error("guest_error", json!({ "type": "t", "message": "No." })),
        }),
        Box::new(move |_, _| {
            sent.store(true, Ordering::Release);
            Vec::new()
        }),
        calls.clone(),
    )
    .await;
    // How often a run has begun.
    let begun = || {
        let calls = calls.lock().expect("the calls");
        let begins = calls.iter().filter(|call| call.args["name"] == "begins");
        begins.count()
    };
    let engine = runner.engine.clone();
    let component = engine.kept(Digest::of(&job.reagent)).expect("its compile");
    // First as far as it goes, and then no further than each step of that.
    let (mut steps, mut runs_made) = (usize::MAX, 0);
    while steps > 0 {
        is_sent.store(false, Ordering::Release);
        let runner = cyfr_runner::attempt::Runner {
            engine: engine.clone(),
            relay: runner.relay.clone(),
            control: runner.control.clone(),
            runner_id: runner.runner_id.clone(),
            boot: runner.boot.clone(),
            tree: runner.tree.clone(),
        };
        let run = Arc::new(run_on(runner, &job));
        let mut runs = Box::pin(engine.run(&component, run.clone(), job.input.clone().into()));
        runs_made += 1;
        let begins = async {
            while begun() < runs_made {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        tokio::select! {
            ended = &mut runs => panic!("{ended:?}"),
            () = begins => {}
        }
        left();
        goes_on.send(()).expect("it waits");
        let mut taken = 0;
        let takes = std::future::poll_fn(|cx| {
            let ended = runs.as_mut().poll(cx);
            assert!(ended.is_pending(), "{ended:?}");
            taken += 1;
            if taken == steps {
                Poll::Ready(())
            } else {
                Poll::Pending
            }
        });
        let sends = async {
            while !is_sent.load(Ordering::Acquire) {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        tokio::select! {
            () = takes => {}
            () = sends => {}
        }
        assert_eq!(left(), 0, "as it made its calls, {taken} steps on");
        drop(runs);
        drop(run);
        assert_eq!(left(), 0, "as it was stopped, {taken} steps on");
        if steps == usize::MAX {
            let calls = calls.lock().expect("the calls");
            let asked: Vec<&str> = calls.iter().map(|call| call.op.as_str()).collect();
            let of_each = [
                "tool_call",
                "storage",
                "push_deltas",
                "tool_call",
                "admit_child",
                "question_ask",
                "egress_pin",
            ];
            assert_eq!(asked, of_each);
            steps = taken;
        }
        steps -= 1;
    }
}

/// A run of `parent`'s on a runner whose service answers its calls by
/// `script` and reads no more of the control channel, which is full.
pub(crate) async fn unread(parent: &Job, script: support::Script) -> Run {
    let (mut runner, _, _) = here(parent, script, Arc::default()).await;
    // Nothing reads the other end, and it is not closed either.
    let (write, read) = tokio::io::duplex(1);
    std::mem::forget(read);
    runner.control = Writer::start(write);
    let event = || Event {
        name: "invoke.tool",
        measurements: vec![("duration_ms", 0)],
        metadata: vec![("parent_execution_id", Meta::text(&parent.execution_id))],
    };
    // One is being written, and the queue is full of the rest.
    for _ in 0..=QUEUED_LINES {
        let sent = runner.control.event(event()).await;
        assert_eq!(sent, Ok(()));
        tokio::task::yield_now().await;
    }
    run_on(runner, parent)
}

/// A run of `parent`'s on `runner`.
fn run_on(runner: cyfr_runner::attempt::Runner, parent: &Job) -> Run {
    let host = Host::new(
        cyfr_runner::host::Caller {
            keyed: parent.keyed(),
            boot: support::BOOT.to_owned(),
            runner: support::RUNNER.to_owned(),
            member: parent.member.clone(),
            recipient: cyfr_runner::recipient::Recipient::default(),
        },
        runner.relay.clone(),
        runner.control.clone(),
        cyfr_runner::subtree::Stop::new(),
        Arc::default(),
        Arc::default(),
    );
    Run {
        host: Arc::new(host),
        entry_ref: parent.reference.clone(),
        defaults: None,
        limits: Limits {
            max_request_size: 1 << 20,
            ..Limits::default()
        },
        libraries: 0,
        runner,
        budget: Budget::new(),
        asks: 0.into(),
        sleeping: false.into(),
        hops: Mutex::new(VecDeque::new()),
        events: events::Queue::new(),
        opening: Arc::default(),
    }
}

/// An import's call, and whether it was answered or refused.
type Call<'r> = Pin<Box<dyn Future<Output = bool> + 'r>>;

/// However a call ends, its event waits for a channel the service does not
/// read with nothing of the call but its answer, which is counted as long.
#[tokio::test]
async fn a_call_waits_for_the_channel_with_nothing_that_is_not_counted() {
    const GIVEN: usize = 600_000;
    const ANSWERED: usize = 300_000;
    let parent = Job::new(PROBE, "{}");
    let run = unread(
        &parent,
        Box::new(|call, _| match call.op.as_str() {
            "tool_call" if call.args["name"] == "refused" => Reply::Error(
                "guest_error",
                json!({"type": "t", "message": "m".repeat(ANSWERED)}),
            ),
            "tool_call" => Reply::Ok(json!("a".repeat(ANSWERED))),
            "admit_child" => Reply::Error(
                "guest_error",
                json!({"type": "t", "message": "m".repeat(ANSWERED)}),
            ),
            _ => Reply::Ok(json!({"path": "a", "content": "aaaa".repeat(ANSWERED / 3)})),
        }),
    )
    .await;
    let object = || format!(r#"{{"a":"{}"}}"#, "g".repeat(GIVEN));
    let no_object = || format!(r#""{}""#, "g".repeat(GIVEN));
    let run = &run;
    let tool = |name: &str, args: String| -> Call<'_> {
        let called = invoke::tool(run, name.to_owned(), "a".to_owned(), args);
        Box::pin(async move { called.await.expect("the run goes on").is_ok() })
    };
    let child = |args: String| -> Call<'_> {
        let called = invoke::child(
            run,
            Child {
                reference: "r:local.probe:0.1.0".to_owned(),
                function: "f".to_owned(),
                args,
                need: None,
                connection: None,
            },
        );
        Box::pin(async move { called.await.expect("the run goes on").is_ok() })
    };
    let read = |path: String| -> Call<'_> {
        let called = storage::read(run, path);
        Box::pin(async move { called.await.expect("the run goes on").is_ok() })
    };
    // Each with what its answer is held in at least. One CYFR was not asked
    // is refused in a few words.
    type Makes<'m, 'r> = &'m dyn Fn() -> Call<'r>;
    let calls: [(&str, Makes<'_, '_>, usize); 6] = [
        ("a tool's answer", &|| tool("answered", object()), ANSWERED),
        ("a tool's refusal", &|| tool("refused", object()), ANSWERED),
        ("a tool not asked", &|| tool("t", no_object()), 0),
        ("a child's refusal", &|| child(object()), ANSWERED),
        ("a child not asked", &|| child(no_object()), 0),
        ("a file", &|| read("a".to_owned()), ANSWERED),
    ];
    for (what, makes, answered) in calls {
        let before = HELD.get().0;
        let mut call = makes();
        // It waits for nothing else once it holds the same for a while.
        let mut settled = 0;
        for _ in 0..3_000 {
            let waits = tokio::time::timeout(Duration::from_millis(20), &mut call).await;
            assert!(waits.is_err(), "{what}: its event went, nobody reading");
            let holds = HELD.get().0.saturating_sub(before);
            let counted = run.budget.in_flight().2;
            // Until it is answered it holds what it was given.
            let is_let_go = (answered..answered + GIVEN / 4).contains(&holds);
            settled = if is_let_go { settled + 1 } else { 0 };
            if settled == 10 {
                assert!(counted >= answered as u64, "{what}: {counted} of {holds}");
                break;
            }
        }
        assert_eq!(settled, 10, "{what}: {} held", HELD.get().0 - before);
        drop(call);
        assert_eq!(run.budget.in_flight(), (0, 0, 0), "{what}");
    }
}
