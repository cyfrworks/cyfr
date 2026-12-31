// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a guest's call is really held in: while it carries a document, which
//! the run's budget counts by its text (`cyfr_runner::budget::call_room`)
//! whatever a tree of it would take, and while its end's event waits for the
//! control channel.

#![allow(unsafe_code)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::collections::VecDeque;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cyfr_runner::attempt::Host;
use cyfr_runner::budget::{Budget, call_room};
use cyfr_runner::control::{Event, Meta, QUEUED_LINES, Writer};
use cyfr_runner::imports::bindings::cyfr::host::invoke::Child;
use cyfr_runner::imports::{Run, events, invoke, storage};
use cyfr_runner::wire::{Document, read, request_body};
use prima::locus::authority::Limits;
use serde_json::json;

use crate::invoke::here;
use crate::support::{self, Job, PROBE, Reply};

/// The system's allocator, which counts what each thread has of it.
struct Counting;

thread_local! {
    /// The bytes the thread has, and the most it had.
    static HELD: Cell<(usize, usize)> = const { Cell::new((0, 0)) };
}

// SAFETY: every call goes to the system's allocator as it came.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let _ = HELD.try_with(|held| {
            let now = held.get().0 + layout.size();
            held.set((now, held.get().1.max(now)));
        });
        // SAFETY: the caller's own promise.
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, at: *mut u8, layout: Layout) {
        let _ = HELD.try_with(|held| {
            let (now, most) = held.get();
            held.set((now.saturating_sub(layout.size()), most));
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
