// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The WASM runner: its wires, each the runner's reading of a contract
//! Prima defines and held to its vector file under `contracts/vectors` by
//! `tests/vectors.rs` (the control channel, `control`; the relay, `relay`;
//! the host calls made over it, `host`, `wire` and `auth`; the assignment a
//! runner is handed, `assignment`; the authority it carries, `authority`),
//! and the engine that runs a subtree on them: the loop over a runner's
//! assignments (`subtree`), one attempt from attach to close (`attempt`),
//! the engine and its bounds (`engine`), what a reagent imports
//! (`imports`), the runner's own system-call filter (`filter`) and its
//! own sentences (`words`).

#![forbid(unsafe_code)]

pub mod assignment;
pub mod attempt;
pub mod auth;
pub mod authority;
pub mod boundary;
pub mod budget;
pub mod control;
pub mod engine;
pub mod filter;
pub mod host;
pub mod imports;
pub mod recipient;
pub mod relay;
pub mod subtree;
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

/// `log_line!`'s write: the line and its newline in one write to standard
/// error, whose failure is ignored.
#[doc(hidden)]
pub fn write_log_line(line: std::fmt::Arguments<'_>) {
    use std::io::Write as _;
    let line = format!("{line}\n");
    let _ = std::io::stderr().lock().write_all(line.as_bytes());
}
