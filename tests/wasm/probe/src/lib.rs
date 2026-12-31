// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's test reagent (`../wit/probe.wit`): each function drives the
//! runner's imports as a test asks, together or in turn, and answers what
//! each import answered.

wit_bindgen::generate!({ path: "wit", world: "probe", generate_all });

use std::time::Instant;

use cyfr::host::types::Error;
use cyfr::host::{ask, clock, events, http, invoke, secrets, storage};
use exports::test::probe::api::{Done, Fetch, Fetched, Guest, Op, Ran};
use futures::future::{Either, join_all, select};

struct Probe;

impl Guest for Probe {
    async fn together(ops: Vec<Op>) -> Ran {
        let started = Instant::now();
        let results = join_all(ops.into_iter().map(call)).await;
        ran(results, started)
    }

    async fn in_turn(ops: Vec<Op>) -> Ran {
        let started = Instant::now();
        let mut results = Vec::with_capacity(ops.len());
        for op in ops {
            results.push(call(op).await);
        }
        ran(results, started)
    }

    async fn dropping(ops: Vec<Op>, after: u64, then: Vec<Op>) -> Ran {
        let started = Instant::now();
        let first = Box::pin(join_all(ops.into_iter().map(call)));
        let waited = Box::pin(clock::sleep(after));
        let mut results = match select(first, waited).await {
            Either::Left((results, _)) => results,
            // Every call still pending is dropped here.
            Either::Right((_, pending)) => {
                drop(pending);
                Vec::new()
            }
        };
        results.extend(join_all(then.into_iter().map(call)).await);
        ran(results, started)
    }

    async fn sizes(ops: Vec<Op>) -> Vec<Result<u64, Error>> {
        // Each answer is let go as soon as its size is read.
        join_all(
            ops.into_iter()
                .map(|op| async { call(op).await.map(|done| size(&done)) }),
        )
        .await
    }

    async fn repeat(op: Op, times: u64) -> u64 {
        let mut ok = 0;
        for _ in 0..times {
            if call(op.clone()).await.is_ok() {
                ok += 1;
            }
        }
        ok
    }

    fn take_bytes(data: Vec<u8>) -> u64 {
        data.len() as u64
    }

    fn take_numbers(data: Vec<u32>) -> u64 {
        data.len() as u64
    }

    fn give_bytes(length: u64) -> Vec<u8> {
        (0..length).map(|at| at as u8).collect()
    }

    fn give_numbers(length: u64) -> Vec<u32> {
        (0..length).map(|at| at as u32).collect()
    }

    fn echo(text: String) -> String {
        // std's HashMap seeds itself from `wasi:random/insecure-seed` and
        // SystemTime reads `wasi:clocks/wall-clock`: the probe imports
        // both, as a Rust reagent that uses either does.
        let mut seen = std::collections::HashMap::new();
        seen.insert(text.clone(), std::time::SystemTime::now());
        seen.into_keys().next().unwrap_or_default()
    }

    #[allow(clippy::empty_loop)]
    fn spin() {
        loop {}
    }

    fn trap() {
        core::arch::wasm32::unreachable()
    }
}

fn ran(results: Vec<Result<Done, Error>>, started: Instant) -> Ran {
    Ran {
        results,
        millis: started.elapsed().as_millis() as u64,
    }
}

async fn call(op: Op) -> Result<Done, Error> {
    Ok(match op {
        Op::Fetch(request) => Done::Fetched(fetch(request).await?),
        Op::Read(path) => Done::Bytes(storage::read(path).await?),
        Op::Write((path, contents)) => Done::Size(storage::write(path, contents).await?),
        Op::Replace((path, was, contents)) => {
            let written = storage::replace(path, was, contents).await?;
            written.map_or(Done::Nothing, Done::Size)
        }
        Op::Append((path, contents)) => Done::Size(storage::append(path, contents).await?),
        Op::WriteFilled((path, length)) => Done::Size(storage::write(path, filled(length)).await?),
        Op::List(prefix) => Done::Paths(storage::list(prefix).await?),
        Op::Delete(path) => Done::Flag(storage::delete(path).await?),
        Op::Exists(path) => Done::Flag(storage::exists(path).await?),
        Op::Secret(name) => Done::Text(secrets::get(name).await?),
        Op::Token(provider) => Done::Text(secrets::token(provider).await?),
        Op::Emit(event) => {
            events::emit(event).await?;
            Done::Nothing
        }
        Op::Ask(question) => Done::Answered(ask::ask(question).await),
        Op::Child(child) => Done::Text(invoke::run(child).await?),
        Op::Tool((name, action, args)) => Done::Text(invoke::tool(name, action, args).await?),
        Op::Sleep(milliseconds) => {
            clock::sleep(milliseconds).await?;
            Done::Nothing
        }
        Op::Environment => Done::Paths(
            std::env::vars()
                .map(|(name, value)| format!("{name}={value}"))
                .collect(),
        ),
        Op::Fill(spare) => Done::Size(fill(spare as usize)),
    })
}

/// What `sizes` answers in an answer's place.
fn size(done: &Done) -> u64 {
    match done {
        Done::Fetched(fetched) => fetched.length,
        Done::Bytes(bytes) => bytes.len() as u64,
        Done::Size(size) => *size,
        Done::Paths(paths) => paths.iter().map(|path| path.len() as u64).sum(),
        Done::Text(text) => text.len() as u64,
        Done::Flag(_) | Done::Nothing | Done::Answered(_) => 0,
    }
}

/// A page of linear memory.
const PAGE: usize = 65_536;
/// A page of the host's, the most a touch of one byte makes resident.
const TOUCH: usize = 4_096;

/// Grow the linear memory to the engine's ceiling, every page of it
/// touched and kept: `spare` bytes first through the allocator, touched and
/// given back, so they stay its own for the answers that follow; then the
/// rest grown past it in steps that halve at each refusal, until one page
/// more is refused. The memory's size in bytes.
fn fill(spare: usize) -> u64 {
    use core::arch::wasm32::{memory_grow, memory_size};
    let mut room = Vec::<u8>::with_capacity(spare);
    touch(room.as_mut_ptr(), spare);
    drop(room);
    // The most pages a 32-bit memory has.
    let mut pages = 65_536;
    while pages > 0 {
        let end = memory_size(0) * PAGE;
        if memory_grow(0, pages) == usize::MAX {
            pages /= 2;
        } else {
            touch(end as *mut u8, pages * PAGE);
        }
    }
    (memory_size(0) * PAGE) as u64
}

/// Write one byte of every host page of `length` bytes at `at`; volatile,
/// so no write to memory freed after it is left out.
fn touch(at: *mut u8, length: usize) {
    for offset in (0..length).step_by(TOUCH) {
        // SAFETY: `at` is the start of `length` bytes of this guest's own
        // linear memory: an allocation's capacity, or pages just grown.
        unsafe { at.add(offset).write_volatile(1) };
    }
}

/// So many bytes, each its index's low byte.
fn filled(length: u64) -> Vec<u8> {
    (0..length).map(|at| at as u8).collect()
}

async fn fetch(request: Fetch) -> Result<Fetched, Error> {
    let mut body = request.body;
    body.extend(filled(request.fill));
    let response = http::send(http::Request {
        method: request.method,
        url: request.url,
        headers: request.headers,
        body,
        connection: request.connection,
    })
    .await?;
    let mut body = Vec::new();
    let mut reader = response.body;
    let most = request.read.map_or(usize::MAX, |read| read as usize);
    while body.len() < most {
        let want = (most - body.len()).min(65_536);
        let (result, chunk) = reader.read(Vec::with_capacity(want)).await;
        body.extend_from_slice(&chunk);
        if !matches!(result, wit_bindgen::StreamResult::Complete(_)) {
            break;
        }
    }
    drop(reader);
    let end = if request.end {
        Some(response.end.await)
    } else {
        drop(response.end);
        None
    };
    let length = body.len() as u64;
    if let Some(keep) = request.keep {
        body.truncate(keep as usize);
    }
    Ok(Fetched {
        status: response.status,
        headers: response.headers,
        body,
        length,
        end,
    })
}

export!(Probe);
