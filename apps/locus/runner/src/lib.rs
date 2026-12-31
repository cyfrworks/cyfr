// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The WASM runner. What it shares with CYFR is Prima's: an assignment, the
//! authority it carries, the headers and seals of a host call and the frames of
//! an attached answer (`prima::locus`). The rest of its wires are here, held
//! with those to the vector files under `contracts/vectors`: the control channel
//! (`control`) and the relay (`relay`), whose other end is the keeper's, the
//! calls made over it (`host`), a guest's documents as they are carried
//! (`wire`) and as a function takes them (`boundary`).
//!
//! On them runs the engine: the loop over a runner's assignments (`subtree`),
//! one attempt from attach to close (`attempt`) and the time it has for its work
//! (`time`), the engine and its bounds (`engine`, `budget`), what a reagent imports (`imports`), the runner's own
//! system-call filter (`filter`) and its own sentences (`words`).

#![forbid(unsafe_code)]

pub mod attempt;
pub mod boundary;
pub mod budget;
pub mod control;
pub mod engine;
mod fields;
pub mod filter;
pub mod host;
pub mod imports;
pub mod recipient;
pub mod relay;
pub mod subtree;
pub mod time;
pub mod wire;
pub mod words;

/// Write one line to the runner's log, its standard error, formatted as
/// `eprintln!` formats it, and ignore a failed write: no log line ends the
/// runner. `eprintln!` panics when its write fails, as when the service
/// that reads the log has died, and a panic aborts the runner. Every line
/// the crate logs goes through it; `clippy.toml` refuses `eprintln!`.
#[macro_export]
macro_rules! log_line {
    ($($arg:tt)*) => {
        $crate::write_log_line(::std::format_args!($($arg)*))
    };
}

/// Has a panic end the process, whatever thread it is on, before anything
/// unwinds: no half-finished state is unwound into, and the keeper reports the
/// exit. What it says is where, and not what it was told, which may be a
/// guest's.
pub fn end_on_panic() {
    std::panic::set_hook(Box::new(|panic| {
        if let Some(place) = panic.location() {
            log_line!("cyfr-runner: panicked at {place}");
        }
        std::process::abort();
    }));
}

/// `log_line!`'s write: the line and its newline in one write to standard
/// error, whose failure is ignored.
#[doc(hidden)]
pub fn write_log_line(line: std::fmt::Arguments<'_>) {
    use std::io::Write as _;
    let line = format!("{line}\n");
    let _ = std::io::stderr().lock().write_all(line.as_bytes());
}
