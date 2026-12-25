// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfrd`: one home, open.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("cyfrd's `testkit` feature is for tests: a release build must not enable it");

#[cfg(test)]
#[path = "../../build/index.rs"]
mod build_index;
mod capture;
#[cfg(test)]
#[path = "../tests/unit/conformance.rs"]
mod conformance;
mod description;
mod directory;
mod fences;
#[path = "gen.rs"]
mod generated;
mod listen;
mod opening;
mod process;
mod roster;
mod scope;
mod serve;
mod status;
mod wiring;

use std::process::ExitCode;

use crate::opening::Stop;

const USAGE: &str = "usage: cyfrd serve --description <path or fd:N>";

fn main() -> ExitCode {
    process::say_where_a_panic_was();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let served = match args[..] {
        ["serve", "--description", source] => serve::serve(source),
        _ => Err(Stop::Refused(USAGE.to_owned())),
    };
    match served {
        Ok(()) => ExitCode::SUCCESS,
        Err(stop) => {
            eprintln!("cyfrd: {stop}");
            ExitCode::from(stop.code())
        }
    }
}
