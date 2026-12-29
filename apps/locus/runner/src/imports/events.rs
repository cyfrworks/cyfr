// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/events`: the run's events, in call order, one `push_deltas`
//! batch in flight per attempt. CYFR checks each, masks, numbers and pushes
//! it on the stream the attempt was opened on, and answers one reply per
//! event.
//!
//! An emit is queued in its first poll, so the queue holds the guest's
//! calls in the order it made them. There it is read against its room: an
//! event past the node's `max_request_size`, or one whose own batch would
//! seal past a host call's bound, is refused `request_too_large`. It takes
//! its permit and its whole room at once, argument and answer, or is
//! refused: an emit waits in no line, since its place in the queue is its
//! call order. The run's queue (`Queue`) is drained by one task: it takes
//! every event queued since its last batch, in order, while they fit one
//! call, and posts them as one batch, whose relay entry holds each event's
//! permit and room until it retires. An emit its guest dropped before its
//! batch was taken is left out, unsent.
//!
//! A batch is never posted again, since CYFR may already have pushed and
//! charged its events: a lost answer answers each of its emits
//! `uncertain`, and each event is then on the stream once or not at all.
//! Success carries nothing. The queue drains before the attempt closes.

use std::sync::{Arc, Mutex};

use prima::locus::envelope::MAX_BODY_BYTES;
use prima::locus::host_api::Callback;
use prima::seal::sealed_len;
use serde_json::Value;
use wasmtime::component::{Accessor, HasSelf};
use zeroize::Zeroizing;

use super::bindings::cyfr::host::events;
use super::{Error, Guest, Run, Ticket, args, refused, run_of};
use crate::attempt::Host;
use crate::budget;
use crate::host::{Outcome, Reading};
use crate::words;

impl events::Host for Guest {}

impl<U: Send + 'static> events::HostWithStore<U> for HasSelf<Guest> {
    async fn emit(
        accessor: &Accessor<U, Self>,
        event: String,
    ) -> wasmtime::Result<Result<(), Error>> {
        let run = run_of(accessor);
        let answered = match queued(&run, Zeroizing::new(event)) {
            Ok(answered) => answered,
            Err(refusal) => return Ok(Err(refusal)),
        };
        Ok(answered
            .await
            .unwrap_or_else(|_| Err(super::uncertain(Callback::PushDeltas))))
    }
}

/// The bytes a delta carries beside its event's own text: its attempt,
/// execution, fence and the members' names.
const DELTA_OVERHEAD: usize = 256;

/// Queue `event` for `run`, in its emit's first poll: what its batch will
/// answer it, or its refusal.
fn queued(
    run: &Run,
    event: Zeroizing<String>,
) -> Result<tokio::sync::oneshot::Receiver<Result<(), Error>>, Error> {
    if event.len() as u64 > run.limits.max_request_size {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::EVENT_TOO_LARGE.to_owned(),
        ));
    }
    let text = crate::wire::json_len(event.as_str()) + DELTA_OVERHEAD;
    if sealed_len(text + 32) > MAX_BODY_BYTES {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::EVENT_TOO_LARGE.to_owned(),
        ));
    }
    // An emit takes its permit and its whole room at the call, admitted
    // at once: a call waiting in the line waits for it to retire.
    let room = budget::call_room(event.len() as u64, text as u64) + budget::SMALL_ANSWER_BYTES;
    let ticket = super::Ticket {
        permit: run.budget.permit(false).map_err(super::refused_by)?,
        room: run.budget.whole_room(room).map_err(super::refused_by)?,
        opening: run.opening.clone(),
    };
    let (reply, answered) = tokio::sync::oneshot::channel();
    run.events.push(
        &run.host,
        Queued {
            event,
            text,
            ticket,
            reply,
        },
    );
    Ok(answered)
}

/// One emit waiting for its batch.
struct Queued {
    event: Zeroizing<String>,
    /// The length its delta adds to a batch's text.
    text: usize,
    ticket: Ticket,
    reply: tokio::sync::oneshot::Sender<Result<(), Error>>,
}

/// A run's queue of events and the task that drains it.
#[derive(Default)]
pub struct Queue {
    inner: Mutex<Option<Drainer>>,
}

struct Drainer {
    queue: tokio::sync::mpsc::UnboundedSender<Queued>,
    task: tokio::task::JoinHandle<()>,
}

impl Queue {
    /// A run's empty queue: its task starts with its first event.
    pub fn new() -> Queue {
        Queue::default()
    }

    fn push(&self, host: &Arc<Host>, queued: Queued) {
        let mut inner = self.inner.lock().expect("the run's events");
        let drainer = inner.get_or_insert_with(|| {
            let (queue, events) = tokio::sync::mpsc::unbounded_channel();
            Drainer {
                queue,
                task: tokio::spawn(drain(host.clone(), events)),
            }
        });
        // A send fails only once the queue was drained for the close, when
        // no guest runs to emit.
        let _ = drainer.queue.send(queued);
    }

    /// Let the last batch finish: the queue takes no more events, and the
    /// attempt closes only after its events are answered.
    pub async fn drained(&self) {
        let drainer = self.inner.lock().expect("the run's events").take();
        if let Some(Drainer { queue, task }) = drainer {
            drop(queue);
            let _ = task.await;
        }
    }
}

/// Drain `events` for `host`'s attempt, one batch at a time.
async fn drain(host: Arc<Host>, mut events: tokio::sync::mpsc::UnboundedReceiver<Queued>) {
    let mut next: Option<Queued> = None;
    loop {
        let first = match next.take() {
            Some(first) => first,
            None => match events.recv().await {
                Some(first) => first,
                None => return,
            },
        };
        let mut batch = vec![first];
        let mut text = batch[0].text + 32;
        while let Ok(queued) = events.try_recv() {
            if queued.reply.is_closed() {
                continue;
            }
            if sealed_len(text + queued.text + 1) > MAX_BODY_BYTES {
                next = Some(queued);
                break;
            }
            text += queued.text + 1;
            batch.push(queued);
        }
        batch.retain(|queued| !queued.reply.is_closed());
        if batch.is_empty() {
            continue;
        }
        post(&host, batch).await;
    }
}

/// Post `batch` as one `push_deltas` and answer each of its emits.
async fn post(host: &Host, batch: Vec<Queued>) {
    let deltas = batch
        .iter()
        .map(|queued| {
            Value::Object(args([
                ("attempt", Value::String(host.attempt().to_owned())),
                ("event", Value::String((*queued.event).clone())),
                (
                    "execution_id",
                    Value::String(host.execution_id().to_owned()),
                ),
                ("fence", Value::from(host.fence())),
            ]))
        })
        .collect();
    let tickets: Vec<Ticket> = batch.iter().map(|queued| queued.ticket.clone()).collect();
    let (outcome, _opening) = host
        .post_batch(
            Callback::PushDeltas,
            args([("deltas", Value::Array(deltas))]),
            tickets,
        )
        .await;
    let replies = match &outcome {
        Outcome::Answered(Reading::Ok(replies)) => match replies.value() {
            Value::Array(replies) if replies.len() == batch.len() => Some(replies.clone()),
            _ => None,
        },
        _ => None,
    };
    if replies.is_none() && !matches!(outcome, Outcome::Uncertain) {
        host.note("an unanswered emit", || {
            format!("{}'s emit was not answered", host.execution_id())
        });
    }
    for (at, queued) in batch.into_iter().enumerate() {
        let answer = match (&outcome, &replies) {
            (_, Some(replies)) => reply(&replies[at]),
            (Outcome::Uncertain | Outcome::TooDeep | Outcome::Lost, None) => {
                Err(super::uncertain(Callback::PushDeltas))
            }
            _ => Err(super::failed(words::DISPATCH_KIND, words::EMIT_FAILED)),
        };
        let _ = queued.reply.send(answer);
    }
}

/// One event's reply: acknowledged, or CYFR's refusal of it.
fn reply(reply: &Value) -> Result<(), Error> {
    let refusal = reply
        .as_str()
        .and_then(|text| crate::wire::parse(text.as_bytes()))
        .and_then(|json| {
            let error = json.value().get("error")?;
            Some((
                error.get("type")?.as_str()?.to_owned(),
                error.get("message")?.as_str()?.to_owned(),
            ))
        });
    match refusal {
        Some((kind, message)) => Err(refused(&kind, message)),
        None => Ok(()),
    }
}
