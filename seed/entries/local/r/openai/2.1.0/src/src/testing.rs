// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A scripted host on virtual time, and the executor that runs the
//! reagent's futures against it: time stands still while anything can
//! proceed, and moves to the next deadline when nothing can.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeSet, VecDeque};
use std::future::{poll_fn, Future};
use std::pin::pin;
use std::rc::Rc;
use std::task::{Context, Poll, Waker};

use serde_json::Value;

use crate::cyfr::host::http::Request;
use crate::cyfr::host::types::{Error, Refusal};
use crate::host::{Body, Host};

#[derive(Default)]
pub struct Clock {
    now: Cell<u64>,
    deadlines: RefCell<BTreeSet<u64>>,
}

impl Clock {
    /// Ready once the clock reaches `at`.
    pub async fn until(&self, at: u64) {
        poll_fn(|_| {
            if self.now.get() >= at {
                Poll::Ready(())
            } else {
                self.deadlines.borrow_mut().insert(at);
                Poll::Pending
            }
        })
        .await
    }
}

/// Run `future` to its end on `fake`'s clock.
pub fn run<F: Future>(fake: &Fake, future: F) -> F::Output {
    let mut future = pin!(future);
    let mut cx = Context::from_waker(Waker::noop());
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut cx) {
            return output;
        }
        let clock = &fake.clock;
        let now = clock.now.get();
        let next = {
            let mut deadlines = clock.deadlines.borrow_mut();
            deadlines.retain(|at| *at > now);
            deadlines.pop_first()
        };
        clock.now.set(next.expect("the reagent waits on nothing that will ever come"));
    }
}

/// One event the reagent pushed, when, and whether the host refused it.
#[derive(Debug, Clone)]
pub struct Emitted {
    // Read by openai's P12, which times the flushes.
    #[cfg_attr(feature = "openrouter", allow(dead_code))]
    pub at: u64,
    pub event: Value,
    pub refused: bool,
}

/// A host whose answers are scripted: each request takes the next reply.
#[derive(Default)]
pub struct Fake {
    pub clock: Rc<Clock>,
    replies: RefCell<VecDeque<Result<(u16, Script), Error>>>,
    pub sent: RefCell<Vec<Request>>,
    pub emitted: RefCell<Vec<Emitted>>,
    /// The ordinals (from 0) of the emits the host refuses.
    pub refuse: RefCell<BTreeSet<usize>>,
    /// The run's defaults; none has those that ship.
    pub defaults: RefCell<Option<Option<String>>>,
}

/// A reply's body: chunks, each at its time, then how it ends.
pub struct Script {
    pub chunks: Vec<(u64, Vec<u8>)>,
    pub end: Result<(), Error>,
}

impl Script {
    /// `bytes` at once, ending whole.
    pub fn whole(bytes: impl Into<Vec<u8>>) -> Self {
        Script {
            chunks: vec![(0, bytes.into())],
            end: Ok(()),
        }
    }
}

impl Fake {
    pub fn new() -> Self {
        Fake::default()
    }

    pub fn reply(&self, status: u16, body: Script) -> &Self {
        self.replies.borrow_mut().push_back(Ok((status, body)));
        self
    }

    pub fn refuse_send(&self, error: Error) -> &Self {
        self.replies.borrow_mut().push_back(Err(error));
        self
    }

    /// The events on the run's stream: every one the host took.
    pub fn stream(&self) -> Vec<Value> {
        self.emitted
            .borrow()
            .iter()
            .filter(|e| !e.refused)
            .map(|e| e.event.clone())
            .collect()
    }
}

pub fn refusal(kind: &str, message: &str) -> Refusal {
    Refusal {
        kind: kind.into(),
        message: message.into(),
        remediation: None,
    }
}

impl Host for Fake {
    type Body = FakeBody;

    async fn send(&self, request: Request) -> Result<(u16, FakeBody), Error> {
        self.sent.borrow_mut().push(request);
        let reply = self.replies.borrow_mut().pop_front().expect("a reply is scripted");
        reply.map(|(status, script)| {
            (
                status,
                FakeBody {
                    clock: self.clock.clone(),
                    chunks: script.chunks.into(),
                    end: script.end,
                },
            )
        })
    }

    async fn emit(&self, event: String) {
        let mut emitted = self.emitted.borrow_mut();
        let refused = self.refuse.borrow().contains(&emitted.len());
        emitted.push(Emitted {
            at: self.clock.now.get(),
            event: serde_json::from_str(&event).expect("an event is a JSON document"),
            refused,
        });
    }

    async fn sleep(&self, ms: u64) {
        let at = self.clock.now.get() + ms;
        self.clock.until(at).await;
    }

    fn now(&self) -> u64 {
        self.clock.now.get()
    }

    fn defaults(&self) -> Option<String> {
        let ships = || Some(serde_json::json!({"base_url": SHIPS}).to_string());
        self.defaults.borrow().clone().unwrap_or_else(ships)
    }
}

/// The `base_url` this build's manifest ships with.
#[cfg(feature = "openai")]
pub const SHIPS: &str = "https://api.openai.com";
#[cfg(feature = "openrouter")]
pub const SHIPS: &str = "https://openrouter.ai/api/v1";

/// A scripted body. A read takes its chunk when it starts, as a real read
/// may: a read dropped before it answers loses that chunk.
pub struct FakeBody {
    clock: Rc<Clock>,
    chunks: VecDeque<(u64, Vec<u8>)>,
    end: Result<(), Error>,
}

impl Body for FakeBody {
    async fn read(mut self) -> (Self, Option<Vec<u8>>) {
        match self.chunks.pop_front() {
            Some((at, chunk)) => {
                self.clock.until(at).await;
                (self, Some(chunk))
            }
            None => (self, None),
        }
    }

    async fn end(self) -> Result<(), Error> {
        self.end
    }
}

/// Whether a header name carries a credential, as CYFR reads one: a
/// request that names a connection must carry none.
pub fn credential_header(name: &str) -> bool {
    const NAMES: &[&str] = &[
        "authorization",
        "cookie",
        "proxy-authorization",
        "x-api-key",
        "x-auth-token",
        "x-access-token",
        "x-csrf-token",
    ];
    let name = name.to_ascii_lowercase();
    NAMES.contains(&name.as_str()) || ["-token", "-key", "-secret"].iter().any(|s| name.ends_with(s))
}

/// A model listing naming `ids`, in the shape both providers answer:
/// each with a window and an output ceiling.
pub fn listing(ids: &[&str]) -> Vec<u8> {
    let data: Vec<Value> = ids
        .iter()
        .map(|id| {
            serde_json::json!({
                "id": id,
                "name": id,
                "context_length": 400_000,
                "top_provider": {"max_completion_tokens": 128_000}
            })
        })
        .collect();
    serde_json::json!({"object": "list", "data": data}).to_string().into_bytes()
}

/// A short streamed answer, "ok", ended at its turn.
#[cfg(feature = "openai")]
pub fn answered() -> Vec<u8> {
    let completed = serde_json::json!({
        "type": "response.completed",
        "response": {"model": "gpt-5.2", "status": "completed", "output": [
            {"type": "message", "content": [{"type": "output_text", "text": "ok"}]}
        ], "usage": {"input_tokens": 3, "output_tokens": 1}}
    });
    format!(
        "event: response.output_text.delta\ndata: {}\n\nevent: response.completed\ndata: {completed}\n\n",
        serde_json::json!({"type": "response.output_text.delta", "delta": "ok"})
    )
    .into_bytes()
}

/// A short streamed answer, "ok", ended at its turn.
#[cfg(feature = "openrouter")]
pub fn answered() -> Vec<u8> {
    let chunk = serde_json::json!({
        "model": "gpt-5.2",
        "choices": [{"delta": {"content": "ok"}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 3, "completion_tokens": 1}
    });
    format!("data: {chunk}\n\ndata: [DONE]\n\n").into_bytes()
}
