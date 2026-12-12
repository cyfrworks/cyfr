// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A provider's answer as it streams: the server-sent events it arrives
//! in, the events the reagent pushes on its run's stream while it
//! assembles the answer, and the read loop over the response body.
//!
//! Events, in `Prima.Model`'s grammar: `text.delta {text}`,
//! `tool_call.start {index, id, name}`, `tool_call.delta {index,
//! arguments}`, `tool_call.end {index}`, `usage {usage}`, `stop
//! {stop_reason}` and `declined {declined}`, the last carrying the JSON
//! form of the result's `declined`. Deltas are batched: a batch goes out
//! when it fills, once it has been held `FLUSH_AFTER_MS`, and before any
//! other event. A timer ends a batch held through a quiet interval, while
//! the body's one read stays pending across the flush.

use std::collections::BTreeMap;
use std::future::{poll_fn, Future};
use std::pin::pin;
use std::task::Poll;

use serde_json::{json, Value};

use crate::chat::{self, decline_kind, stop_reason};
use crate::cyfr::host::http::Request;
use crate::cyfr::host::types::Error;
use crate::exports::model::chat::chat::{Declined, Response};
use crate::host::{Body, Host};

pub const BATCH_BYTES: usize = 256;
pub const FLUSH_AFTER_MS: u64 = 50;

// ---------------------------------------------------------------------------
// Server-sent events
// ---------------------------------------------------------------------------

/// One server-sent event: its `event:` name, when it has one, and its
/// `data:` lines joined.
#[derive(Debug, PartialEq)]
pub struct Frame {
    pub event: Option<String>,
    pub data: String,
}

/// Server-sent events decoded across chunk boundaries, which may fall
/// anywhere, inside a character too: a line is decoded once it is whole.
#[derive(Default)]
pub struct Sse {
    pending: Vec<u8>,
    event: Option<String>,
    data: Vec<String>,
}

impl Sse {
    /// The events `chunk` completes.
    pub fn feed(&mut self, chunk: &[u8]) -> Vec<Frame> {
        self.pending.extend_from_slice(chunk);
        let mut frames = Vec::new();
        let mut start = 0;
        while let Some(at) = self.pending[start..].iter().position(|b| *b == b'\n') {
            let end = start + at;
            // A newline byte is never inside a UTF-8 character, so a whole
            // line decodes whole.
            let line = String::from_utf8_lossy(&self.pending[start..end]).into_owned();
            self.line(line.trim_end_matches('\r'), &mut frames);
            start = end + 1;
        }
        self.pending.drain(..start);
        frames
    }

    /// The event a stream that ends without a closing blank line leaves.
    pub fn finish(&mut self) -> Vec<Frame> {
        let tail: &[u8] = if self.pending.is_empty() { b"\n" } else { b"\n\n" };
        self.feed(tail)
    }

    fn line(&mut self, line: &str, frames: &mut Vec<Frame>) {
        if line.is_empty() {
            if !self.data.is_empty() {
                frames.push(Frame {
                    event: self.event.take(),
                    data: self.data.join("\n"),
                });
                self.data.clear();
            }
            self.event = None;
        } else if let Some(rest) = line.strip_prefix("data:") {
            self.data.push(rest.strip_prefix(' ').unwrap_or(rest).to_string());
        } else if let Some(rest) = line.strip_prefix("event:") {
            self.event = Some(rest.trim().to_string());
        }
        // Comments (`:`) and fields this reader does not use are skipped.
    }
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

/// Text and argument deltas held back into batches, and every other event,
/// pushed on the run's stream in order.
pub struct Deltas<'h, H: Host> {
    host: &'h H,
    text: String,
    arguments: BTreeMap<u64, String>,
    held_since: Option<u64>,
}

impl<'h, H: Host> Deltas<'h, H> {
    pub fn new(host: &'h H) -> Self {
        Deltas {
            host,
            text: String::new(),
            arguments: BTreeMap::new(),
            held_since: None,
        }
    }

    pub async fn text(&mut self, text: &str) {
        self.hold();
        self.text.push_str(text);
        if self.text.len() >= BATCH_BYTES {
            self.flush_text().await;
        }
    }

    pub async fn arguments(&mut self, index: u64, fragment: &str) {
        self.hold();
        let pending = self.arguments.entry(index).or_default();
        pending.push_str(fragment);
        if pending.len() >= BATCH_BYTES {
            let arguments = std::mem::take(pending);
            self.emit(json!({"type": "tool_call.delta", "index": index, "arguments": arguments}))
                .await;
        }
    }

    /// An event other than a delta, after every batch still held.
    pub async fn event(&mut self, event: Value) {
        self.flush().await;
        self.emit(event).await;
    }

    /// How long until the batches held are due, while any are held.
    pub fn due_in(&self) -> Option<u64> {
        self.held_since
            .map(|since| (since + FLUSH_AFTER_MS).saturating_sub(self.host.now()))
    }

    /// Flush the batches once they have been held `FLUSH_AFTER_MS`.
    pub async fn flush_due(&mut self) {
        if self.due_in() == Some(0) {
            self.flush().await;
        }
    }

    pub async fn flush(&mut self) {
        self.held_since = None;
        self.flush_text().await;
        for (index, arguments) in std::mem::take(&mut self.arguments) {
            if !arguments.is_empty() {
                self.emit(json!({"type": "tool_call.delta", "index": index, "arguments": arguments}))
                    .await;
            }
        }
    }

    fn hold(&mut self) {
        if self.held_since.is_none() {
            self.held_since = Some(self.host.now());
        }
    }

    async fn flush_text(&mut self) {
        if !self.text.is_empty() {
            let text = std::mem::take(&mut self.text);
            self.emit(json!({"type": "text.delta", "text": text})).await;
        }
    }

    async fn emit(&self, event: Value) {
        self.host.emit(event.to_string()).await;
    }
}

pub fn tool_call_start(index: u64, id: &str, name: &str) -> Value {
    json!({"type": "tool_call.start", "index": index, "id": id, "name": name})
}

pub fn tool_call_end(index: u64) -> Value {
    json!({"type": "tool_call.end", "index": index})
}

/// The closing events of an answer: its usage, then its stop.
pub async fn close<H: Host>(deltas: &mut Deltas<'_, H>, response: &Response) {
    let usage = &response.usage;
    deltas
        .event(json!({"type": "usage", "usage": {
            "input_tokens": usage.input_tokens,
            "output_tokens": usage.output_tokens,
            "cache_read_tokens": usage.cache_read_tokens,
            "cache_write_tokens": usage.cache_write_tokens,
        }}))
        .await;
    deltas
        .event(json!({"type": "stop", "stop_reason": stop_reason(response.stop_reason)}))
        .await;
}

/// The stream's `declined` event: the result's `declined` in its JSON
/// form.
pub async fn declined<H: Host>(deltas: &mut Deltas<'_, H>, declined: &Declined) {
    deltas
        .event(json!({"type": "declined", "declined": {
            "kind": decline_kind(declined.kind),
            "message": declined.message,
            "provider": declined.provider,
        }}))
        .await;
}

// ---------------------------------------------------------------------------
// The read loop
// ---------------------------------------------------------------------------

/// What reads a provider's frames into an answer, pushing events as it
/// goes.
#[allow(async_fn_in_trait)]
pub trait Assemble {
    async fn apply<H: Host>(&mut self, frame: &Frame, deltas: &mut Deltas<'_, H>);
}

/// How a stream ended.
pub enum Outcome {
    /// A 2xx stream, read to its end.
    Completed,
    /// A non-2xx status, with the body the provider sent and the
    /// transport's error when the body broke off; or a 2xx whose body,
    /// read as no event, is the provider's error object.
    Refused {
        status: u16,
        body: Vec<u8>,
        broke: Option<Error>,
    },
    /// CYFR could not make the request, or the body broke off.
    Failed(Error),
}

/// Send `request` and read its answer to the end, handing each event to
/// `assembly`. Held deltas go out on time: while a batch is held, the
/// body's pending read races a timer for the rest of its hold, and a timer
/// that wins flushes the batch and leaves that same read pending.
pub async fn read<H: Host>(
    host: &H,
    request: Request,
    deltas: &mut Deltas<'_, H>,
    assembly: &mut impl Assemble,
) -> Outcome {
    let (status, body) = match host.send(request).await {
        Ok(reply) => reply,
        Err(error) => return Outcome::Failed(error),
    };
    if !(200..300).contains(&status) {
        let (body, bytes) = chat::read_whole(body).await;
        let broke = body.end().await.err();
        return Outcome::Refused {
            status,
            body: bytes,
            broke,
        };
    }

    let mut sse = Sse::default();
    // The body as it arrived while no event has been read, for a success
    // that carries the provider's error object instead of a stream.
    let mut unread: Option<Vec<u8>> = Some(Vec::new());
    let mut pending = Box::pin(body.read());
    let body = loop {
        let (body, chunk) = match deltas.due_in() {
            None => pending.as_mut().await,
            Some(ms) => match first(pending.as_mut(), host.sleep(ms)).await {
                Some(read) => read,
                None => {
                    deltas.flush().await;
                    continue;
                }
            },
        };
        let Some(chunk) = chunk else { break body };
        let frames = sse.feed(&chunk);
        if !frames.is_empty() {
            unread = None;
        } else if let Some(unread) = unread.as_mut() {
            unread.extend_from_slice(&chunk);
        }
        for frame in frames {
            assembly.apply(&frame, deltas).await;
        }
        deltas.flush_due().await;
        pending = Box::pin(body.read());
    };
    for frame in sse.finish() {
        assembly.apply(&frame, deltas).await;
    }
    deltas.flush().await;

    match body.end().await {
        Ok(()) => match unread {
            Some(bytes) if carries_error(&bytes) => Outcome::Refused {
                status,
                body: bytes,
                broke: None,
            },
            _ => Outcome::Completed,
        },
        Err(error) => Outcome::Failed(error),
    }
}

/// Whether a body is a JSON object holding the provider's error.
fn carries_error(bytes: &[u8]) -> bool {
    serde_json::from_slice::<Value>(bytes).is_ok_and(|value| chat::error_of(&value).is_some())
}

/// The error a stream's event named `error` carries: its data, as JSON
/// when it is JSON, else its text.
pub fn named_error(frame: &Frame) -> Option<Value> {
    (frame.event.as_deref() == Some("error")).then(|| {
        serde_json::from_str(&frame.data).unwrap_or_else(|_| Value::String(frame.data.clone()))
    })
}

/// The read's answer if it comes first, or none once the timer ends. The
/// read is polled first, so an answer ready with the timer is taken; a
/// read the timer beats stays pending for the next turn.
async fn first<R: Future>(mut read: std::pin::Pin<&mut R>, timer: impl Future) -> Option<R::Output> {
    let mut timer = pin!(timer);
    poll_fn(|cx| {
        if let Poll::Ready(answer) = read.as_mut().poll(cx) {
            return Poll::Ready(Some(answer));
        }
        timer.as_mut().poll(cx).map(|_| None)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{run, Fake};

    #[test]
    fn events_are_decoded_across_chunk_boundaries() {
        let mut sse = Sse::default();
        assert!(sse.feed(b"event: message_start\r\ndata: {\"a\"").is_empty());
        assert!(sse.feed(b":1}\r\n").is_empty());

        let frames = sse.feed(b"\r\n: keep-alive\n\ndata: one\ndata: two\n\ndata: [DONE]");
        assert_eq!(
            frames,
            vec![
                Frame {
                    event: Some("message_start".into()),
                    data: "{\"a\":1}".into()
                },
                Frame {
                    event: None,
                    data: "one\ntwo".into()
                }
            ]
        );

        assert_eq!(
            sse.finish(),
            vec![Frame {
                event: None,
                data: "[DONE]".into()
            }]
        );
    }

    #[test]
    fn a_character_split_across_chunks_is_decoded_whole() {
        let text = "data: caf\u{e9} \u{2192} na\u{ef}ve\n\n".as_bytes();
        let mut sse = Sse::default();
        let mut frames = Vec::new();
        for byte in text {
            frames.extend(sse.feed(std::slice::from_ref(byte)));
        }
        assert_eq!(frames, vec![Frame { event: None, data: "caf\u{e9} \u{2192} na\u{ef}ve".into() }]);
    }

    #[test]
    fn deltas_are_batched_and_flushed_before_any_other_event() {
        let fake = Fake::new();
        run(&fake, async {
            let mut deltas = Deltas::new(&fake);
            deltas.text("Hel").await;
            deltas.text("lo").await;
            deltas.arguments(0, "{\"pa").await;
            deltas.event(tool_call_end(0)).await;
            deltas.text(&"x".repeat(BATCH_BYTES)).await;
            deltas.text("y").await;
            deltas.flush().await;
        });

        let events = fake.stream();
        assert_eq!(events[0], json!({"type": "text.delta", "text": "Hello"}));
        assert_eq!(events[1], json!({"type": "tool_call.delta", "index": 0, "arguments": "{\"pa"}));
        assert_eq!(events[2], json!({"type": "tool_call.end", "index": 0}));
        assert_eq!(events[3]["text"].as_str().unwrap().len(), BATCH_BYTES);
        assert_eq!(events[4], json!({"type": "text.delta", "text": "y"}));
    }

    #[test]
    fn a_held_batch_goes_out_once_it_is_due() {
        let fake = Fake::new();
        run(&fake, async {
            let mut deltas = Deltas::new(&fake);
            deltas.text("Hel").await;
            deltas.flush_due().await;
            assert!(fake.stream().is_empty());
            assert_eq!(deltas.due_in(), Some(FLUSH_AFTER_MS));

            fake.sleep(FLUSH_AFTER_MS).await;
            deltas.text("lo").await;
            deltas.flush_due().await;
            assert_eq!(fake.stream(), vec![json!({"type": "text.delta", "text": "Hello"})]);
            assert_eq!(deltas.due_in(), None);

            deltas.text("!").await;
            deltas.flush_due().await;
            assert_eq!(fake.stream().len(), 1);
        });
    }
}
