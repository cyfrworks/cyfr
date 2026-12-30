// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the reagent asks of CYFR, behind one trait so that its logic runs
//! in a test against a scripted host: a request whose body is read as it
//! arrives, an event on the run's stream, a timer, the time, and what the
//! person set of the manifest's defaults.

use std::future::Future;
use std::time::Instant;

use wit_bindgen::{FutureReader, StreamReader, StreamResult};

use crate::cyfr::host::http::{self, Request};
use crate::cyfr::host::types::Error;
use crate::cyfr::host::{clock, events};

/// How much a body read asks for at once.
const READ_BYTES: usize = 65_536;

#[allow(async_fn_in_trait)]
pub trait Host {
    type Body: Body;

    /// Send `request`, and answer its status and body once its head
    /// arrives.
    async fn send(&self, request: Request) -> Result<(u16, Self::Body), Error>;

    /// Push one event on the run's stream. Its answer is not read: an
    /// event refused, by the emit budget or its size, or whose answer was
    /// lost, is dropped, and the reagent's answer still returns.
    async fn emit(&self, event: String);

    /// Wait `ms` milliseconds.
    async fn sleep(&self, ms: u64);

    /// Milliseconds since a fixed point of this call.
    fn now(&self) -> u64;

    /// The manifest's defaults as the run has them, a JSON object.
    fn defaults(&self) -> Option<String>;
}

/// A response body, read as it arrives.
pub trait Body: Sized {
    /// The body's next bytes, or none once it has ended, with the body
    /// given back. A read once started is awaited to its end and never
    /// dropped: a dropped read may already have taken bytes.
    fn read(self) -> impl Future<Output = (Self, Option<Vec<u8>>)>;

    /// How the body ended, once it was read to its end: whole, or why not.
    fn end(self) -> impl Future<Output = Result<(), Error>>;
}

/// CYFR, through the reagent's imports.
pub struct Cyfr {
    start: Instant,
}

impl Cyfr {
    pub fn new() -> Self {
        Cyfr { start: Instant::now() }
    }
}

impl Host for Cyfr {
    type Body = CyfrBody;

    async fn send(&self, request: Request) -> Result<(u16, CyfrBody), Error> {
        let response = http::send(request).await?;
        Ok((
            response.status,
            CyfrBody {
                stream: response.body,
                end: response.end,
            },
        ))
    }

    async fn emit(&self, event: String) {
        let _ = events::emit(event).await;
    }

    async fn sleep(&self, ms: u64) {
        let _ = clock::sleep(ms).await;
    }

    fn now(&self) -> u64 {
        u64::try_from(self.start.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    fn defaults(&self) -> Option<String> {
        std::env::var("CYFR_DEFAULTS").ok()
    }
}

pub struct CyfrBody {
    stream: StreamReader<u8>,
    end: FutureReader<Result<(), Error>>,
}

impl Body for CyfrBody {
    async fn read(mut self) -> (Self, Option<Vec<u8>>) {
        let (result, chunk) = self.stream.read(Vec::with_capacity(READ_BYTES)).await;
        // A read that ends the stream may still carry its last bytes.
        let ended = matches!(result, StreamResult::Dropped | StreamResult::Cancelled);
        let chunk = if chunk.is_empty() && ended { None } else { Some(chunk) };
        (self, chunk)
    }

    async fn end(self) -> Result<(), Error> {
        drop(self.stream);
        self.end.await
    }
}
