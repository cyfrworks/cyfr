// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's program. It reads its environment (`Environment`), takes
//! its two channels, builds its engine and serves subtrees on a
//! runtime of as many worker threads as its processors
//! (`cyfr_runner::subtree::serve`) until it ends:
//! 0 when its control channel ends with nothing running, 1 when it ends
//! otherwise (after an `exit` frame where it has one to write), 69 when its
//! system-call filter cannot be installed or its engine cannot be built,
//! and 78 when its environment is refused or a channel it takes is not
//! open. A panic aborts it (`cyfr_runner::end_on_panic`), and its keeper
//! reports the exit.
//!
//! Its control channel is the socket on descriptor 3 and its relay the one
//! on descriptor 4, as its keeper hands them. Both are held before its
//! system-call filter (`cyfr_runner::filter`) is installed and before its
//! engine is made, while no other thread exists. The loop runs on a thread
//! of `STACK_BYTES`, the stack the JSON reader needs at its deepest
//! (`cyfr_runner::wire`), and so does each worker.

use std::os::fd::{FromRawFd as _, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::process::ExitCode;

use cyfr_runner::control::{Environment, Lines, Writer};
use cyfr_runner::engine::Engine;
use cyfr_runner::subtree::serve;
use cyfr_runner::wire::STACK_BYTES;

/// The descriptor of the control channel, and of the relay.
const CONTROL_FD: RawFd = 3;
const RELAY_FD: RawFd = 4;

fn main() -> ExitCode {
    cyfr_runner::end_on_panic();
    let environment = match Environment::read(std::env::vars_os()) {
        Ok(environment) => environment,
        Err(refusal) => {
            cyfr_runner::log_line!("cyfr-runner: {refusal}");
            return ExitCode::from(78);
        }
    };
    let Some(control) = adopt(CONTROL_FD) else {
        cyfr_runner::log_line!("cyfr-runner: the control descriptor {CONTROL_FD} is not open");
        return ExitCode::from(78);
    };
    let Some(relay) = adopt(RELAY_FD) else {
        cyfr_runner::log_line!("cyfr-runner: the relay descriptor {RELAY_FD} is not open");
        return ExitCode::from(78);
    };
    // From here every call the runner makes, on every thread it starts, is
    // one its list allows (`cyfr_runner::filter`); a runner that cannot
    // install it does not run.
    if let Err(unfiltered) = cyfr_runner::filter::install() {
        cyfr_runner::log_line!(
            "cyfr-runner: the system-call filter cannot be installed: {unfiltered}"
        );
        return ExitCode::from(69);
    }
    let engine = match Engine::new() {
        Ok(engine) => engine,
        Err(error) => {
            cyfr_runner::log_line!("cyfr-runner: the engine cannot be built: {error}");
            return ExitCode::from(69);
        }
    };
    let runner = std::thread::Builder::new()
        .name("runner".to_owned())
        .stack_size(STACK_BYTES)
        .spawn(move || run(environment, engine, control, relay));
    match runner.map(|thread| thread.join()) {
        Ok(Ok(status)) => ExitCode::from(status),
        _ => ExitCode::from(1),
    }
}

fn run(
    environment: Environment,
    engine: std::sync::Arc<Engine>,
    control: UnixStream,
    relay: UnixStream,
) -> u8 {
    // As many workers as the runner's processors (`available_parallelism`
    // reads its quota), so a reagent's children need not wait for each
    // other; the loop over the control channel runs on this thread.
    let workers = std::thread::available_parallelism().map_or(1, std::num::NonZero::get);
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(workers)
        .thread_name("runner-worker")
        .thread_stack_size(STACK_BYTES)
        // A worker serves the timers and I/O after every task it polls, not
        // every 61st: with every worker computing a guest that yields each
        // epoch tick, a budget, a lease, a stop and the channels keep their
        // time within a tick of it.
        .event_interval(1)
        .enable_io()
        .enable_time()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            cyfr_runner::log_line!("cyfr-runner: the runtime cannot be built: {error}");
            return 69;
        }
    };
    // Each attempt's budget, lease and close run on this thread with the
    // loop (`cyfr_runner::subtree::serve`); its reagent's work on the
    // workers.
    let status = runtime.block_on(async move {
        let (Some(control), Some(relay)) = (nonblocking(control), nonblocking(relay)) else {
            return 78;
        };
        let (reader, writer) = control.into_split();
        let control = Writer::start(writer);
        serve(environment, engine, Lines::new(reader), control, relay).await
    });
    // The process ends here, so the runtime is not shut down: dropped, it
    // would wait for its workers, and `shutdown_background()` calls
    // `pthread_detach` on exiting ones, which can race on glibc 2.39 and 2.41
    // (BZ #19951).
    std::mem::forget(runtime);
    status
}

fn nonblocking(stream: UnixStream) -> Option<tokio::net::UnixStream> {
    stream.set_nonblocking(true).ok()?;
    tokio::net::UnixStream::from_std(stream).ok()
}

/// The stream on descriptor `fd`, when one is open there.
fn adopt(fd: RawFd) -> Option<UnixStream> {
    // One that is not open has no entry here.
    std::fs::symlink_metadata(format!("/proc/self/fd/{fd}")).ok()?;
    // SAFETY: the descriptor is open (above), and was given to this process
    // by the keeper that started it. Nothing else in the process names it:
    // `main` adopts descriptors 3 and 4 once each, before any other thread
    // or file is opened, so the `OwnedFd` is its one owner and closes it
    // once.
    #[expect(
        unsafe_code,
        reason = "nothing safe adopts an inherited descriptor: the one place this crate does"
    )]
    let owned = unsafe { OwnedFd::from_raw_fd(fd) };
    Some(UnixStream::from(owned))
}
